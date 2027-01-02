// Tests in this file are run in the PR pipeline and the continuous testing pipeline
package test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gruntwork-io/terratest/modules/files"
	"github.com/gruntwork-io/terratest/modules/random"
	"github.com/gruntwork-io/terratest/modules/terraform"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/terraform-ibm-modules/ibmcloud-terratest-wrapper/common"
	"github.com/terraform-ibm-modules/ibmcloud-terratest-wrapper/testhelper"
	"github.com/terraform-ibm-modules/ibmcloud-terratest-wrapper/testschematic"
)

// Ensure every example directory has a corresponding test
const ocpClassicExampleDir = "examples/openshift"
const iksClassicExampleDir = "examples/kubernetes"
const crossAccountVPEExampleDir = "examples/backup-recovery-with-vpe-cross-account"

// Single centralized BusyBox test image constant used across E2E workload manifests.
// Uses IBM/Cohesity's curated ICR mirror (not public Docker Hub); ":latest" is
// intentionally retained because TestRunFullyConfigurableOCPNativeWorkloads also
// asserts ImageStream tag "latest" against this reference.
const busyboxTestImage = "icr.io/ext/cohesity/busybox:latest"

// destroyTerraformUnlessKeepOnFail destroys local-Terraform test stacks unless
// the test failed and DO_NOT_DESTROY_ON_FAILURE is set for debugging.
func destroyTerraformUnlessKeepOnFail(t *testing.T, tfOpts *terraform.Options) {
	if t.Failed() && common.DoNotDestroyOnFailure() {
		t.Log("DO_NOT_DESTROY_ON_FAILURE is set and test failed — skipping terraform destroy")
		return
	}
	terraform.DestroyContext(t, context.Background(), tfOpts)
}

// cleanupTempDirUnlessKeepOnFail removes a temporary repo copy created by
// files.CopyTerraformFolderToTemp unless preserving resources for debugging.
func cleanupTempDirUnlessKeepOnFail(t *testing.T, dir string) {
	if dir == "" {
		return
	}
	if t.Failed() && common.DoNotDestroyOnFailure() {
		t.Logf("DO_NOT_DESTROY_ON_FAILURE is set and test failed — preserving temp repo dir %s", dir)
		return
	}
	if err := os.RemoveAll(dir); err != nil {
		t.Logf("WARNING: failed to remove temp repo dir %s: %v", dir, err)
	}
}

// runCommandCaptureStdout executes cmd while separating stdout and stderr so
// JSON/ID stdout parsing is never polluted by CLI notices and stderr is always
// available for diagnostics on failure.
func runCommandCaptureStdout(cmd *exec.Cmd) ([]byte, string, error) {
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	return stdout.Bytes(), strings.TrimSpace(stderr.String()), err
}

// kubectlCmd builds a kubectl command with --request-timeout=30s for short
// unary API calls (get, exec, create, delete --wait=false, describe, logs,
// patch, label, annotate) so an unresponsive cluster API cannot hang a wave
// until the Go test timeout. Do not use for long-running watch/wait commands
// (rollout status, wait, delete --wait=true); use kubectlRunWithTimeout instead.
func kubectlCmd(kubeconfig string, args ...string) *exec.Cmd {
	fullArgs := append([]string{"--request-timeout=30s", "--kubeconfig", kubeconfig}, args...)
	return exec.Command("kubectl", fullArgs...) // #nosec G204
}

// kubectlRunWithTimeout executes a long-running kubectl watch/wait command
// (rollout status, wait, delete --wait=true) under an outer context deadline
// without passing --request-timeout=30s (which would prematurely abort watch
// streams at 30s).
func kubectlRunWithTimeout(timeout time.Duration, kubeconfig string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	fullArgs := append([]string{"--kubeconfig", kubeconfig}, args...)
	return exec.CommandContext(ctx, "kubectl", fullArgs...).CombinedOutput() // #nosec G204
}

// seedPodShell runs an out-of-band shell command inside a running Deployment
// pod after rollout (avoiding self-seeding startup commands that mask empty
// restored PVCs). Bounded by an outer 60s context deadline because kubectl
// --request-timeout only covers the initial SPDY/WebSocket upgrade.
func seedPodShell(t *testing.T, kubeconfig, ns, deploy, container, shCmd string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	cmd := exec.CommandContext(
		ctx, "kubectl", "--request-timeout=30s", "--kubeconfig", kubeconfig,
		"-n", ns, "exec", "deployment/"+deploy, "-c", container, "--",
		"/bin/sh", "-c", shCmd,
	) // #nosec G204
	out, err := cmd.CombinedOutput()
	if err != nil {
		dumpNamespaceDiagnostics(t, kubeconfig, ns)
	}
	require.NoError(t, err, "Failed seeding %s/%s (%s): %s", ns, deploy, container, string(out))
}

// seedPodFile writes content to filePath inside a running Deployment pod and
// calls sync so data is flushed before backup.
func seedPodFile(t *testing.T, kubeconfig, ns, deploy, container, filePath, content string) {
	t.Helper()
	seedPodShell(t, kubeconfig, ns, deploy, container, fmt.Sprintf("printf '%%s\\n' '%s' > '%s' && sync", content, filePath))
}

// kubectlExecReadRetry reads filePath from a pod/deployment with retries.
func kubectlExecReadRetry(t *testing.T, kubeconfig, ns, target, container, filePath string, attempts int, delay time.Duration) (string, error) {
	t.Helper()
	var lastOut string
	var lastErr error
	for attempt := 1; attempt <= attempts; attempt++ {
		args := []string{"--request-timeout=30s", "--kubeconfig", kubeconfig, "-n", ns, "exec", target}
		if container != "" {
			args = append(args, "-c", container)
		}
		args = append(args, "--", "cat", filePath)
		ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
		out, err := exec.CommandContext(ctx, "kubectl", args...).CombinedOutput() // #nosec G204
		cancel()
		lastOut = strings.TrimSpace(string(out))
		lastErr = err
		if err == nil {
			return lastOut, nil
		}
		if attempt < attempts {
			time.Sleep(delay)
		}
	}
	dumpNamespaceDiagnostics(t, kubeconfig, ns)
	return lastOut, fmt.Errorf("failed reading %s from %s/%s after %d attempts: %w (%s)", filePath, ns, target, attempts, lastErr, lastOut)
}

// extractSchematicMapOutput unwraps a map[string]string from Schematics'
// LastTestTerraformOutputs (supporting both {"value": {...}} envelopes and
// plain maps).
func extractSchematicMapOutput(outputs map[string]interface{}, key string) map[string]string {
	result := map[string]string{}
	raw, ok := outputs[key]
	if !ok || raw == nil {
		return result
	}
	if env, ok := raw.(map[string]interface{}); ok {
		if inner, hasVal := env["value"]; hasVal {
			raw = inner
		}
	}
	switch m := raw.(type) {
	case map[string]string:
		for k, v := range m {
			result[k] = v
		}
	case map[string]interface{}:
		for k, v := range m {
			if s, ok := v.(string); ok {
				result[k] = s
			}
		}
	}
	return result
}

// extractBRSContextFromSchematic extracts brs_instance_guid, BRS region (from
// brs_instance_crn), and brs_tenant_id from a Schematics workspace's outputs.
func extractBRSContextFromSchematic(opts *testschematic.TestSchematicOptions) (string, string, string, error) {
	if opts == nil {
		return "", "", "", errors.New("schematic options is nil")
	}
	brsGUID := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "brs_instance_guid")
	brsTenant := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "brs_tenant_id")
	brsCRN := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "brs_instance_crn")
	if brsGUID == "" || brsTenant == "" || brsCRN == "" {
		return "", "", "", fmt.Errorf("missing BRS outputs in workspace (guid=%q tenant=%q crn=%q)", brsGUID, brsTenant, brsCRN)
	}
	crnParts := strings.Split(brsCRN, ":")
	if len(crnParts) < 6 || crnParts[5] == "" {
		return "", "", "", fmt.Errorf("unexpected brs_instance_crn format: %q", brsCRN)
	}
	return brsGUID, crnParts[5], brsTenant, nil
}

// brsAPIGetWithClient performs an authenticated HTTP GET against reqURL with
// exponential backoff retries on transport errors, HTTP 429, and HTTP 5xx.
func brsAPIGetWithClient(client *http.Client, reqURL, token, brsTenant string, maxAttempts int, baseDelay time.Duration) ([]byte, error) {
	if maxAttempts < 1 {
		maxAttempts = 1
	}
	var lastErr error
	for attempt := 1; attempt <= maxAttempts; attempt++ {
		req, err := http.NewRequestWithContext(context.Background(), http.MethodGet, reqURL, nil)
		if err != nil {
			return nil, err
		}
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("X-IBM-Tenant-Id", brsTenant)
		req.Header.Set("Accept", "application/json")

		resp, err := client.Do(req)
		if err != nil {
			lastErr = fmt.Errorf("GET %s failed: %w", reqURL, err)
			if attempt < maxAttempts {
				time.Sleep(baseDelay << (attempt - 1))
				continue
			}
			return nil, fmt.Errorf("GET %s failed after %d attempts: %w", reqURL, maxAttempts, err)
		}

		body, readErr := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		if readErr != nil {
			lastErr = fmt.Errorf("reading response from GET %s failed: %w", reqURL, readErr)
			if attempt < maxAttempts {
				time.Sleep(baseDelay << (attempt - 1))
				continue
			}
			return nil, lastErr
		}

		if resp.StatusCode == http.StatusOK {
			return body, nil
		}

		retryable := resp.StatusCode == http.StatusTooManyRequests || (resp.StatusCode >= 500 && resp.StatusCode < 600)
		if retryable && attempt < maxAttempts {
			time.Sleep(baseDelay << (attempt - 1))
			continue
		}
		if retryable {
			return nil, fmt.Errorf("GET %s returned HTTP %d after %d attempts: %s", reqURL, resp.StatusCode, maxAttempts, string(body))
		}
		return nil, fmt.Errorf("GET %s returned HTTP %d: %s", reqURL, resp.StatusCode, string(body))
	}
	return nil, lastErr
}

// brsAPIGet performs an authenticated HTTP GET against the BRS v2 API with
// retries on transient transport, 429, and 5xx errors.
func brsAPIGet(brsGUID, brsRegion, brsTenant, apiPath string) ([]byte, error) {
	apiKey := os.Getenv("TF_VAR_ibmcloud_api_key")
	if apiKey == "" {
		return nil, errors.New("TF_VAR_ibmcloud_api_key is empty")
	}
	token, err := fetchBRSIAMToken(apiKey)
	if err != nil {
		return nil, fmt.Errorf("fetch IAM token: %w", err)
	}
	reqURL := fmt.Sprintf("https://%s.%s.backup-recovery.cloud.ibm.com%s", brsGUID, brsRegion, apiPath)
	client := &http.Client{Timeout: 30 * time.Second}
	return brsAPIGetWithClient(client, reqURL, token, brsTenant, 4, 2*time.Second)
}

// validateAdvancedPoliciesResponse parses the JSON body returned by
// GET /v2/data-protect/policies and asserts that advPolicyName has the
// expected weekly schedule (Monday+Thursday), 2-day retention, 1-day
// Administrative WORM DataLock, and Sunday 02:00-04:00 blackoutWindow,
// and that the pre-existing "Basic" policy (create_new_policy = false)
// is also present.
func validateAdvancedPoliciesResponse(body []byte, advPolicyName, brsGUID string) error {
	var policiesResp struct {
		Policies []struct {
			Name         string `json:"name"`
			BackupPolicy *struct {
				Regular *struct {
					Incremental *struct {
						Schedule *struct {
							Unit         string `json:"unit"`
							WeekSchedule *struct {
								DayOfWeek []string `json:"dayOfWeek"`
							} `json:"weekSchedule"`
						} `json:"schedule"`
					} `json:"incremental"`
					Retention *struct {
						Unit           string `json:"unit"`
						Duration       int    `json:"duration"`
						DataLockConfig *struct {
							Mode     string `json:"mode"`
							Unit     string `json:"unit"`
							Duration int    `json:"duration"`
						} `json:"dataLockConfig"`
					} `json:"retention"`
				} `json:"regular"`
			} `json:"backupPolicy"`
			BlackoutWindow []struct {
				Day       string `json:"day"`
				StartTime *struct {
					Hour     int    `json:"hour"`
					Minute   int    `json:"minute"`
					TimeZone string `json:"timeZone"`
				} `json:"startTime"`
				EndTime *struct {
					Hour     int    `json:"hour"`
					Minute   int    `json:"minute"`
					TimeZone string `json:"timeZone"`
				} `json:"endTime"`
			} `json:"blackoutWindow"`
		} `json:"policies"`
	}
	if err := json.Unmarshal(body, &policiesResp); err != nil {
		return fmt.Errorf("parse BRS policies JSON: %w", err)
	}

	foundAdv := false
	foundBasic := false
	for _, p := range policiesResp.Policies {
		if p.Name == "Basic" {
			foundBasic = true
		}
		if p.Name != advPolicyName {
			continue
		}
		foundAdv = true
		if p.BackupPolicy == nil || p.BackupPolicy.Regular == nil ||
			p.BackupPolicy.Regular.Incremental == nil || p.BackupPolicy.Regular.Incremental.Schedule == nil {
			return fmt.Errorf("policy %q missing backupPolicy.regular.incremental.schedule", advPolicyName)
		}
		sched := p.BackupPolicy.Regular.Incremental.Schedule
		if sched.Unit != "Weeks" || sched.WeekSchedule == nil {
			return fmt.Errorf("policy %q expected weekly schedule, got unit=%q weekSchedule=%v", advPolicyName, sched.Unit, sched.WeekSchedule)
		}
		days := map[string]bool{}
		for _, d := range sched.WeekSchedule.DayOfWeek {
			days[d] = true
		}
		if len(days) != 2 || !days["Monday"] || !days["Thursday"] {
			return fmt.Errorf("policy %q expected Monday+Thursday weekSchedule, got %v", advPolicyName, sched.WeekSchedule.DayOfWeek)
		}
		ret := p.BackupPolicy.Regular.Retention
		if ret == nil || ret.Unit != "Days" || ret.Duration != 2 {
			return fmt.Errorf("policy %q expected 2-day retention, got %+v", advPolicyName, ret)
		}
		if ret.DataLockConfig == nil || ret.DataLockConfig.Mode != "Administrative" || ret.DataLockConfig.Unit != "Days" || ret.DataLockConfig.Duration != 1 {
			return fmt.Errorf("policy %q expected 1-day Administrative dataLockConfig, got %+v", advPolicyName, ret.DataLockConfig)
		}
		matchedBlackout := false
		for _, bw := range p.BlackoutWindow {
			if bw.Day == "Sunday" && bw.StartTime != nil && bw.EndTime != nil &&
				bw.StartTime.Hour == 2 && bw.StartTime.Minute == 0 &&
				bw.EndTime.Hour == 4 && bw.EndTime.Minute == 0 &&
				(bw.StartTime.TimeZone == "" || bw.StartTime.TimeZone == "UTC") &&
				(bw.EndTime.TimeZone == "" || bw.EndTime.TimeZone == "UTC") {
				matchedBlackout = true
				break
			}
		}
		if !matchedBlackout {
			return fmt.Errorf("policy %q missing expected Sunday 02:00-04:00 (UTC) blackoutWindow, got %+v", advPolicyName, p.BlackoutWindow)
		}
	}
	if !foundAdv {
		return fmt.Errorf("advanced policy %q not found in BRS instance %s", advPolicyName, brsGUID)
	}
	if !foundBasic {
		return fmt.Errorf("pre-existing policy \"Basic\" not found in BRS instance %s", brsGUID)
	}
	return nil
}

// numericBRSID strips any "<tenant>::" prefix from a composite BRS resource ID.
func numericBRSID(compositeID string) string {
	parts := strings.Split(compositeID, "::")
	return strings.TrimSpace(parts[len(parts)-1])
}

// verifyBRSRegistrationExists queries /v2/data-protect/sources/registrations
// and returns the matching registration's raw JSON object for regID.
func verifyBRSRegistrationExists(brsGUID, brsRegion, brsTenant, regID string) (map[string]interface{}, error) {
	body, err := brsAPIGet(brsGUID, brsRegion, brsTenant, "/v2/data-protect/sources/registrations")
	if err != nil {
		return nil, err
	}
	var resp struct {
		Registrations []map[string]interface{} `json:"registrations"`
	}
	if err := json.Unmarshal(body, &resp); err != nil {
		return nil, fmt.Errorf("parse BRS registrations JSON: %w", err)
	}
	wantNum := numericBRSID(regID)
	for _, r := range resp.Registrations {
		if idVal, ok := r["id"]; ok {
			if fmt.Sprintf("%v", idVal) == wantNum || fmt.Sprintf("%v", idVal) == regID {
				return r, nil
			}
		}
	}
	return nil, fmt.Errorf("registration %q (numeric %s) not found in BRS instance %s", regID, wantNum, brsGUID)
}

// verifyDSCPodResolvesBRSPrivateDNS checks that <guid>.private.<region>.backup-recovery.cloud.ibm.com
// resolves to an RFC1918 private IP from inside dsc-0 (confirming VPE routing).
func verifyDSCPodResolvesBRSPrivateDNS(t *testing.T, kubeconfig, brsGUID, brsRegion string) error {
	t.Helper()
	host := fmt.Sprintf("%s.private.%s.backup-recovery.cloud.ibm.com", brsGUID, brsRegion)
	var lastOut string
	for attempt := 1; attempt <= 6; attempt++ {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		out, err := exec.CommandContext(
			ctx, "kubectl", "--request-timeout=15s", "--kubeconfig", kubeconfig,
			"exec", "-n", "ibm-brs-data-source-connector", "dsc-0", "--",
			"getent", "hosts", host,
		).CombinedOutput() // #nosec G204
		cancel()
		lastOut = strings.TrimSpace(string(out))
		if err == nil {
			for _, line := range strings.Split(lastOut, "\n") {
				fields := strings.Fields(line)
				if len(fields) > 0 {
					if ip := net.ParseIP(fields[0]); ip != nil && ip.IsPrivate() {
						t.Logf("Verified VPE private DNS inside dsc-0: %s -> %s", host, fields[0])
						return nil
					}
				}
			}
		}
		if attempt < 6 {
			time.Sleep(10 * time.Second)
		}
	}
	return fmt.Errorf("expected %s to resolve to a private VPE IP inside dsc-0, last output: %q", host, lastOut)
}

// fetchBRSIAMToken exchanges an IBM Cloud API key for an IAM bearer token.
func fetchBRSIAMToken(apiKey string) (string, error) {
	form := url.Values{}
	form.Set("grant_type", "urn:ibm:params:oauth:grant-type:apikey") // pragma: allowlist secret
	form.Set("apikey", apiKey)
	req, err := http.NewRequestWithContext(context.Background(), http.MethodPost, "https://iam.cloud.ibm.com/identity/token", strings.NewReader(form.Encode()))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	client := &http.Client{Timeout: 30 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer func() { _ = resp.Body.Close() }()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return "", err
	}
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("IAM token request returned HTTP %d: %s", resp.StatusCode, string(body))
	}
	var tokenResp struct {
		AccessToken string `json:"access_token"`
	}
	if err := json.Unmarshal(body, &tokenResp); err != nil {
		return "", fmt.Errorf("parse IAM token JSON: %w", err)
	}
	if tokenResp.AccessToken == "" {
		return "", errors.New("IAM token response had empty access_token")
	}
	return tokenResp.AccessToken, nil
}

func hasClassicIaaSCredentials() bool {
	user := os.Getenv("IAAS_CLASSIC_USERNAME")
	if user == "" {
		user = os.Getenv("TF_VAR_iaas_classic_username")
	}
	key := os.Getenv("IAAS_CLASSIC_API_KEY")
	if key == "" {
		key = os.Getenv("TF_VAR_iaas_classic_api_key")
	}
	return user != "" && key != ""
}

func TestRunIKSClassicExample(t *testing.T) {
	t.Parallel()

	if !hasClassicIaaSCredentials() {
		t.Skip("Skipping IKS Classic example test: Classic IaaS credentials (IAAS_CLASSIC_USERNAME / IAAS_CLASSIC_API_KEY) are not set")
	}

	prefix := fmt.Sprintf("brs-iksc-%s", strings.ToLower(random.UniqueID()))
	options := setupOptions(t, prefix, iksClassicExampleDir, []string{
		"module.backup_recover_protect_iks.ibm_backup_recovery_source_registration.source_registration[0]",
		"ibm_container_cluster.classic_cluster[0]",
	})
	options.Region = "us-south"
	options.TerraformVars = map[string]interface{}{
		"classic_cluster":           true,
		"prefix":                    prefix,
		"region":                    "us-south",
		"resource_group":            resourceGroup,
		"existing_brs_instance_crn": existing_brs_instance_crn,
	}

	output, err := options.RunTestConsistency()
	assert.Nil(t, err, "This should not have errored")
	assert.NotNil(t, output, "Expected some output")
}

func TestRunOCPClassicExample(t *testing.T) {
	t.Parallel()

	if !hasClassicIaaSCredentials() {
		t.Skip("Skipping OCP Classic example test: Classic IaaS credentials (IAAS_CLASSIC_USERNAME / IAAS_CLASSIC_API_KEY) are not set")
	}

	prefix := fmt.Sprintf("brs-ocpc-%s", strings.ToLower(random.UniqueID()))
	options := setupOptions(t, prefix, ocpClassicExampleDir, []string{
		"module.backup_recover_protect_ocp.ibm_backup_recovery_source_registration.source_registration[0]",
		"ibm_container_cluster.classic_cluster[0]",
	})
	options.Region = "us-south"
	options.TerraformVars = map[string]interface{}{
		"classic_cluster":           true,
		"prefix":                    prefix,
		"region":                    "us-south",
		"resource_group":            resourceGroup,
		"existing_brs_instance_crn": existing_brs_instance_crn,
	}

	output, err := options.RunTestConsistency()
	assert.Nil(t, err, "This should not have errored")
	assert.NotNil(t, output, "Expected some output")
}

// TestRunCrossClusterRecovery exercises end-to-end backup completion polling
// and cross-cluster namespace recovery (COV-03).
func TestRunCrossClusterRecovery(t *testing.T) {
	t.Parallel()

	options := setupOptions(t, "brs-xcrec", crossClusterExampleDir, []string{})
	options.TerraformVars["brs_create_new_connection"] = true
	options.TerraformVars["enable_recovery"] = true

	options.IgnoreUpdates.List = append(options.IgnoreUpdates.List,
		fmt.Sprintf(`module.brs_instance.ibm_backup_recovery_protection_policy.protection_policy["%s-continuous-backup"]`, options.Prefix),
	)

	options.PostApplyHook = func(o *testhelper.TestOptions) error {
		status, err := terraform.OutputContextE(t, context.Background(), o.TerraformOptions, "cross_cluster_recovery_status")
		if err != nil {
			return fmt.Errorf("failed reading cross_cluster_recovery_status output: %w", err)
		}
		if !strings.Contains(status, "Recovery triggered") {
			return fmt.Errorf("expected cross-cluster recovery to be triggered, got status: %q", status)
		}
		ns, err := terraform.OutputContextE(t, context.Background(), o.TerraformOptions, "source_workload_namespace")
		if err != nil {
			return fmt.Errorf("failed reading source_workload_namespace output: %w", err)
		}
		if ns == "" {
			return fmt.Errorf("expected non-empty source_workload_namespace output")
		}
		if err := verifyVPEDNSFromDSCPod(t, o, "source_vpe_ips", "source_kubeconfig_file_path"); err != nil {
			return fmt.Errorf("source cluster VPE DNS check failed: %w", err)
		}
		if err := verifyVPEDNSFromDSCPod(t, o, "target_vpe_ips", "target_kubeconfig_file_path"); err != nil {
			return fmt.Errorf("target cluster VPE DNS check failed: %w", err)
		}

		rawSrcKC, err := terraform.OutputContextE(t, context.Background(), o.TerraformOptions, "source_kubeconfig_file_path")
		if err != nil {
			return fmt.Errorf("failed reading source_kubeconfig_file_path output: %w", err)
		}
		rawTgtKC, err := terraform.OutputContextE(t, context.Background(), o.TerraformOptions, "target_kubeconfig_file_path")
		if err != nil {
			return fmt.Errorf("failed reading target_kubeconfig_file_path output: %w", err)
		}
		srcKC := strings.TrimSpace(rawSrcKC)
		tgtKC := strings.TrimSpace(rawTgtKC)
		if srcKC == "" || tgtKC == "" {
			return fmt.Errorf("expected non-empty source/target kubeconfig outputs (src=%q, tgt=%q)", srcKC, tgtKC)
		}
		restoredNS := fmt.Sprintf("restored-%s", ns)

		srcInfo, err := kubectlCmd(srcKC, "-n", ns, "exec", "statefulset/sample-app-with-data", "--", "cat", "/data/backup-info.txt").CombinedOutput()
		if err != nil {
			return fmt.Errorf("failed reading source /data/backup-info.txt in %s: %w (%s)", ns, err, string(srcInfo))
		}
		srcHash, err := kubectlCmd(srcKC, "-n", ns, "exec", "statefulset/sample-app-with-data", "--", "sha256sum", "/data/testfile.dat").CombinedOutput()
		if err != nil {
			return fmt.Errorf("failed computing source sha256sum in %s: %w (%s)", ns, err, string(srcHash))
		}

		// Poll target StatefulSet until ready (up to 15m).
		targetReady := false
		var lastStatus string
		for attempt := 1; attempt <= 30; attempt++ {
			readyOut, readyErr := kubectlCmd(tgtKC, "-n", restoredNS, "get", "statefulset", "sample-app-with-data", "-o", "jsonpath={.status.readyReplicas}").CombinedOutput()
			lastStatus = strings.TrimSpace(string(readyOut))
			if readyErr == nil && lastStatus == "1" {
				targetReady = true
				break
			}
			t.Logf("Waiting for restored statefulset/sample-app-with-data in %s (%d/30): readyReplicas=%q err=%v", restoredNS, attempt, lastStatus, readyErr)
			time.Sleep(30 * time.Second)
		}
		if !targetReady {
			return fmt.Errorf("restored statefulset/sample-app-with-data in %s did not reach readyReplicas=1 within 15m (last=%q)", restoredNS, lastStatus)
		}

		tgtInfo, err := kubectlCmd(tgtKC, "-n", restoredNS, "exec", "statefulset/sample-app-with-data", "--", "cat", "/data/backup-info.txt").CombinedOutput()
		if err != nil {
			return fmt.Errorf("failed reading target /data/backup-info.txt in %s: %w (%s)", restoredNS, err, string(tgtInfo))
		}
		tgtHash, err := kubectlCmd(tgtKC, "-n", restoredNS, "exec", "statefulset/sample-app-with-data", "--", "sha256sum", "/data/testfile.dat").CombinedOutput()
		if err != nil {
			return fmt.Errorf("failed computing target sha256sum in %s: %w (%s)", restoredNS, err, string(tgtHash))
		}

		if strings.TrimSpace(string(tgtInfo)) != strings.TrimSpace(string(srcInfo)) {
			return fmt.Errorf("backup-info.txt mismatch: src=%q tgt=%q", strings.TrimSpace(string(srcInfo)), strings.TrimSpace(string(tgtInfo)))
		}
		if strings.TrimSpace(string(tgtHash)) != strings.TrimSpace(string(srcHash)) {
			return fmt.Errorf("testfile.dat sha256sum mismatch: src=%q tgt=%q", strings.TrimSpace(string(srcHash)), strings.TrimSpace(string(tgtHash)))
		}
		t.Logf("Verified cross-cluster byte-for-byte restore integrity in %s", restoredNS)
		return nil
	}

	// parallelism=1 on destroy prevents VPC removal from racing worker-node cleanup.
	options.PreDestroyHook = func(o *testhelper.TestOptions) error {
		o.TerraformOptions.ExtraArgs.Destroy = append(o.TerraformOptions.ExtraArgs.Destroy, "-parallelism=1")
		return nil
	}

	output, err := options.RunTestConsistency()
	assert.NoError(t, err, "This should not have errored")
	assert.NotNil(t, output, "Expected some output")
}

// TestRunFullyConfigurableSameClusterRecovery exercises the DA in
// full_backup_recovery + same-cluster mode with auto-protect and the default
// Basic policy (COV-02 + COV-13).
func TestRunFullyConfigurableSameClusterRecovery(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-rec-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	kubeconfig := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "kubeconfig_file_path")
	clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	sourceNS := fmt.Sprintf("%s-rec-ns", prefix)
	restoredNS := fmt.Sprintf("restored-%s", sourceNS)
	const payloadValue = "cov-02-same-cluster-intact"

	recManifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: rec-data
  namespace: %[1]s
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: ibmc-vpc-block-metro-5iops-tier
  resources:
    requests:
      storage: 10Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: rec-app
  namespace: %[1]s
spec:
  replicas: 1
  selector:
    matchLabels:
      app: rec-app
  template:
    metadata:
      labels:
        app: rec-app
    spec:
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: `+busyboxTestImage+`
          command:
            - /bin/sh
            - -c
            - "sleep infinity"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: rec-data
`, sourceNS)

	assertProtectableNamespace(t, sourceNS)
	applyManifestWithRetry(t, kubeconfig, recManifest, fmt.Sprintf("seed same-cluster recovery workload in %s", sourceNS), 15, 10*time.Second)
	defer func() {
		_ = kubectlCmd(kubeconfig, "delete", "namespace", restoredNS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", sourceNS, "--ignore-not-found", "--wait=false").Run()
	}()
	recRolloutOut, recRolloutErr := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", sourceNS, "rollout", "status", "deployment/rec-app", "--timeout=360s")
	require.NoError(t, recRolloutErr, "Source rec-app deployment did not become ready in %s: %s", sourceNS, string(recRolloutOut))
	seedPodShell(t, kubeconfig, sourceNS, "rec-app", "app", fmt.Sprintf("printf '%%s\\n' '%s' > /data/payload.txt && sha256sum /data/payload.txt > /data/payload.sha256 && sync", payloadValue))

	options := newDASchematicOptions(t, "fc-rec", clusterRegion, false, true)

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		switch v.Name {
		case "enable_auto_protect":
			vars[i].Value = "true"
		case "source_brs_connection_name":
			vars[i].Value = fmt.Sprintf("%s-rec-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{Name: "deployment_mode", Value: "full_backup_recovery", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_type", Value: "same-cluster", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "auto_protect_policy_name", Value: fmt.Sprintf("%s-test-policy", prefix), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_namespace_prefix", Value: "restored-", DataType: "string"},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(_ *testschematic.TestSchematicOptions) error {
		pvcPhase, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "pvc", "rec-data", "-o", "jsonpath={.status.phase}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(pvcPhase)) != "Bound" {
			return fmt.Errorf("expected restored PVC rec-data in %s to be Bound, got %q (err=%v)", restoredNS, string(pvcPhase), err)
		}
		if out, err := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", restoredNS, "rollout", "status", "deployment/rec-app", "--timeout=360s"); err != nil { // #nosec G204
			return fmt.Errorf("restored rec-app deployment did not become ready in %s: %w (%s)", restoredNS, err, string(out))
		}
		if out, err := kubectlCmd(kubeconfig, "-n", restoredNS, "exec", "deployment/rec-app", "--", "sha256sum", "-c", "/data/payload.sha256").CombinedOutput(); err != nil {
			return fmt.Errorf("restored payload checksum verification failed in %s: %w (%s)", restoredNS, err, string(out))
		}
		dataOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "exec", "deployment/rec-app", "--", "cat", "/data/payload.txt").CombinedOutput()
		if err != nil || strings.TrimSpace(string(dataOut)) != payloadValue {
			return fmt.Errorf("expected restored payload %q in %s, got %q (err=%v)", payloadValue, restoredNS, string(dataOut), err)
		}
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunCrossAccountVPEExample exercises examples/backup-recovery-with-vpe-cross-account
// including two-stage execution_stage (cluster_prep -> brs_management) and S2S
// IAM authorization (COV-04). Requires TF_VAR_source_ibmcloud_api_key.
func TestRunCrossAccountVPEExample(t *testing.T) {
	t.Parallel()

	sourceAPIKey := os.Getenv("TF_VAR_source_ibmcloud_api_key")
	if sourceAPIKey == "" {
		t.Skip("Skipping cross-account VPE test: TF_VAR_source_ibmcloud_api_key is not set")
	}

	options := setupOptions(t, "brs-xavpe", crossAccountVPEExampleDir, []string{})
	// Pass source_ibmcloud_api_key solely via TF_VAR_source_ibmcloud_api_key (verified
	// non-empty above) so it is never serialized into a plaintext .tfvars.json file.
	// Also remove the undeclared "resource_group" injected by setupOptions and target
	// the cross-account example's target_resource_group variable instead.
	delete(options.TerraformVars, "resource_group")
	options.TerraformVars["target_resource_group"] = resourceGroup

	options.PostApplyHook = func(o *testhelper.TestOptions) error {
		return verifyVPEDNSFromDSCPod(t, o, "brs_vpe_ips")
	}

	options.PreDestroyHook = func(o *testhelper.TestOptions) error {
		o.TerraformOptions.ExtraArgs.Destroy = append(o.TerraformOptions.ExtraArgs.Destroy, "-parallelism=1")
		return nil
	}

	output, err := options.RunTestConsistency()
	assert.NoError(t, err, "This should not have errored")
	assert.NotNil(t, output, "Expected some output")
}

// TestRunFullyConfigurableConnectedComponent exercises the DA in
// deployment_mode = "connected_component", registering both source and target
// clusters with a shared BRS instance without triggering backup or recovery (COV-05).
func TestRunFullyConfigurableConnectedComponent(t *testing.T) {
	t.Parallel()

	uid := strings.ToLower(random.UniqueID())
	srcPrefix := fmt.Sprintf("ocp-cc-s-%s", uid)
	tgtPrefix := fmt.Sprintf("ocp-cc-t-%s", uid)

	// Provision source and target clusters concurrently to reduce wall-clock time.
	var srcOpts, tgtOpts *terraform.Options
	var srcErr, tgtErr error
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		srcOpts, srcErr = setupTerraformE(t, srcPrefix, "./resources")
	}()
	go func() {
		defer wg.Done()
		tgtOpts, tgtErr = setupTerraformE(t, tgtPrefix, "./resources")
	}()
	wg.Wait()

	defer func() {
		var cleanWg sync.WaitGroup
		var srcCleanErr, tgtCleanErr error
		if srcOpts != nil {
			cleanWg.Add(1)
			go func() {
				defer cleanWg.Done()
				srcCleanErr = cleanupTerraformE(t, srcOpts, srcPrefix)
			}()
		}
		if tgtOpts != nil {
			cleanWg.Add(1)
			go func() {
				defer cleanWg.Done()
				tgtCleanErr = cleanupTerraformE(t, tgtOpts, tgtPrefix)
			}()
		}
		cleanWg.Wait()
		assert.NoError(t, srcCleanErr, "Source cluster cleanup failed")
		assert.NoError(t, tgtCleanErr, "Target cluster cleanup failed")
	}()

	require.NoError(t, srcErr, "Source cluster setup failed")
	require.NoError(t, tgtErr, "Target cluster setup failed")
	require.NotNil(t, srcOpts, "Source cluster setup did not return terraform options")
	require.NotNil(t, tgtOpts, "Target cluster setup did not return terraform options")

	srcKC := terraform.OutputContext(t, context.Background(), srcOpts, "kubeconfig_file_path")
	tgtKC := terraform.OutputContext(t, context.Background(), tgtOpts, "kubeconfig_file_path")
	srcRegion := terraform.OutputContext(t, context.Background(), srcOpts, "region")
	options := newDASchematicOptions(t, "fc-cc", srcRegion, true, true)

	vars := getSchematicTerraformVars(t, srcPrefix, options, srcOpts)
	for i, v := range vars {
		if v.Name == "source_brs_connection_name" {
			vars[i].Value = fmt.Sprintf("%s-cc-src-conn", srcPrefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{Name: "deployment_mode", Value: "connected_component", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_cluster_id", Value: terraform.OutputContext(t, context.Background(), tgtOpts, "workload_cluster_id"), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_cluster_resource_group_id", Value: terraform.OutputContext(t, context.Background(), tgtOpts, "cluster_resource_group_id"), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_cluster_region", Value: terraform.OutputContext(t, context.Background(), tgtOpts, "region"), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_brs_connection_name", Value: fmt.Sprintf("%s-cc-tgt-conn", tgtPrefix), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "create_target_cluster_brs_vpe_gateway", Value: "true", DataType: "bool"},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(opts *testschematic.TestSchematicOptions) error {
		srcRegID := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "source_registration_id")
		tgtRegID := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "target_cluster_registration_id")
		if srcRegID == "" || tgtRegID == "" {
			return fmt.Errorf("expected non-empty source/target registration IDs (src=%q, tgt=%q)", srcRegID, tgtRegID)
		}
		pgMap := extractSchematicMapOutput(opts.LastTestTerraformOutputs, "protection_group_ids")
		if len(pgMap) != 0 {
			return fmt.Errorf("expected empty protection_group_ids in connected_component mode, got %v", pgMap)
		}
		if err := verifyDSCPVCAndPod(t, srcKC, "ibm-brs-data-source-connector", "ibmc-vpc-block-metro-5iops-tier", "vpc.block.csi.ibm.io"); err != nil {
			return fmt.Errorf("source DSC check failed: %w", err)
		}
		if err := verifyDSCPVCAndPod(t, tgtKC, "ibm-brs-data-source-connector", "ibmc-vpc-block-metro-5iops-tier", "vpc.block.csi.ibm.io"); err != nil {
			return fmt.Errorf("target DSC check failed: %w", err)
		}
		brsGUID, brsRegion, brsTenant, err := extractBRSContextFromSchematic(opts)
		if err != nil {
			return err
		}
		if err := verifyDSCPodResolvesBRSPrivateDNS(t, srcKC, brsGUID, brsRegion); err != nil {
			return fmt.Errorf("source VPE DNS check failed: %w", err)
		}
		if err := verifyDSCPodResolvesBRSPrivateDNS(t, tgtKC, brsGUID, brsRegion); err != nil {
			return fmt.Errorf("target VPE DNS check failed: %w", err)
		}
		if _, err := verifyBRSRegistrationExists(brsGUID, brsRegion, brsTenant, srcRegID); err != nil {
			return fmt.Errorf("source registration API check failed: %w", err)
		}
		if _, err := verifyBRSRegistrationExists(brsGUID, brsRegion, brsTenant, tgtRegID); err != nil {
			return fmt.Errorf("target registration API check failed: %w", err)
		}
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableQuiesceHooks exercises application-consistent backup
// protection groups with pre/post snapshot quiescing hooks (COV-06).
func TestRunFullyConfigurableQuiesceHooks(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-qsc-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	t.Cleanup(func() { cleanupTerraform(t, existingTerraformOptions, prefix) })

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)

	quiesceNS := fmt.Sprintf("%s-quiesce-ns", prefix)
	restoredQuiesceNS := fmt.Sprintf("restored-%s", quiesceNS)
	quiesceManifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: quiesce-data
  namespace: %[1]s
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: ibmc-vpc-block-metro-5iops-tier
  resources:
    requests:
      storage: 10Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app-primary
  namespace: %[1]s
spec:
  replicas: 1
  selector:
    matchLabels:
      app: app-primary
  template:
    metadata:
      labels:
        app: app-primary
    spec:
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: test-app
          image: `+busyboxTestImage+`
          command: ["/bin/sh", "-c", "sleep infinity"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: quiesce-data
`, quiesceNS)
	assertProtectableNamespace(t, quiesceNS)
	applyManifestWithRetry(t, kubeconfig, quiesceManifest, fmt.Sprintf("seed quiesce workload in %s", quiesceNS), 10, 10*time.Second)
	t.Cleanup(func() {
		_ = kubectlCmd(kubeconfig, "delete", "namespace", restoredQuiesceNS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", quiesceNS, "--ignore-not-found", "--wait=false").Run()
	})
	qOut, qErr := kubectlRunWithTimeout(6*time.Minute, kubeconfig, "-n", quiesceNS, "rollout", "status", "deployment/app-primary", "--timeout=300s")
	require.NoError(t, qErr, "Quiesce app-primary deployment did not become ready in %s: %s", quiesceNS, string(qOut))

	options := newDASchematicOptions(t, "fc-qsc", clusterRegion, false, true)

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		if v.Name == "source_brs_connection_name" {
			vars[i].Value = fmt.Sprintf("%s-qsc-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{
			Name:     "protection_groups",
			DataType: "list",
			Value: []map[string]interface{}{
				{
					"name":                  fmt.Sprintf("%s-quiesce-pg", prefix),
					"policy_name":           fmt.Sprintf("%s-test-policy", prefix),
					"description":           "Application-consistent backup with pre/post snapshot quiescing hooks",
					"leverage_csi_snapshot": true,
					"delete_snapshots":      true,
					"objects": []map[string]interface{}{
						{
							"name":                        quiesceNS,
							"fail_backup_on_hook_failure": true,
							"quiesce_groups": []map[string]interface{}{
								{
									"quiesce_mode": "kQuiesceTogether",
									"quiesce_rules": []map[string]interface{}{
										{
											"pod_selector_labels": []map[string]interface{}{
												{"key": "app", "value": "app-primary"},
											},
											"pre_snapshot_hooks": []map[string]interface{}{
												{
													"commands":      []string{"sh", "-c", "echo pre-hook-ran > /data/quiesce-pre.txt && sync"},
													"container":     "test-app",
													"fail_on_error": true,
													"timeout":       60,
												},
											},
											"post_snapshot_hooks": []map[string]interface{}{
												{
													"commands":      []string{"sh", "-c", "echo post-hook-ran > /data/quiesce-post.txt"},
													"container":     "test-app",
													"fail_on_error": false,
													"timeout":       30,
												},
											},
										},
									},
								},
							},
						},
					},
				},
			},
		},
		testschematic.TestSchematicTerraformVar{Name: "deployment_mode", Value: "full_backup_recovery", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_type", Value: "same-cluster", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_namespace_prefix", Value: "restored-", DataType: "string"},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(_ *testschematic.TestSchematicOptions) error {
		postOut, err := kubectlCmd(kubeconfig, "-n", quiesceNS, "exec", "deployment/app-primary", "--", "cat", "/data/quiesce-post.txt").CombinedOutput()
		if err != nil || !strings.Contains(string(postOut), "post-hook-ran") {
			return fmt.Errorf("expected post-snapshot hook marker in source %s, got %q (err=%v)", quiesceNS, string(postOut), err)
		}
		pvcPhase, err := kubectlCmd(kubeconfig, "-n", restoredQuiesceNS, "get", "pvc", "quiesce-data", "-o", "jsonpath={.status.phase}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(pvcPhase)) != "Bound" {
			return fmt.Errorf("expected restored PVC quiesce-data in %s to be Bound, got %q (err=%v)", restoredQuiesceNS, string(pvcPhase), err)
		}
		if out, err := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", restoredQuiesceNS, "rollout", "status", "deployment/app-primary", "--timeout=360s"); err != nil { // #nosec G204
			dumpNamespaceDiagnostics(t, kubeconfig, restoredQuiesceNS)
			return fmt.Errorf("restored app-primary deployment did not become ready in %s: %w (%s)", restoredQuiesceNS, err, string(out))
		}
		preOut, err := kubectlCmd(kubeconfig, "-n", restoredQuiesceNS, "exec", "deployment/app-primary", "--", "cat", "/data/quiesce-pre.txt").CombinedOutput()
		if err != nil || !strings.Contains(string(preOut), "pre-hook-ran") {
			return fmt.Errorf("expected pre-snapshot hook marker in restored %s, got %q (err=%v)", restoredQuiesceNS, string(preOut), err)
		}
		// Negative assertion: post-snapshot marker must NOT exist in the restored snapshot
		// (proving pre-hook ran before snapshot and post-hook ran after snapshot).
		if absentOut, absentErr := kubectlCmd(kubeconfig, "-n", restoredQuiesceNS, "exec", "deployment/app-primary", "--", "test", "!", "-f", "/data/quiesce-post.txt").CombinedOutput(); absentErr != nil {
			return fmt.Errorf("expected /data/quiesce-post.txt to be ABSENT in restored %s (proving snapshot ordering), got: %w (%s)", restoredQuiesceNS, absentErr, string(absentOut))
		}
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableMultiZoneHADSC exercises a 3-zone HA Data Source
// Connector deployment (dsc_replicas = 3, dsc_worker_pool_zones = 3) with
// non-default pod CPU/memory sizing on a 3-zone ROKS VPC cluster (COV-08).
func TestRunFullyConfigurableMultiZoneHADSC(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-ha-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources", map[string]interface{}{
		"multi_zone": true,
	})
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	kubeconfig := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "kubeconfig_file_path")
	clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	options := newDASchematicOptions(t, "fc-ha", clusterRegion, false, true)

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		switch v.Name {
		case "dsc_replicas":
			vars[i].Value = "3"
		case "source_brs_connection_name":
			vars[i].Value = fmt.Sprintf("%s-ha-conn", prefix)
		}
	}
	// Use non-default CPU/memory values (defaults are 2/4 CPU, 5Gi/8Gi memory)
	// so PostApplyHook proves custom sizing actually propagated to the DSC pods.
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{Name: "dsc_worker_pool_zones", Value: "3", DataType: "number"},
		testschematic.TestSchematicTerraformVar{Name: "dsc_pod_cpu_requests", Value: "1", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "dsc_pod_cpu_limits", Value: "3", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "dsc_pod_memory_requests", Value: "4Gi", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "dsc_pod_memory_limits", Value: "7Gi", DataType: "string"},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(_ *testschematic.TestSchematicOptions) error {
		const dscNS = "ibm-brs-data-source-connector"
		readyOut, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "statefulset", "dsc", "-o", "jsonpath={.status.readyReplicas}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(readyOut)) != "3" {
			return fmt.Errorf("expected statefulset/dsc readyReplicas=3, got %q (err=%v)", string(readyOut), err)
		}
		zones := map[string]bool{}
		for i := 0; i < 3; i++ {
			podName := fmt.Sprintf("dsc-%d", i)
			pvcName := fmt.Sprintf("primary-vol-%s", podName)
			pvcPhase, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pvc", pvcName, "-o", "jsonpath={.status.phase}").CombinedOutput()
			if err != nil || strings.TrimSpace(string(pvcPhase)) != "Bound" {
				return fmt.Errorf("expected PVC %s to be Bound, got %q (err=%v)", pvcName, string(pvcPhase), err)
			}
			podReady, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pod", podName, "-o", `jsonpath={.status.conditions[?(@.type=="Ready")].status}`).CombinedOutput()
			if err != nil || strings.TrimSpace(string(podReady)) != "True" {
				return fmt.Errorf("expected pod %s Ready=True, got %q (err=%v)", podName, string(podReady), err)
			}
			nodeNameOut, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pod", podName, "-o", "jsonpath={.spec.nodeName}").CombinedOutput()
			if err != nil || strings.TrimSpace(string(nodeNameOut)) == "" {
				return fmt.Errorf("failed reading nodeName for %s: %q (err=%v)", podName, string(nodeNameOut), err)
			}
			zoneOut, err := kubectlCmd(kubeconfig, "get", "node", strings.TrimSpace(string(nodeNameOut)), "-o", `jsonpath={.metadata.labels.topology\.kubernetes\.io/zone}`).CombinedOutput()
			if err != nil || strings.TrimSpace(string(zoneOut)) == "" {
				return fmt.Errorf("failed reading zone label for node %s: %q (err=%v)", string(nodeNameOut), string(zoneOut), err)
			}
			zones[strings.TrimSpace(string(zoneOut))] = true
		}
		if len(zones) != 3 {
			return fmt.Errorf("expected 3 DSC pods spread across 3 distinct zones, got %v", zones)
		}
		resOut, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pod", "dsc-0", "-o", "jsonpath={.spec.containers[0].resources.requests.cpu} {.spec.containers[0].resources.requests.memory} {.spec.containers[0].resources.limits.cpu} {.spec.containers[0].resources.limits.memory}").CombinedOutput()
		if err != nil {
			return fmt.Errorf("failed reading dsc-0 resources: %w (%s)", err, string(resOut))
		}
		fields := strings.Fields(string(resOut))
		if len(fields) != 4 || fields[0] != "1" || fields[1] != "4Gi" || fields[2] != "3" || fields[3] != "7Gi" {
			return fmt.Errorf("expected dsc-0 resources [1 4Gi 3 7Gi], got %v", fields)
		}
		t.Logf("Verified 3-zone HA DSC across zones %v with custom resources %v", zones, fields)
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableSharedWorkerPoolDSC exercises deploying the Data
// Source Connector onto existing cluster worker nodes without creating a
// dedicated DSC worker pool (source_create_dsc_worker_pool = false, COV-09).
func TestRunFullyConfigurableSharedWorkerPoolDSC(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-shr-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	kubeconfig := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "kubeconfig_file_path")
	clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	options := newDASchematicOptions(t, "fc-shr", clusterRegion, false, false)

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		if v.Name == "source_brs_connection_name" {
			vars[i].Value = fmt.Sprintf("%s-shr-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{Name: "source_create_dsc_worker_pool", Value: "false", DataType: "bool"},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(opts *testschematic.TestSchematicOptions) error {
		const dscNS = "ibm-brs-data-source-connector"
		readyOut, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pod", "dsc-0", "-o", `jsonpath={.status.conditions[?(@.type=="Ready")].status}`).CombinedOutput()
		if err != nil || strings.TrimSpace(string(readyOut)) != "True" {
			return fmt.Errorf("expected dsc-0 Ready=True, got %q (err=%v)", string(readyOut), err)
		}
		nodeOut, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pod", "dsc-0", "-o", "jsonpath={.spec.nodeName}").CombinedOutput()
		nodeName := strings.TrimSpace(string(nodeOut))
		if err != nil || nodeName == "" {
			return fmt.Errorf("failed reading dsc-0 nodeName: %q (err=%v)", nodeName, err)
		}
		poolOut, err := kubectlCmd(kubeconfig, "get", "node", nodeName, "-o", `jsonpath={.metadata.labels.ibm-cloud\.kubernetes\.io/worker-pool-name}`).CombinedOutput()
		if err != nil || strings.TrimSpace(string(poolOut)) != "default" {
			return fmt.Errorf("expected dsc-0 to run on 'default' worker pool, got %q (err=%v)", string(poolOut), err)
		}
		allPoolsOut, err := kubectlCmd(kubeconfig, "get", "nodes", "-o", `jsonpath={.items[*].metadata.labels.ibm-cloud\.kubernetes\.io/worker-pool-name}`).CombinedOutput()
		if err != nil {
			return fmt.Errorf("failed listing node worker pools: %w (%s)", err, string(allPoolsOut))
		}
		for _, pool := range strings.Fields(string(allPoolsOut)) {
			if strings.HasPrefix(pool, "dsc-pool-") {
				return fmt.Errorf("unexpected dedicated DSC worker pool %q found when source_create_dsc_worker_pool=false", pool)
			}
		}
		brsGUID, brsRegion, brsTenant, err := extractBRSContextFromSchematic(opts)
		if err != nil {
			return err
		}
		regID := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "source_registration_id")
		if regID == "" {
			return errors.New("expected non-empty source_registration_id output")
		}
		if _, err := verifyBRSRegistrationExists(brsGUID, brsRegion, brsTenant, regID); err != nil {
			return err
		}
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableTaintedNodesDatamover exercises deploying BRS onto a
// cluster with a tainted worker pool (workload=dedicated:NoSchedule) and custom
// datamover_tolerations so cohesity-dm schedules onto the tainted node (COV-10).
func TestRunFullyConfigurableTaintedNodesDatamover(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-tnt-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources", map[string]interface{}{
		"create_tainted_worker_pool": true,
	})
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	kubeconfig := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "kubeconfig_file_path")
	clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	options := newDASchematicOptions(t, "fc-tnt", clusterRegion, false, true)

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		if v.Name == "source_brs_connection_name" {
			vars[i].Value = fmt.Sprintf("%s-tnt-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{
			Name:     "datamover_tolerations",
			DataType: "list",
			Value: []map[string]interface{}{
				{
					"key":      "workload",
					"operator": "Equal",
					"value":    "dedicated",
					"effect":   "NoSchedule",
				},
			},
		},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(_ *testschematic.TestSchematicOptions) error {
		dsNSOut, err := kubectlCmd(kubeconfig, "get", "ds", "-A", "--field-selector=metadata.name=cohesity-dm", "-o", "jsonpath={.items[*].metadata.namespace}").CombinedOutput()
		dsNSFields := strings.Fields(string(dsNSOut))
		dsNS := ""
		if len(dsNSFields) > 0 {
			dsNS = dsNSFields[0]
		}
		if err != nil || dsNS == "" {
			return fmt.Errorf("cohesity-dm DaemonSet not found on cluster: %q (err=%v)", dsNS, err)
		}
		tolOut, err := kubectlCmd(kubeconfig, "-n", dsNS, "get", "ds", "cohesity-dm", "-o", "jsonpath={.spec.template.spec.tolerations}").CombinedOutput()
		if err != nil {
			return fmt.Errorf("failed reading cohesity-dm tolerations in %s: %w (%s)", dsNS, err, string(tolOut))
		}
		var tolerations []struct {
			Key      string `json:"key"`
			Operator string `json:"operator"`
			Value    string `json:"value"`
			Effect   string `json:"effect"`
		}
		if err := json.Unmarshal(tolOut, &tolerations); err != nil {
			return fmt.Errorf("parse cohesity-dm tolerations JSON (%s): %w", string(tolOut), err)
		}
		foundTol := false
		for _, tol := range tolerations {
			if tol.Key == "workload" && tol.Operator == "Equal" && tol.Value == "dedicated" && tol.Effect == "NoSchedule" {
				foundTol = true
				break
			}
		}
		if !foundTol {
			return fmt.Errorf("expected cohesity-dm toleration workload=dedicated:NoSchedule in %s, got %s", dsNS, string(tolOut))
		}
		taintedNodesOut, err := kubectlCmd(kubeconfig, "get", "nodes", "-l", "workload=dedicated", "-o", "jsonpath={.items[*].metadata.name}").CombinedOutput()
		taintedNodes := strings.Fields(string(taintedNodesOut))
		if err != nil || len(taintedNodes) == 0 {
			return fmt.Errorf("expected at least one tainted node with label workload=dedicated, got %q (err=%v)", string(taintedNodesOut), err)
		}
		taintedSet := map[string]bool{}
		for _, n := range taintedNodes {
			taintedSet[n] = true
		}
		podsOut, err := kubectlCmd(kubeconfig, "-n", dsNS, "get", "pods", "-l", "name=cohesity-dm", "-o", "json").CombinedOutput()
		if err != nil {
			return fmt.Errorf("failed listing cohesity-dm pods in %s: %w (%s)", dsNS, err, string(podsOut))
		}
		var podList struct {
			Items []struct {
				Spec struct {
					NodeName string `json:"nodeName"`
				} `json:"spec"`
				Status struct {
					Conditions []struct {
						Type   string `json:"type"`
						Status string `json:"status"`
					} `json:"conditions"`
				} `json:"status"`
			} `json:"items"`
		}
		if err := json.Unmarshal(podsOut, &podList); err != nil {
			return fmt.Errorf("parse cohesity-dm pods JSON: %w", err)
		}
		foundReadyOnTainted := false
		for _, p := range podList.Items {
			if !taintedSet[p.Spec.NodeName] {
				continue
			}
			for _, c := range p.Status.Conditions {
				if c.Type == "Ready" && c.Status == "True" {
					foundReadyOnTainted = true
					break
				}
			}
		}
		if !foundReadyOnTainted {
			return fmt.Errorf("expected a Ready cohesity-dm pod scheduled on tainted node(s) %v in %s", taintedNodes, dsNS)
		}
		t.Logf("Verified cohesity-dm toleration and Ready pod on tainted node(s) %v in %s", taintedNodes, dsNS)
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableDatamoverServiceTypes exercises alternative datamover
// service types (kLoadBalancer, kClusterIp) and custom kHostPort numbers (COV-11).
func TestRunFullyConfigurableDatamoverServiceTypes(t *testing.T) {
	t.Parallel()

	cases := []struct {
		name        string
		shortTag    string
		serviceType string
		hostPort    int
	}{
		{name: "kHostPort_custom_port", shortTag: "dmhp", serviceType: "kHostPort", hostPort: 33770},
		{name: "kLoadBalancer", shortTag: "dmlb", serviceType: "kLoadBalancer"},
		{name: "kClusterIp", shortTag: "dmci", serviceType: "kClusterIp"},
	}

	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			prefix := fmt.Sprintf("ocp-%s-%s", tc.shortTag, strings.ToLower(random.UniqueID()))
			existingTerraformOptions := setupTerraform(t, prefix, "./resources")
			defer cleanupTerraform(t, existingTerraformOptions, prefix)

			kubeconfig := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "kubeconfig_file_path")
			clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
			options := newDASchematicOptions(t, fmt.Sprintf("fc-%s", tc.shortTag), clusterRegion, false, true)

			vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
			for i, v := range vars {
				if v.Name == "source_brs_connection_name" {
					vars[i].Value = fmt.Sprintf("%s-%s-conn", prefix, tc.shortTag)
				}
			}
			vars = append(vars,
				testschematic.TestSchematicTerraformVar{Name: "datamover_service_type", Value: tc.serviceType, DataType: "string"},
			)
			if tc.hostPort > 0 {
				vars = append(vars,
					testschematic.TestSchematicTerraformVar{Name: "datamover_hostport_number", Value: fmt.Sprintf("%d", tc.hostPort), DataType: "number"},
				)
			}
			options.TerraformVars = vars

			options.PostApplyHook = failOnHookErr(t, func(opts *testschematic.TestSchematicOptions) error {
				brsGUID, brsRegion, brsTenant, err := extractBRSContextFromSchematic(opts)
				if err != nil {
					return err
				}
				regID := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "source_registration_id")
				if regID == "" {
					return errors.New("expected non-empty source_registration_id output")
				}
				regObj, err := verifyBRSRegistrationExists(brsGUID, brsRegion, brsTenant, regID)
				if err != nil {
					return err
				}
				k8sParams, _ := regObj["kubernetesParams"].(map[string]interface{})
				gotSvcType, _ := k8sParams["datamoverServiceType"].(string)
				if gotSvcType != tc.serviceType {
					return fmt.Errorf("expected BRS registration datamoverServiceType=%q, got %q", tc.serviceType, gotSvcType)
				}
				if tc.hostPort > 0 {
					if hp, ok := k8sParams["datamoverHostportNumber"].(float64); !ok || int(hp) != tc.hostPort {
						return fmt.Errorf("expected BRS registration datamoverHostportNumber=%d, got %v", tc.hostPort, k8sParams["datamoverHostportNumber"])
					}
				}
				// Verify cohesity-dm DaemonSet exists in brs-backup-agent-* and inspect its port/Service config.
				dsNSOut, err := kubectlCmd(kubeconfig, "get", "ds", "-A", "--field-selector=metadata.name=cohesity-dm", "-o", "jsonpath={.items[*].metadata.namespace}").CombinedOutput()
				dsNSFields := strings.Fields(string(dsNSOut))
				dsNS := ""
				if len(dsNSFields) > 0 {
					dsNS = dsNSFields[0]
				}
				if err != nil || dsNS == "" {
					return fmt.Errorf("cohesity-dm DaemonSet not found on cluster: %q (err=%v)", dsNS, err)
				}
				switch tc.serviceType {
				case "kHostPort":
					portOut, portStderr, err := runCommandCaptureStdout(kubectlCmd(kubeconfig, "-n", dsNS, "get", "ds", "cohesity-dm", "-o", "jsonpath={.spec.template.spec.containers[*].ports[*].hostPort}"))
					wantPort := fmt.Sprintf("%d", tc.hostPort)
					foundPort := false
					for _, p := range strings.Fields(string(portOut)) {
						if p == wantPort {
							foundPort = true
							break
						}
					}
					if err != nil || !foundPort {
						specOut, _ := kubectlCmd(kubeconfig, "-n", dsNS, "get", "ds", "cohesity-dm", "-o", "jsonpath={.spec.template.spec}").CombinedOutput()
						return fmt.Errorf("expected cohesity-dm container hostPort %d in %s, got ports=%q stderr=%q (err=%v, podSpec=%s)", tc.hostPort, dsNS, strings.TrimSpace(string(portOut)), portStderr, err, strings.TrimSpace(string(specOut)))
					}
				case "kClusterIp", "kLoadBalancer":
					// In backup_only idle state BRS creates no persistent Service in brs-backup-agent-*
					// (Services are created on demand for active jobs); log live ports and Services for
					// visibility while asserting datamoverServiceType on the BRS registration above.
					portsOut, _ := kubectlCmd(kubeconfig, "-n", dsNS, "get", "ds", "cohesity-dm", "-o", "jsonpath={.spec.template.spec.containers[*].ports}").CombinedOutput()
					svcOut, _ := kubectlCmd(kubeconfig, "-n", dsNS, "get", "svc", "-o", "wide").CombinedOutput()
					t.Logf("%s in %s — cohesity-dm ports=%q, services=%q", tc.serviceType, dsNS, strings.TrimSpace(string(portsOut)), strings.TrimSpace(string(svcOut)))
				}
				t.Logf("Verified datamover service type %s (hostPort=%d) in BRS API and namespace %s", tc.serviceType, tc.hostPort, dsNS)
				return nil
			})

			require.NoError(t, options.RunSchematicTest(), "This should not have errored")
		})
	}
}

// TestRunFullyConfigurableNonCSIBackup exercises protection groups configured
// for non-CSI / non-snapshot volume backups with volume_backup_failure = true
// and enable_indexing = false, plus full backup & restore verification (COV-12).
func TestRunFullyConfigurableNonCSIBackup(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-ncsi-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	t.Cleanup(func() { cleanupTerraform(t, existingTerraformOptions, prefix) })

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)

	nonCSINS := fmt.Sprintf("%s-noncsi-ns", prefix)
	restoredNS := fmt.Sprintf("restored-%s", nonCSINS)
	const markerValue = "cov-12-non-csi-volume-intact"
	nonCSIManifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: noncsi-data
  namespace: %[1]s
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: ibmc-vpc-block-metro-5iops-tier
  resources:
    requests:
      storage: 10Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: noncsi-app
  namespace: %[1]s
spec:
  replicas: 1
  selector:
    matchLabels:
      app: noncsi-app
  template:
    metadata:
      labels:
        app: noncsi-app
    spec:
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: `+busyboxTestImage+`
          command: ["/bin/sh", "-c", "sleep infinity"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: noncsi-data
`, nonCSINS)
	assertProtectableNamespace(t, nonCSINS)
	applyManifestWithRetry(t, kubeconfig, nonCSIManifest, fmt.Sprintf("seed non-CSI PVC workload in %s", nonCSINS), 15, 10*time.Second)
	t.Cleanup(func() {
		_ = kubectlCmd(kubeconfig, "delete", "namespace", restoredNS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", nonCSINS, "--ignore-not-found", "--wait=false").Run()
	})
	rollOut, rollErr := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", nonCSINS, "rollout", "status", "deployment/noncsi-app", "--timeout=360s")
	if rollErr != nil {
		dumpNamespaceDiagnostics(t, kubeconfig, nonCSINS)
	}
	require.NoError(t, rollErr, "Source noncsi-app deployment did not become ready in %s: %s", nonCSINS, string(rollOut))
	seedPodFile(t, kubeconfig, nonCSINS, "noncsi-app", "app", "/data/marker.txt", markerValue)

	options := newDASchematicOptions(t, "fc-ncsi", clusterRegion, false, true)
	nonCSIPGName := fmt.Sprintf("%s-non-csi-pg", prefix)

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		if v.Name == "source_brs_connection_name" {
			vars[i].Value = fmt.Sprintf("%s-ncsi-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{Name: "deployment_mode", Value: "full_backup_recovery", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_type", Value: "same-cluster", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_namespace_prefix", Value: "restored-", DataType: "string"},
		testschematic.TestSchematicTerraformVar{
			Name:     "protection_groups",
			DataType: "list",
			Value: []map[string]interface{}{
				{
					"name":                  nonCSIPGName,
					"policy_name":           fmt.Sprintf("%s-test-policy", prefix),
					"description":           "Non-CSI / non-snapshot backup with fail-on-volume-error and indexing disabled",
					"leverage_csi_snapshot": false,
					"non_snapshot_backup":   true,
					"volume_backup_failure": true,
					"enable_indexing":       false,
					"delete_snapshots":      true,
					"objects": []map[string]interface{}{
						{
							"name": nonCSINS,
						},
					},
				},
			},
		},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(opts *testschematic.TestSchematicOptions) error {
		brsGUID, brsRegion, brsTenant, err := extractBRSContextFromSchematic(opts)
		if err != nil {
			return err
		}
		pgMap := extractSchematicMapOutput(opts.LastTestTerraformOutputs, "protection_group_ids")
		pgID := numericBRSID(pgMap[nonCSIPGName])
		if pgID == "" {
			return fmt.Errorf("missing protection_group_ids[%q] in outputs: %v", nonCSIPGName, pgMap)
		}
		pgBody, err := brsAPIGet(brsGUID, brsRegion, brsTenant, fmt.Sprintf("/v2/data-protect/protection-groups/%s", pgID))
		if err != nil {
			return err
		}
		var pgResp struct {
			KubernetesParams struct {
				LeverageCSISnapshot bool `json:"leverageCsiSnapshot"`
				NonSnapshotBackup   bool `json:"nonSnapshotBackup"`
				VolumeBackupFailure bool `json:"volumeBackupFailure"`
				EnableIndexing      bool `json:"enableIndexing"`
			} `json:"kubernetesParams"`
		}
		if err := json.Unmarshal(pgBody, &pgResp); err != nil {
			return fmt.Errorf("parse PG JSON: %w", err)
		}
		kp := pgResp.KubernetesParams
		if kp.LeverageCSISnapshot || !kp.NonSnapshotBackup || !kp.VolumeBackupFailure || kp.EnableIndexing {
			return fmt.Errorf("unexpected non-CSI PG flags: %+v", kp)
		}
		// Verify restored PVC + pod + out-of-band marker survived non-CSI backup & restore.
		pvcPhase, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "pvc", "noncsi-data", "-o", "jsonpath={.status.phase}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(pvcPhase)) != "Bound" {
			return fmt.Errorf("expected restored PVC noncsi-data in %s to be Bound, got %q (err=%v)", restoredNS, string(pvcPhase), err)
		}
		if out, err := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", restoredNS, "rollout", "status", "deployment/noncsi-app", "--timeout=360s"); err != nil { // #nosec G204
			dumpNamespaceDiagnostics(t, kubeconfig, restoredNS)
			return fmt.Errorf("restored noncsi-app deployment did not become ready in %s: %w (%s)", restoredNS, err, string(out))
		}
		got, err := kubectlExecReadRetry(t, kubeconfig, restoredNS, "deployment/noncsi-app", "app", "/data/marker.txt", 6, 10*time.Second)
		if err != nil || got != markerValue {
			return fmt.Errorf("expected restored non-CSI marker %q in %s, got %q (err=%v)", markerValue, restoredNS, got, err)
		}
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableMultiPGRecoverySelection exercises explicit
// recovery_protection_group_name selection when multiple protection groups are
// defined in full_backup_recovery mode (COV-14).
func TestRunFullyConfigurableMultiPGRecoverySelection(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-mpg-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	t.Cleanup(func() { cleanupTerraform(t, existingTerraformOptions, prefix) })

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)
	primaryNS := fmt.Sprintf("%s-mpg-pri", prefix)
	secondaryNS := fmt.Sprintf("%s-mpg-sec", prefix)
	seedSimpleNamespace(t, kubeconfig, primaryNS)
	seedSimpleNamespace(t, kubeconfig, secondaryNS)
	restoredPrimaryNS := fmt.Sprintf("restored-sec-%s", primaryNS)
	restoredSecondaryNS := fmt.Sprintf("restored-sec-%s", secondaryNS)
	t.Cleanup(func() {
		_ = kubectlCmd(kubeconfig, "delete", "namespace", restoredSecondaryNS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", restoredPrimaryNS, "--ignore-not-found", "--wait=false").Run()
	})

	options := newDASchematicOptions(t, "fc-mpg", clusterRegion, false, true)

	primaryPGName := fmt.Sprintf("%s-pg-primary", prefix)
	secondaryPGName := fmt.Sprintf("%s-pg-secondary", prefix)
	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		if v.Name == "source_brs_connection_name" {
			vars[i].Value = fmt.Sprintf("%s-mpg-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{Name: "deployment_mode", Value: "full_backup_recovery", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_type", Value: "same-cluster", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_protection_group_name", Value: secondaryPGName, DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_namespace_prefix", Value: "restored-sec-", DataType: "string"},
		testschematic.TestSchematicTerraformVar{
			Name:     "protection_groups",
			DataType: "list",
			Value: []map[string]interface{}{
				{
					"name":             primaryPGName,
					"policy_name":      fmt.Sprintf("%s-test-policy", prefix),
					"delete_snapshots": true,
					"objects":          []map[string]interface{}{{"name": primaryNS}},
				},
				{
					"name":             secondaryPGName,
					"policy_name":      fmt.Sprintf("%s-test-policy", prefix),
					"delete_snapshots": true,
					"objects":          []map[string]interface{}{{"name": secondaryNS}},
				},
			},
		},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(opts *testschematic.TestSchematicOptions) error {
		gotRecPG := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "recovery_protection_group_name")
		if gotRecPG != secondaryPGName {
			return fmt.Errorf("expected recovery_protection_group_name=%q, got %q", secondaryPGName, gotRecPG)
		}
		pgMap := extractSchematicMapOutput(opts.LastTestTerraformOutputs, "protection_group_ids")
		if pgMap[primaryPGName] == "" || pgMap[secondaryPGName] == "" {
			return fmt.Errorf("expected both %s and %s in protection_group_ids, got %v", primaryPGName, secondaryPGName, pgMap)
		}
		if cmOut, err := kubectlCmd(kubeconfig, "-n", restoredSecondaryNS, "get", "configmap", "brs-seed").CombinedOutput(); err != nil {
			return fmt.Errorf("expected ConfigMap/brs-seed in restored secondary namespace %s: %w (%s)", restoredSecondaryNS, err, string(cmOut))
		}
		// Negative assertion: primary PG's namespace must NOT have been restored.
		if priOut, err := kubectlCmd(kubeconfig, "get", "namespace", restoredPrimaryNS).CombinedOutput(); err == nil {
			return fmt.Errorf("expected primary namespace NOT to be restored as %s, but it exists: %s", restoredPrimaryNS, string(priOut))
		}
		t.Logf("Verified multi-PG recovery restored %s and did NOT restore %s", restoredSecondaryNS, restoredPrimaryNS)
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableHeterogeneousIKSToROKS exercises heterogeneous
// cross-cluster recovery from an IKS VPC source cluster to a ROKS VPC target
// cluster using source/target kube_type and connection_env_type overrides,
// seeding a real PVC-backed workload with an out-of-band marker and verifying
// restored PVC + data integrity on the target ROKS cluster (COV-15).
func TestRunFullyConfigurableHeterogeneousIKSToROKS(t *testing.T) {
	t.Parallel()

	uid := strings.ToLower(random.UniqueID())
	srcPrefix := fmt.Sprintf("iks-het-s-%s", uid)
	tgtPrefix := fmt.Sprintf("ocp-het-t-%s", uid)

	// Provision IKS source cluster and ROKS target cluster concurrently.
	var srcOpts, tgtOpts *terraform.Options
	var srcErr, tgtErr error
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		srcOpts, srcErr = setupTerraformE(t, srcPrefix, "./resources", map[string]interface{}{
			"use_iks": true,
		})
	}()
	go func() {
		defer wg.Done()
		tgtOpts, tgtErr = setupTerraformE(t, tgtPrefix, "./resources")
	}()
	wg.Wait()

	defer func() {
		var cleanWg sync.WaitGroup
		var srcCleanErr, tgtCleanErr error
		if srcOpts != nil {
			cleanWg.Add(1)
			go func() {
				defer cleanWg.Done()
				srcCleanErr = cleanupTerraformE(t, srcOpts, srcPrefix)
			}()
		}
		if tgtOpts != nil {
			cleanWg.Add(1)
			go func() {
				defer cleanWg.Done()
				tgtCleanErr = cleanupTerraformE(t, tgtOpts, tgtPrefix)
			}()
		}
		cleanWg.Wait()
		assert.NoError(t, srcCleanErr, "Source IKS cluster cleanup failed")
		assert.NoError(t, tgtCleanErr, "Target ROKS cluster cleanup failed")
	}()

	require.NoError(t, srcErr, "Source IKS cluster setup failed")
	require.NoError(t, tgtErr, "Target ROKS cluster setup failed")
	require.NotNil(t, srcOpts, "Source IKS cluster setup did not return terraform options")
	require.NotNil(t, tgtOpts, "Target ROKS cluster setup did not return terraform options")

	srcClusterID := terraform.OutputContext(t, context.Background(), srcOpts, "workload_cluster_id")
	tgtClusterID := terraform.OutputContext(t, context.Background(), tgtOpts, "workload_cluster_id")

	srcKubeconfig := fetchClusterKubeconfig(t, srcClusterID)
	defer os.Remove(srcKubeconfig) //nolint:errcheck
	tgtKubeconfig := fetchClusterKubeconfig(t, tgtClusterID)
	defer os.Remove(tgtKubeconfig) //nolint:errcheck

	srcNS := fmt.Sprintf("%s-het-ns", srcPrefix)
	assertProtectableNamespace(t, srcNS)
	restoredNS := fmt.Sprintf("restored-het-%s", srcNS)
	markerValue := fmt.Sprintf("cov-15-iks-to-roks-%s", uid)
	workloadSC := "ibmc-vpc-block-metro-5iops-tier"

	// Portable workload manifest: no hardcoded runAsUser / runAsNonRoot so busybox
	// runs cleanly on source IKS (image USER 0) AND is automatically mutated by
	// OpenShift restricted-v2 SCC on target ROKS. Container only sleeps so the
	// marker file can NEVER be self-seeded after restore.
	manifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: het-data
  namespace: %[1]s
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: %[2]s
  resources:
    requests:
      storage: 10Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: het-app
  namespace: %[1]s
spec:
  replicas: 1
  selector:
    matchLabels:
      app: het-app
  template:
    metadata:
      labels:
        app: het-app
    spec:
      containers:
        - name: app
          image: `+busyboxTestImage+`
          command:
            - /bin/sh
            - -c
            - "sleep infinity"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
            seccompProfile:
              type: RuntimeDefault
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: het-data
`, srcNS, workloadSC)

	applyManifestWithRetry(t, srcKubeconfig, manifest, fmt.Sprintf("heterogeneous IKS workload in %s", srcNS), 25, 10*time.Second)

	defer func() {
		_ = kubectlCmd(srcKubeconfig, "delete", "ns", srcNS, "--ignore-not-found=true", "--wait=false").Run()
		_ = kubectlCmd(tgtKubeconfig, "delete", "ns", restoredNS, "--ignore-not-found=true", "--wait=false").Run()
	}()

	rolloutOut, rolloutErr := kubectlRunWithTimeout(7*time.Minute, srcKubeconfig, "-n", srcNS, "rollout", "status", "deployment/het-app", "--timeout=360s")
	if rolloutErr != nil {
		dumpNamespaceDiagnostics(t, srcKubeconfig, srcNS)
	}
	require.NoError(t, rolloutErr, "Source het-app deployment did not become ready on IKS in %s: %s", srcNS, string(rolloutOut))

	// Write unique out-of-band marker AFTER rollout and BEFORE backup so restored
	// data verification cannot pass on an empty PVC. Permissions (0755/0644) ensure
	// OpenShift's arbitrary restricted-v2 UID can read the restored file on ROKS.
	writeCmd := kubectlCmd(
		srcKubeconfig, "-n", srcNS,
		"exec", "deployment/het-app", "-c", "app", "--",
		"/bin/sh", "-c", fmt.Sprintf("chmod 0755 /data && printf '%%s\\n' '%s' > /data/marker.txt && chmod 0644 /data/marker.txt && sync", markerValue),
	)
	writeOut, writeErr := writeCmd.CombinedOutput()
	require.NoError(t, writeErr, "Failed to write out-of-band marker on source IKS pod: %s", string(writeOut))
	t.Logf("Seeded IKS source namespace %s with out-of-band PVC marker %s", srcNS, markerValue)

	srcRegion := terraform.OutputContext(t, context.Background(), srcOpts, "region")
	options := newDASchematicOptions(t, "fc-het", srcRegion, true, true)

	vars := getSchematicTerraformVars(t, srcPrefix, options, srcOpts)
	for i, v := range vars {
		switch v.Name {
		case "enable_auto_protect":
			vars[i].Value = "false"
		case "source_kube_type":
			vars[i].Value = "kubernetes"
		case "source_connection_env_type":
			vars[i].Value = "kIksVpc"
		case "source_brs_connection_name":
			vars[i].Value = fmt.Sprintf("%s-het-src-conn", srcPrefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{Name: "deployment_mode", Value: "full_backup_recovery", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_type", Value: "cross-cluster", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_namespace_prefix", Value: "restored-het-", DataType: "string"},
		testschematic.TestSchematicTerraformVar{
			Name:     "protection_groups",
			DataType: "list",
			Value: []map[string]interface{}{
				{
					"name":                  fmt.Sprintf("%s-het-pg", srcPrefix),
					"policy_name":           fmt.Sprintf("%s-test-policy", srcPrefix),
					"leverage_csi_snapshot": true,
					"delete_snapshots":      true,
					"objects": []map[string]interface{}{
						{"name": srcNS},
					},
				},
			},
		},
		testschematic.TestSchematicTerraformVar{Name: "target_cluster_id", Value: tgtClusterID, DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_cluster_resource_group_id", Value: terraform.OutputContext(t, context.Background(), tgtOpts, "cluster_resource_group_id"), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_cluster_region", Value: terraform.OutputContext(t, context.Background(), tgtOpts, "region"), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_kube_type", Value: "openshift", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_connection_env_type", Value: "kRoksVpc", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_brs_connection_name", Value: fmt.Sprintf("%s-het-tgt-conn", tgtPrefix), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "create_target_cluster_brs_vpe_gateway", Value: "true", DataType: "bool"},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(o *testschematic.TestSchematicOptions) error {
		// 1. Verify restored namespace exists on target ROKS cluster
		if nsOut, err := kubectlCmd(tgtKubeconfig, "get", "ns", restoredNS).CombinedOutput(); err != nil {
			return fmt.Errorf("restored namespace %s not found on target ROKS cluster %s: %w (%s)", restoredNS, tgtClusterID, err, string(nsOut))
		}

		// 2. Verify restored PVC is Bound on expected VPC Block StorageClass
		pvcPhaseOut, err := kubectlCmd(tgtKubeconfig, "-n", restoredNS, "get", "pvc", "het-data", "-o", "jsonpath={.status.phase}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(pvcPhaseOut)) != "Bound" {
			dumpNamespaceDiagnostics(t, tgtKubeconfig, restoredNS)
			return fmt.Errorf("expected restored PVC het-data in %s to be Bound, got %q (err=%v)", restoredNS, strings.TrimSpace(string(pvcPhaseOut)), err)
		}
		pvcSCOut, _ := kubectlCmd(tgtKubeconfig, "-n", restoredNS, "get", "pvc", "het-data", "-o", "jsonpath={.spec.storageClassName}").CombinedOutput()
		if strings.TrimSpace(string(pvcSCOut)) != workloadSC {
			return fmt.Errorf("expected restored PVC het-data StorageClass %q, got %q", workloadSC, strings.TrimSpace(string(pvcSCOut)))
		}

		// 3. Wait for restored Deployment rollout and pod Ready on target ROKS
		if rollOut, err := kubectlRunWithTimeout(11*time.Minute, tgtKubeconfig, "-n", restoredNS, "rollout", "status", "deployment/het-app", "--timeout=600s"); err != nil {
			dumpNamespaceDiagnostics(t, tgtKubeconfig, restoredNS)
			return fmt.Errorf("restored het-app deployment did not become ready in %s on target ROKS: %w (%s)", restoredNS, err, string(rollOut))
		}
		if waitOut, err := kubectlRunWithTimeout(6*time.Minute, tgtKubeconfig, "-n", restoredNS, "wait", "--for=condition=Ready", "pod", "-l", "app=het-app", "--timeout=300s"); err != nil {
			dumpNamespaceDiagnostics(t, tgtKubeconfig, restoredNS)
			return fmt.Errorf("restored het-app pod did not reach Ready in %s: %w (%s)", restoredNS, err, string(waitOut))
		}

		// 4. Verify out-of-band marker survived heterogeneous IKS->ROKS PVC restore
		var catOut []byte
		var catErr error
		for attempt := 1; attempt <= 6; attempt++ {
			catOut, catErr = kubectlCmd(tgtKubeconfig, "-n", restoredNS, "exec", "deployment/het-app", "-c", "app", "--", "cat", "/data/marker.txt").CombinedOutput()
			if catErr == nil && strings.TrimSpace(string(catOut)) == markerValue {
				break
			}
			time.Sleep(10 * time.Second)
		}
		if catErr != nil || strings.TrimSpace(string(catOut)) != markerValue {
			dumpNamespaceDiagnostics(t, tgtKubeconfig, restoredNS)
			return fmt.Errorf("expected restored marker %q in %s/het-app:/data/marker.txt, got %q (err=%v)", markerValue, restoredNS, strings.TrimSpace(string(catOut)), catErr)
		}

		t.Logf("Verified heterogeneous IKS (%s) -> ROKS (%s) restore in %s: PVC het-data Bound (%s), pod Ready, marker=%s", srcClusterID, tgtClusterID, restoredNS, workloadSC, markerValue)
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableCustomImagesAndChartURI exercises explicit
// dsc_chart_uri pinning and registration_images overrides for private
// or air-gapped registry deployments (COV-17).
func TestRunFullyConfigurableCustomImagesAndChartURI(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-img-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	kubeconfig := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "kubeconfig_file_path")
	clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	options := newDASchematicOptions(t, "fc-img", clusterRegion, false, true)

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		if v.Name == "source_brs_connection_name" {
			vars[i].Value = fmt.Sprintf("%s-img-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{
			Name:     "dsc_chart_uri",
			DataType: "string",
			Value:    "oci://icr.io/brs-charts/brs-ds-connector-chart:7.3.13-release-20261002-46146703@sha256:7add3258775c29182333794222ffac4b0d77f6bd176c3e4c042f53f6332cfae1", // pragma: allowlist secret
		},
		testschematic.TestSchematicTerraformVar{
			Name:     "registration_images",
			DataType: "object",
			Value: map[string]interface{}{
				"data_mover":                  "icr.io/ext/brs/cohesity-datamover:7.3.13",
				"cohesity_dataprotect_plugin": "icr.io/ext/brs/cohesity-dataprotect-plugin:7.3.13",
				"velero":                      "icr.io/ext/brs/oadp-velero:1.6.0",
				"velero_aws_plugin":           "icr.io/ext/brs/oadp-velero-plugin-for-aws:1.6.0",
				"velero_openshift_plugin":     "icr.io/ext/brs/oadp-velero-plugin-for-openshift:1.6.0",
			},
		},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(_ *testschematic.TestSchematicOptions) error {
		const dscNS = "ibm-brs-data-source-connector"
		readyOut, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pod", "dsc-0", "-o", `jsonpath={.status.conditions[?(@.type=="Ready")].status}`).CombinedOutput()
		if err != nil || strings.TrimSpace(string(readyOut)) != "True" {
			return fmt.Errorf("expected dsc-0 Ready=True, got %q (err=%v)", string(readyOut), err)
		}
		helmOut, helmStderr, err := runCommandCaptureStdout(exec.Command("helm", "list", "-n", dscNS, "--kubeconfig", kubeconfig, "-o", "json")) // #nosec G204
		if err != nil {
			return fmt.Errorf("helm list failed in %s: %w (%s)", dscNS, err, helmStderr)
		}
		if !strings.Contains(string(helmOut), "7.3.13-release-20261002-46146703") {
			return fmt.Errorf("expected pinned Helm chart version 7.3.13-release-20261002-46146703 in %s, got: %s", dscNS, string(helmOut))
		}
		dsNSOut, err := kubectlCmd(kubeconfig, "get", "ds", "-A", "--field-selector=metadata.name=cohesity-dm", "-o", "jsonpath={.items[*].metadata.namespace}").CombinedOutput()
		dsNSFields := strings.Fields(string(dsNSOut))
		dsNS := ""
		if len(dsNSFields) > 0 {
			dsNS = dsNSFields[0]
		}
		if err != nil || dsNS == "" {
			return fmt.Errorf("cohesity-dm namespace not found: %q (err=%v)", dsNS, err)
		}
		imgOut, err := kubectlCmd(kubeconfig, "-n", dsNS, "get", "pods", "-o", "jsonpath={.items[*].spec.containers[*].image} {.items[*].spec.initContainers[*].image}").CombinedOutput()
		if err != nil {
			return fmt.Errorf("failed listing pod images in %s: %w (%s)", dsNS, err, string(imgOut))
		}
		for _, wantImg := range []string{
			"icr.io/ext/brs/cohesity-datamover:7.3.13",
			"icr.io/ext/brs/oadp-velero:1.6.0",
		} {
			if !strings.Contains(string(imgOut), wantImg) {
				return fmt.Errorf("expected custom image %q in %s pods, got: %s", wantImg, dsNS, string(imgOut))
			}
		}
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableAdvancedPolicies exercises advanced DA var.policies
// features: WORM DataLock (Administrative mode with short retention for clean
// teardown), week_schedule, blackout_window, and mixing
// create_new_policy = true with create_new_policy = false (COV-18).
func TestRunFullyConfigurableAdvancedPolicies(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-pol-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	t.Cleanup(func() { cleanupTerraform(t, existingTerraformOptions, prefix) })

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)
	polNS := fmt.Sprintf("%s-pol-ns", prefix)
	seedSimpleNamespace(t, kubeconfig, polNS)

	options := newDASchematicOptions(t, "fc-pol", clusterRegion, false, true)

	advPolicyName := fmt.Sprintf("%s-adv-policy", prefix)
	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		switch v.Name {
		case "source_brs_connection_name":
			vars[i].Value = fmt.Sprintf("%s-pol-conn", prefix)
		case "policies":
			vars[i].Value = []map[string]interface{}{
				{
					"name":              advPolicyName,
					"create_new_policy": true,
					"schedule": map[string]interface{}{
						"unit": "Weeks",
						"week_schedule": map[string]interface{}{
							"day_of_week": []string{"Monday", "Thursday"},
						},
					},
					"retention": map[string]interface{}{
						"duration": 2,
						"unit":     "Days",
						"data_lock_config": map[string]interface{}{
							"mode":     "Administrative",
							"unit":     "Days",
							"duration": 1,
						},
					},
					// extended_retention is intentionally omitted: the BRS API requires a
					// full backup schedule for run_type "Full" (the only allowed value),
					// and the policies variable has no way to set one.
					"blackout_window": []map[string]interface{}{
						{
							"day": "Sunday",
							"start_time": map[string]interface{}{
								"hour":      2,
								"minute":    0,
								"time_zone": "UTC",
							},
							"end_time": map[string]interface{}{
								"hour":      4,
								"minute":    0,
								"time_zone": "UTC",
							},
						},
					},
					// run_timeouts is intentionally omitted: the shared au-syd BRS instance does
					// not have the MagnetoJobAutoCancellation feature flag enabled. Validation
					// of run_timeouts remains covered by da_validations.tftest.hcl.
				},
				{
					"name":              "Basic",
					"create_new_policy": false,
				},
			}
		}
	}
	vars = append(vars, testschematic.TestSchematicTerraformVar{
		Name:     "protection_groups",
		DataType: "list(object)",
		Value: []map[string]interface{}{
			{
				"name":             fmt.Sprintf("%s-adv-pol-pg", prefix),
				"policy_name":      advPolicyName,
				"delete_snapshots": true,
				"objects": []map[string]interface{}{
					{"name": polNS},
				},
			},
		},
	})
	options.TerraformVars = vars
	options.IgnoreUpdates.List = append(options.IgnoreUpdates.List,
		// ibm v2.12.0 reports drift on blackout_window.config_id (non-empty -> null)
		// and start_time/end_time.time_zone (+ "UTC") during the consistency plan.
		// testhelper.Exemptions only supports whole-resource addresses, so PostApplyHook
		// below reads the live policy back from the BRS API to verify schedule, WORM
		// DataLock, and blackout_window fields directly.
		fmt.Sprintf(`module.brs_instance.ibm_backup_recovery_protection_policy.protection_policy["%s"]`, advPolicyName),
	)

	options.PostApplyHook = failOnHookErr(t, func(opts *testschematic.TestSchematicOptions) error {
		brsGUID, brsRegion, brsTenant, err := extractBRSContextFromSchematic(opts)
		if err != nil {
			return err
		}
		body, err := brsAPIGet(brsGUID, brsRegion, brsTenant, "/v2/data-protect/policies")
		if err != nil {
			return err
		}
		if err := validateAdvancedPoliciesResponse(body, advPolicyName, brsGUID); err != nil {
			return err
		}
		t.Logf("Verified BRS policies %q (weekly Mon+Thu, 2d retention, 1d Administrative DataLock, Sun 02:00-04:00 UTC blackout) and \"Basic\"", advPolicyName)
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableNewBRSInstance exercises provisioning a brand-new
// BRS instance via the DA (create_new_brs_instance = true, without
// existing_brs_instance_crn) and registering a cluster against it (COV-18).
func TestRunFullyConfigurableNewBRSInstance(t *testing.T) {
	if os.Getenv("RUN_NEW_BRS_INSTANCE") != "true" {
		t.Skip("Skipping new BRS instance provisioning E2E (COV-19): IBM Cloud BRS broker rejects provisioning in this allowlisted internal account without an internal 'custom-prov-code' parameter (HTTP 422). Plan-time wiring for create_new_brs_instance=true is verified in da_validations.tftest.hcl. Set RUN_NEW_BRS_INSTANCE=true on a standard account to run.")
	}
	t.Parallel()

	prefix := fmt.Sprintf("ocp-brs-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	kubeconfig := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "kubeconfig_file_path")
	clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	options := newDASchematicOptions(t, "fc-newbrs", clusterRegion, false, true)

	baseVars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	vars := make([]testschematic.TestSchematicTerraformVar, 0, len(baseVars)+3)
	for _, v := range baseVars {
		if v.Name == "existing_brs_instance_crn" {
			continue
		}
		if v.Name == "source_brs_connection_name" {
			v.Value = fmt.Sprintf("%s-newbrs-conn", prefix)
		}
		vars = append(vars, v)
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{
			Name:     "create_new_brs_instance",
			DataType: "bool",
			Value:    "true",
		},
		testschematic.TestSchematicTerraformVar{
			Name:     "brs_instance_name",
			DataType: "string",
			Value:    fmt.Sprintf("%s-brs", prefix),
		},
		testschematic.TestSchematicTerraformVar{
			Name:     "resource_tags",
			DataType: "list(string)",
			Value:    []string{"test:cov-18"},
		},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(opts *testschematic.TestSchematicOptions) error {
		brsCRN := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "brs_instance_crn")
		if brsCRN == "" || brsCRN == existing_brs_instance_crn {
			return fmt.Errorf("expected newly provisioned brs_instance_crn distinct from %q, got %q", existing_brs_instance_crn, brsCRN)
		}
		regID := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "source_registration_id")
		if regID == "" {
			return errors.New("expected non-empty source_registration_id on new BRS instance")
		}
		brsGUID, brsRegion, brsTenant, err := extractBRSContextFromSchematic(opts)
		if err != nil {
			return err
		}
		if _, err := verifyBRSRegistrationExists(brsGUID, brsRegion, brsTenant, regID); err != nil {
			return err
		}
		readyOut, err := kubectlCmd(kubeconfig, "-n", "ibm-brs-data-source-connector", "get", "pod", "dsc-0", "-o", `jsonpath={.status.conditions[?(@.type=="Ready")].status}`).CombinedOutput()
		if err != nil || strings.TrimSpace(string(readyOut)) != "True" {
			return fmt.Errorf("expected dsc-0 Ready=True on new BRS instance, got %q (err=%v)", string(readyOut), err)
		}
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// validateAdvancedPGResponse structurally validates the persisted fields of the
// BRS protection group created by TestRunFullyConfigurableAdvancedPGFiltersAndTags.
// BRS returns "advancedConfigs": null on GET for kKubernetes PGs (apply/idempotency
// and unit tests cover advanced_configs), so this checks all persisted fields.
func validateAdvancedPGResponse(pgBody []byte, advPGName string) error {
	var pg struct {
		Name             string `json:"name"`
		Priority         string `json:"priority"`
		AbortInBlackouts bool   `json:"abortInBlackouts"`
		KubernetesParams struct {
			LabelIDs                             [][]int64 `json:"labelIds"`
			ClusterScopedResourceInclusionPolicy string    `json:"clusterScopedResourceInclusionPolicy"`
			IncludeParams                        struct {
				SelectedResources []struct {
					APIGroup        string `json:"apiGroup"`
					Version         string `json:"version"`
					Kind            string `json:"kind"`
					Name            string `json:"name"`
					IsClusterScoped bool   `json:"isClusterScoped"`
				} `json:"selectedResources"`
			} `json:"includeParams"`
			ExcludeParams struct {
				LabelCombinationMethod string `json:"labelCombinationMethod"`
				LabelVector            []struct {
					Key   string `json:"key"`
					Value string `json:"value"`
				} `json:"labelVector"`
			} `json:"excludeParams"`
		} `json:"kubernetesParams"`
	}
	if err := json.Unmarshal(pgBody, &pg); err != nil {
		return fmt.Errorf("failed parsing BRS PG %s JSON: %w (raw: %s)", advPGName, err, string(pgBody))
	}
	if pg.Name != advPGName {
		return fmt.Errorf("expected BRS PG name=%q, got %q (raw: %s)", advPGName, pg.Name, string(pgBody))
	}
	if pg.Priority != "kHigh" {
		return fmt.Errorf("expected BRS PG %s priority=\"kHigh\", got %q (raw: %s)", advPGName, pg.Priority, string(pgBody))
	}
	if !pg.AbortInBlackouts {
		return fmt.Errorf("expected BRS PG %s abortInBlackouts=true, got false (raw: %s)", advPGName, string(pgBody))
	}
	kp := pg.KubernetesParams
	if kp.ClusterScopedResourceInclusionPolicy != "kGranularSelection" {
		return fmt.Errorf("expected BRS PG %s clusterScopedResourceInclusionPolicy=\"kGranularSelection\", got %q (raw: %s)", advPGName, kp.ClusterScopedResourceInclusionPolicy, string(pgBody))
	}
	if len(kp.LabelIDs) != 1 || len(kp.LabelIDs[0]) != 1 || kp.LabelIDs[0][0] <= 0 {
		return fmt.Errorf("expected BRS PG %s kubernetesParams.labelIds to contain 1 single positive label ID, got %v (raw: %s)", advPGName, kp.LabelIDs, string(pgBody))
	}
	foundClusterRole := false
	for _, r := range kp.IncludeParams.SelectedResources {
		if r.APIGroup == "rbac.authorization.k8s.io" &&
			r.Version == "v1" &&
			r.Kind == "ClusterRole" &&
			r.Name == "clusterroles" &&
			r.IsClusterScoped {
			foundClusterRole = true
			break
		}
	}
	if !foundClusterRole {
		return fmt.Errorf("expected BRS PG %s includeParams.selectedResources to contain cluster-scoped rbac.authorization.k8s.io/v1 ClusterRole (clusterroles), got %+v (raw: %s)", advPGName, kp.IncludeParams.SelectedResources, string(pgBody))
	}
	if kp.ExcludeParams.LabelCombinationMethod != "AND" {
		return fmt.Errorf("expected BRS PG %s excludeParams.labelCombinationMethod=\"AND\", got %q (raw: %s)", advPGName, kp.ExcludeParams.LabelCombinationMethod, string(pgBody))
	}
	foundSkipLabel := false
	for _, lv := range kp.ExcludeParams.LabelVector {
		if lv.Key == "backup" && lv.Value == "skip" {
			foundSkipLabel = true
			break
		}
	}
	if !foundSkipLabel {
		return fmt.Errorf("expected BRS PG %s excludeParams.labelVector to contain backup=skip, got %+v (raw: %s)", advPGName, kp.ExcludeParams.LabelVector, string(pgBody))
	}
	return nil
}

// TestRunFullyConfigurableAdvancedPGFiltersAndTags exercises add_cluster_tags = true
// (verifying zero tag drift on idempotency check), cluster-scoped selected_resources,
// label include/exclude filters, advanced_configs (apply/idempotency-verified; BRS
// returns advancedConfigs: null on GET for kKubernetes PGs), and cancel_pg_runs.sh on destroy (COV-19).
func TestRunFullyConfigurableAdvancedPGFiltersAndTags(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-flt-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	t.Cleanup(func() { cleanupTerraform(t, existingTerraformOptions, prefix) })

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	clusterCRN := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_crn")
	clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)
	fltNS := fmt.Sprintf("%s-flt-ns", prefix)
	seedSimpleNamespace(t, kubeconfig, fltNS)

	options := newDASchematicOptions(t, "fc-flt", clusterRegion, false, true)
	advPGName := fmt.Sprintf("%s-adv-flt-pg", prefix)

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		switch v.Name {
		case "source_brs_connection_name":
			vars[i].Value = fmt.Sprintf("%s-flt-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{
			Name:     "protection_groups",
			DataType: "list(object)",
			Value: []map[string]interface{}{
				{
					"name":               advPGName,
					"policy_name":        fmt.Sprintf("%s-test-policy", prefix),
					"priority":           "kHigh",
					"abort_in_blackouts": true,
					"delete_snapshots":   true,
					"cluster_scoped_resource_inclusion_policy": "kGranularSelection",
					"include_params": map[string]interface{}{
						"label_combination_method": "OR",
						"selected_resources": []map[string]interface{}{
							{
								"api_group":         "rbac.authorization.k8s.io",
								"version":           "v1",
								"kind":              "ClusterRole",
								"name":              "clusterroles",
								"is_cluster_scoped": true,
							},
						},
					},
					"exclude_params": map[string]interface{}{
						"label_combination_method": "AND",
						"label_vector": []map[string]interface{}{
							{"key": "backup", "value": "skip"},
						},
					},
					"advanced_configs": []map[string]interface{}{
						{"key": "k8s_velero_timeout_mins", "value": "90"},
					},
					"objects": []map[string]interface{}{
						{"name": fltNS},
					},
				},
			},
		},
		testschematic.TestSchematicTerraformVar{
			Name:     "add_cluster_tags",
			DataType: "bool",
			Value:    "true",
		},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(opts *testschematic.TestSchematicOptions) error {
		brsGUID, brsRegion, brsTenant, err := extractBRSContextFromSchematic(opts)
		if err != nil {
			return err
		}
		pgMap := extractSchematicMapOutput(opts.LastTestTerraformOutputs, "protection_group_ids")
		pgID := numericBRSID(pgMap[advPGName])
		if pgID == "" {
			return fmt.Errorf("missing protection_group_ids[%q]: %v", advPGName, pgMap)
		}
		pgBody, err := brsAPIGet(brsGUID, brsRegion, brsTenant, fmt.Sprintf("/v2/data-protect/protection-groups/%s", pgID))
		if err != nil {
			return err
		}
		// BRS returns "advancedConfigs": null on GET for kKubernetes PGs (apply/idempotency
		// and unit tests cover advanced_configs); validate all persisted PG fields structurally.
		if err := validateAdvancedPGResponse(pgBody, advPGName); err != nil {
			return err
		}
		// Verify cluster_brs_tag tags were attached to the cluster CRN.
		regID := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "source_registration_id")
		sourceNumID := numericBRSID(regID)
		tagsOut, err := exec.Command("ibmcloud", "resource", "tags", "--resource-id", clusterCRN, "--output", "json").CombinedOutput() // #nosec G204
		if err != nil {
			return fmt.Errorf("failed reading tags for cluster %s: %w (%s)", clusterCRN, err, string(tagsOut))
		}
		tagsStr := string(tagsOut)
		for _, wantTag := range []string{
			fmt.Sprintf("brs-region:%s", brsRegion),
			fmt.Sprintf("brs-guid:%s", brsGUID),
			fmt.Sprintf("brs-source-id:%s", sourceNumID),
		} {
			if !strings.Contains(tagsStr, wantTag) {
				return fmt.Errorf("expected cluster tag %q on %s, got: %s", wantTag, clusterCRN, tagsStr)
			}
		}
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableCrossRegionAndToggles exercises cross-region BRS +
// multi-region source/target cluster wiring (source_cluster_region != BRS region
// != target_cluster_region), manage_vpc_block_csi_addon = false,
// create_source_cluster_brs_vpe_gateway = false, and
// create_target_cluster_brs_vpe_gateway = true (COV-20).
func TestRunFullyConfigurableCrossRegionAndToggles(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-xreg-%s", strings.ToLower(random.UniqueID()))
	srcPrefix := fmt.Sprintf("%s-src", prefix)
	tgtPrefix := fmt.Sprintf("%s-tgt", prefix)

	// Pick two distinct regions for source and target clusters (both distinct from
	// the au-syd BRS instance when possible).
	srcRegion := "us-south"
	tgtRegion := "eu-de"

	var srcOpts, tgtOpts *terraform.Options
	var srcErr, tgtErr error
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		srcOpts, srcErr = setupTerraformE(t, srcPrefix, "./resources", map[string]interface{}{
			"region": srcRegion,
		})
	}()
	go func() {
		defer wg.Done()
		tgtOpts, tgtErr = setupTerraformE(t, tgtPrefix, "./resources", map[string]interface{}{
			"region": tgtRegion,
		})
	}()
	wg.Wait()

	defer func() {
		var cleanWg sync.WaitGroup
		var srcCleanErr, tgtCleanErr error
		if srcOpts != nil {
			cleanWg.Add(1)
			go func() {
				defer cleanWg.Done()
				srcCleanErr = cleanupTerraformE(t, srcOpts, srcPrefix)
			}()
		}
		if tgtOpts != nil {
			cleanWg.Add(1)
			go func() {
				defer cleanWg.Done()
				tgtCleanErr = cleanupTerraformE(t, tgtOpts, tgtPrefix)
			}()
		}
		cleanWg.Wait()
		assert.NoError(t, srcCleanErr, "Source cluster cleanup failed")
		assert.NoError(t, tgtCleanErr, "Target cluster cleanup failed")
	}()

	require.NoError(t, srcErr, "Source cluster setup failed")
	require.NoError(t, tgtErr, "Target cluster setup failed")
	require.NotNil(t, srcOpts, "Source cluster setup did not return terraform options")
	require.NotNil(t, tgtOpts, "Target cluster setup did not return terraform options")

	srcKC := terraform.OutputContext(t, context.Background(), srcOpts, "kubeconfig_file_path")
	tgtKC := terraform.OutputContext(t, context.Background(), tgtOpts, "kubeconfig_file_path")
	options := newDASchematicOptions(t, "fc-xreg", srcRegion, true, true)

	vars := getSchematicTerraformVars(t, prefix, options, srcOpts)
	for i, v := range vars {
		if v.Name == "source_brs_connection_name" {
			vars[i].Value = fmt.Sprintf("%s-xreg-src-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{Name: "deployment_mode", Value: "connected_component", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "source_cluster_region", Value: srcRegion, DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_cluster_region", Value: tgtRegion, DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_cluster_id", Value: terraform.OutputContext(t, context.Background(), tgtOpts, "workload_cluster_id"), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_cluster_resource_group_id", Value: terraform.OutputContext(t, context.Background(), tgtOpts, "cluster_resource_group_id"), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_brs_connection_name", Value: fmt.Sprintf("%s-xreg-tgt-conn", prefix), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "manage_vpc_block_csi_addon", Value: "false", DataType: "bool"},
		testschematic.TestSchematicTerraformVar{Name: "create_source_cluster_brs_vpe_gateway", Value: "false", DataType: "bool"},
		testschematic.TestSchematicTerraformVar{Name: "create_target_cluster_brs_vpe_gateway", Value: "true", DataType: "bool"},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(opts *testschematic.TestSchematicOptions) error {
		srcRegID := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "source_registration_id")
		tgtRegID := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "target_cluster_registration_id")
		if srcRegID == "" || tgtRegID == "" {
			return fmt.Errorf("expected non-empty source/target registration IDs (src=%q, tgt=%q)", srcRegID, tgtRegID)
		}
		vpeMap := extractSchematicMapOutput(opts.LastTestTerraformOutputs, "brs_vpe_ips")
		if len(vpeMap) != 0 {
			return fmt.Errorf("expected empty brs_vpe_ips when create_source_cluster_brs_vpe_gateway=false, got %v", vpeMap)
		}
		for label, kc := range map[string]string{"source": srcKC, "target": tgtKC} {
			readyOut, err := kubectlCmd(kc, "-n", "ibm-brs-data-source-connector", "get", "pod", "dsc-0", "-o", `jsonpath={.status.conditions[?(@.type=="Ready")].status}`).CombinedOutput()
			if err != nil || strings.TrimSpace(string(readyOut)) != "True" {
				return fmt.Errorf("expected %s dsc-0 Ready=True, got %q (err=%v)", label, string(readyOut), err)
			}
		}
		brsGUID, brsRegion, _, err := extractBRSContextFromSchematic(opts)
		if err != nil {
			return err
		}
		// Target cluster has create_target_cluster_brs_vpe_gateway=true -> private DNS must resolve to target VPE.
		if err := verifyDSCPodResolvesBRSPrivateDNS(t, tgtKC, brsGUID, brsRegion); err != nil {
			return fmt.Errorf("target VPE DNS check failed: %w", err)
		}
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// fetchClusterKubeconfig downloads an admin kubeconfig for clusterID into a
// temporary directory and returns the path to the generated kubeconfig file.
func fetchClusterKubeconfig(t *testing.T, clusterID string) string {
	t.Helper()
	tmpDir := t.TempDir()
	outPath := filepath.Join(tmpDir, "kubeconfig.yml")
	cmd := exec.Command("ibmcloud", "ks", "cluster", "config", "--cluster", clusterID, "--admin", "--output", "yaml") // #nosec G204
	// Keep stderr out of the kubeconfig: CLI warnings would make the YAML invalid.
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err := cmd.Run()
	require.NoError(t, err, "Failed to fetch kubeconfig for cluster %s: %s%s", clusterID, stdout.String(), stderr.String())
	require.NoError(t, os.WriteFile(outPath, stdout.Bytes(), 0o600), "Failed to write kubeconfig")
	return outPath
}

// assertProtectableNamespace fails fast if a test tries to target an excluded
// system namespace (default, kube-*, openshift-*) or the DSC namespace.
func assertProtectableNamespace(t *testing.T, ns string, dscNamespaces ...string) {
	t.Helper()
	ns = strings.TrimSpace(ns)
	require.NotEmpty(t, ns, "namespace must not be empty")
	excluded := map[string]bool{
		"default":                       true,
		"kube-system":                   true,
		"kube-public":                   true,
		"kube-node-lease":               true,
		"openshift-storage":             true,
		"ibm-brs-data-source-connector": true,
	}
	for _, dscNS := range dscNamespaces {
		if trimmed := strings.TrimSpace(dscNS); trimmed != "" {
			excluded[trimmed] = true
		}
	}
	if excluded[ns] || strings.HasPrefix(ns, "kube-") || strings.HasPrefix(ns, "openshift-") {
		require.Failf(t, "Unprotectable namespace", "Namespace %q is excluded from BRS backup/recovery (system or DSC namespace)", ns)
	}
}

// extractSchematicStringOutput unwraps a string value from Schematics'
// LastTestTerraformOutputs, which stores raw {"value": ..., "type": ...}
// envelopes from GET /v1/workspaces/{id}/output_values (as well as plain
// strings in unit mocks).
func extractSchematicStringOutput(outputs map[string]interface{}, key string) string {
	raw, ok := outputs[key]
	if !ok || raw == nil {
		return ""
	}
	if s, ok := raw.(string); ok {
		return s
	}
	if m, ok := raw.(map[string]interface{}); ok {
		if s, ok := m["value"].(string); ok {
			return s
		}
	}
	return ""
}

// applyManifestWithRetry applies a YAML manifest via kubectl, retrying on
// admission-webhook warmup and transient API server errors (mirrors
// scripts/cluster-post-config/sc-encrypted-roks.sh in iks-roks-e2e).
func applyManifestWithRetry(t *testing.T, kubeconfig, manifest, desc string, maxAttempts int, delay time.Duration) {
	t.Helper()
	retryablePatterns := []string{
		"failed calling webhook",
		"no endpoints available",
		"connection refused",
		"i/o timeout",
		"TLS handshake timeout",
		"Internal error occurred",
		"ServiceUnavailable",
		"currently unable to handle",
		"EOF",
		"context deadline exceeded",
		"client.timeout",
		"request canceled",
		"unexpected error when reading response body",
	}
	var lastOut string
	var lastErr error
	for attempt := 1; attempt <= maxAttempts; attempt++ {
		// --validate=false --openapi-patch=false avoids client-side /openapi/v3 fetches that
		// repeatedly time out over WAN. Trade-off: server-side fieldValidation=Ignore drops
		// unknown/duplicate YAML fields silently, while type checks and admission webhooks still run.
		cmd := kubectlCmd(kubeconfig, "apply", "--validate=false", "--openapi-patch=false", "-f", "-")
		cmd.Stdin = strings.NewReader(manifest)
		out, err := cmd.CombinedOutput()
		lastOut = strings.TrimSpace(string(out))
		lastErr = err
		if err == nil {
			if attempt > 1 {
				t.Logf("%s succeeded on attempt %d/%d", desc, attempt, maxAttempts)
			}
			return
		}
		retryable := false
		lowerOut := strings.ToLower(lastOut)
		for _, p := range retryablePatterns {
			if strings.Contains(lowerOut, strings.ToLower(p)) {
				retryable = true
				break
			}
		}
		if !retryable || attempt == maxAttempts {
			break
		}
		t.Logf("Retrying %s (attempt %d/%d) after transient/webhook error: %s", desc, attempt, maxAttempts, lastOut)
		time.Sleep(delay)
	}
	require.NoError(t, lastErr, "Failed to %s: %s", desc, lastOut)
}

// seedSimpleNamespace creates a user namespace containing a tiny ConfigMap so
// BRS indexes it as a protectable source/label (ROKS's built-in "default"
// namespace is not reliably indexed by BRS), and registers cleanup.
func seedSimpleNamespace(t *testing.T, kubeconfig, ns string) {
	t.Helper()
	assertProtectableNamespace(t, ns)
	manifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: brs-seed
  namespace: %[1]s
data:
  purpose: e2e-test
`, ns)
	applyManifestWithRetry(t, kubeconfig, manifest, fmt.Sprintf("seed namespace %s", ns), 6, 10*time.Second)
	t.Cleanup(func() {
		_ = kubectlCmd(kubeconfig, "delete", "namespace", ns, "--ignore-not-found", "--wait=false").Run()
	})
}

// TestRunDoubleRegistrationGuardE2E pre-creates a conflicting
// brs-backup-agent-test namespace on the cluster and verifies that the DA
// fails fast during apply via check-existing-registration.sh (COV-21).
func TestRunDoubleRegistrationGuardE2E(t *testing.T) {
	t.Parallel()

	require.NotEmpty(t, os.Getenv("TF_VAR_ibmcloud_api_key"), "TF_VAR_ibmcloud_api_key must be set")

	prefix := fmt.Sprintf("ocp-grd-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	rgID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "cluster_resource_group_id")
	region := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)

	const conflictNS = "brs-backup-agent-test"
	createCmd := kubectlCmd(kubeconfig, "create", "namespace", conflictNS)
	out, err := createCmd.CombinedOutput()
	require.NoError(t, err, "Failed to create conflict namespace %s: %s", conflictNS, string(out))
	defer func() {
		_ = kubectlCmd(kubeconfig, "delete", "namespace", conflictNS, "--ignore-not-found", "--wait=false").Run()
	}()

	tempRepoDir, err := files.CopyTerraformFolderToTemp("..", prefix)
	require.NoError(t, err, "Failed to copy repository to temp folder")
	defer cleanupTempDirUnlessKeepOnFail(t, tempRepoDir)
	daDir := filepath.Join(tempRepoDir, fullyConfigurableTerraformDir)

	tfOpts := addTransientNetworkRetries(terraform.WithDefaultRetryableErrors(t, &terraform.Options{
		TerraformDir: daDir,
		Vars: map[string]interface{}{
			// ibmcloud_api_key is picked up automatically from TF_VAR_ibmcloud_api_key
			// so Terratest does not print the raw key in -var CLI logs.
			"provider_visibility":                 "public",
			"source_cluster_id":                   clusterID,
			"source_cluster_resource_group_id":    rgID,
			"region":                              region,
			"existing_brs_instance_crn":           existing_brs_instance_crn,
			"source_brs_connection_name":          fmt.Sprintf("%s-grd-conn", prefix),
			"source_brs_create_new_connection":    true,
			"source_kube_type":                    "openshift",
			"source_connection_env_type":          "kRoksVpc",
			"brs_endpoint_type":                   "public",
			"source_cluster_config_endpoint_type": "default",
			"dsc_replicas":                        1,
			"enable_auto_protect":                 false,
			"deployment_mode":                     "backup_only",
		},
	}))
	defer destroyTerraformUnlessKeepOnFail(t, tfOpts)

	applyOut, applyErr := terraform.InitAndApplyContextE(t, context.Background(), tfOpts)
	require.Error(t, applyErr, "Expected apply to fail fast when a conflicting brs-backup-agent-* namespace exists")
	combined := applyOut + "\n" + applyErr.Error()
	assert.Contains(t, combined, "Cluster is already registered to a BRS instance",
		"Expected check-existing-registration.sh guard message in apply output, got: %s", combined)
	assert.Contains(t, combined, conflictNS,
		"Expected guard error to identify conflicting namespace %s, got: %s", conflictNS, combined)
}

// TestRunStaleDSCPVCRecoveryE2E installs the DSC, uninstalls the Helm release
// leaving primary-vol-dsc-0 orphaned inside the Terraform-managed namespace,
// and re-applies to verify purge-stale-dsc-pvc.sh purges the stale PVC so DSC
// reinstalls cleanly with a new PVC UID (COV-21).
func TestRunStaleDSCPVCRecoveryE2E(t *testing.T) {
	t.Parallel()

	require.NotEmpty(t, os.Getenv("TF_VAR_ibmcloud_api_key"), "TF_VAR_ibmcloud_api_key must be set")

	prefix := fmt.Sprintf("ocp-pvc-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	rgID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "cluster_resource_group_id")
	region := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)

	tempRepoDir, err := files.CopyTerraformFolderToTemp("..", prefix)
	require.NoError(t, err, "Failed to copy repository to temp folder")
	defer cleanupTempDirUnlessKeepOnFail(t, tempRepoDir)
	daDir := filepath.Join(tempRepoDir, fullyConfigurableTerraformDir)

	const dscNS = "ibm-brs-data-source-connector"
	const dscName = "dsc"
	dscPodName := fmt.Sprintf("%s-0", dscName)
	dscPVCName := fmt.Sprintf("primary-vol-%s", dscPodName)
	policyName := fmt.Sprintf("%s-pvc-policy", prefix)
	tfOpts := addTransientNetworkRetries(terraform.WithDefaultRetryableErrors(t, &terraform.Options{
		TerraformDir: daDir,
		Vars: map[string]interface{}{
			// ibmcloud_api_key is picked up automatically from TF_VAR_ibmcloud_api_key
			// so Terratest does not print the raw key in -var CLI logs.
			"provider_visibility":                 "public",
			"source_cluster_id":                   clusterID,
			"source_cluster_resource_group_id":    rgID,
			"region":                              region,
			"existing_brs_instance_crn":           existing_brs_instance_crn,
			"source_brs_connection_name":          fmt.Sprintf("%s-pvc-conn", prefix),
			"source_brs_create_new_connection":    true,
			"source_kube_type":                    "openshift",
			"source_connection_env_type":          "kRoksVpc",
			"brs_endpoint_type":                   "public",
			"source_cluster_config_endpoint_type": "default",
			"dsc_name":                            dscName,
			"enable_auto_protect":                 false,
			"policies": []map[string]interface{}{
				{
					"name":              policyName,
					"create_new_policy": true,
					"schedule": map[string]interface{}{
						"unit":         "Days",
						"day_schedule": map[string]interface{}{"frequency": 1},
					},
					"retention": map[string]interface{}{
						"duration": 2,
						"unit":     "Days",
					},
				},
			},
		},
	}))
	defer destroyTerraformUnlessKeepOnFail(t, tfOpts)

	// Step 1: Initial apply installs DSC cleanly and creates primary-vol-<dscName>-0.
	terraform.InitAndApplyContext(t, context.Background(), tfOpts)

	pvcUIDOut1, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pvc", dscPVCName, "-o", "jsonpath={.metadata.uid}").CombinedOutput()
	require.NoError(t, err, "Failed to read initial DSC PVC UID in %s: %s", dscNS, string(pvcUIDOut1))
	pvcUID1 := strings.TrimSpace(string(pvcUIDOut1))
	require.NotEmpty(t, pvcUID1, "Expected non-empty initial DSC PVC UID")

	// Step 2: Uninstall Helm release so primary-vol-<dscName>-0 is orphaned with no live pod.
	uninstallOut, err := exec.Command("helm", "uninstall", dscName, "-n", dscNS, "--kubeconfig", kubeconfig).CombinedOutput() // #nosec G204
	require.NoError(t, err, "Failed to uninstall DSC Helm release in %s: %s", dscNS, string(uninstallOut))

	waitDelOut, err := kubectlRunWithTimeout(4*time.Minute, kubeconfig, "-n", dscNS, "wait", "--for=delete", "pod/"+dscPodName, "--timeout=180s")
	require.NoError(t, err, "Timed out waiting for pod/%s deletion in %s: %s", dscPodName, dscNS, string(waitDelOut))

	pvcUIDCheck, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pvc", dscPVCName, "-o", "jsonpath={.metadata.uid}").CombinedOutput()
	require.NoError(t, err, "Expected orphaned %s to remain after helm uninstall: %s", dscPVCName, string(pvcUIDCheck))
	require.Equal(t, pvcUID1, strings.TrimSpace(string(pvcUIDCheck)), "Expected orphaned PVC UID to match initial PVC UID")

	// Step 3: Force purge_stale_dsc_pvc[0] to run on re-apply before recreating the Helm release.
	// -replace is required because the out-of-band `helm uninstall` above does not change
	// terraform_data's inputs/triggers; purge-stale-dsc-pvc.sh only deletes the PVC when no
	// live DSC pod exists, which matches the real recovery scenario (re-apply after a failed install).
	tfOpts.ExtraArgs.Apply = []string{"-replace=module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]"}
	terraform.ApplyContext(t, context.Background(), tfOpts)
	tfOpts.ExtraArgs.Apply = nil

	pvcPhaseOut, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pvc", dscPVCName, "-o", "jsonpath={.status.phase}").CombinedOutput()
	require.NoError(t, err, "Failed to read recreated DSC PVC phase in %s: %s", dscNS, string(pvcPhaseOut))
	assert.Equal(t, "Bound", strings.TrimSpace(string(pvcPhaseOut)), "Expected recreated %s to be Bound", dscPVCName)

	pvcUIDOut2, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pvc", dscPVCName, "-o", "jsonpath={.metadata.uid}").CombinedOutput()
	require.NoError(t, err, "Failed to read recreated DSC PVC UID in %s: %s", dscNS, string(pvcUIDOut2))
	pvcUID2 := strings.TrimSpace(string(pvcUIDOut2))
	require.NotEmpty(t, pvcUID2, "Expected non-empty recreated DSC PVC UID")
	assert.NotEqual(t, pvcUID1, pvcUID2, "Expected purge-stale-dsc-pvc.sh to delete the stale PVC so a new PVC is provisioned")

	readyOut, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pod", dscPodName, "-o", `jsonpath={.status.conditions[?(@.type=="Ready")].status}`).CombinedOutput()
	require.NoError(t, err, "Failed to read DSC pod Ready condition in %s: %s", dscNS, string(readyOut))
	assert.Equal(t, "True", strings.TrimSpace(string(readyOut)), "Expected recreated DSC pod %s to be Ready=True", dscPodName)
}

// TestRunFullyConfigurableClassicToVPCStorageClassMapping exercises Classic-to-VPC
// cross-cluster migration with recovery_storage_class_mapping (ibmc-block-* ->
// ibmc-vpc-block-metro-*) via the DA (COV-07).
//
// Requires TF_VAR_classic_source_cluster_id, TF_VAR_iaas_classic_username, and
// TF_VAR_iaas_classic_api_key; skips cleanly when Classic credentials/cluster
// are not configured in the environment.
func TestRunFullyConfigurableClassicToVPCStorageClassMapping(t *testing.T) {
	t.Parallel()

	classicClusterID := os.Getenv("TF_VAR_classic_source_cluster_id")
	classicUser := os.Getenv("TF_VAR_iaas_classic_username")
	classicKey := os.Getenv("TF_VAR_iaas_classic_api_key")
	if classicClusterID == "" || classicUser == "" || classicKey == "" {
		t.Skip("Skipping Classic->VPC migration test: TF_VAR_classic_source_cluster_id, TF_VAR_iaas_classic_username, and TF_VAR_iaas_classic_api_key must be set")
	}

	prefix := fmt.Sprintf("cls-vpc-%s", strings.ToLower(random.UniqueID()))
	tgtPrefix := fmt.Sprintf("%s-tgt", prefix)

	// Provision a VPC IKS target cluster to receive the migrated workloads.
	tgtOpts := setupTerraform(t, tgtPrefix, "./resources", map[string]interface{}{
		"use_iks": true,
	})
	defer cleanupTerraform(t, tgtOpts, tgtPrefix)

	tgtRegion := terraform.OutputContext(t, context.Background(), tgtOpts, "region")
	tgtClusterID := terraform.OutputContext(t, context.Background(), tgtOpts, "workload_cluster_id")
	tgtRGID := terraform.OutputContext(t, context.Background(), tgtOpts, "cluster_resource_group_id")
	tgtKC := terraform.OutputContext(t, context.Background(), tgtOpts, "kubeconfig_file_path")

	options := newDASchematicOptions(t, "fc-clsvpc", tgtRegion, true, true)

	options.TerraformVars = []testschematic.TestSchematicTerraformVar{
		{Name: "ibmcloud_api_key", Value: options.RequiredEnvironmentVars["TF_VAR_ibmcloud_api_key"], DataType: "string", Secure: true},
		{Name: "iaas_classic_username", Value: classicUser, DataType: "string", Secure: true},
		{Name: "iaas_classic_api_key", Value: classicKey, DataType: "string", Secure: true},
		{Name: "source_cluster_id", Value: classicClusterID, DataType: "string"},
		{Name: "source_cluster_resource_group_id", Value: tgtRGID, DataType: "string"},
		{Name: "source_kube_type", Value: "kubernetes", DataType: "string"},
		{Name: "source_connection_env_type", Value: "kIksClassic", DataType: "string"},
		{Name: "source_brs_connection_name", Value: fmt.Sprintf("%s-cls-src-conn", prefix), DataType: "string"},
		{Name: "source_brs_create_new_connection", Value: "true", DataType: "bool"},
		{Name: "target_cluster_id", Value: tgtClusterID, DataType: "string"},
		{Name: "target_cluster_resource_group_id", Value: tgtRGID, DataType: "string"},
		{Name: "target_cluster_region", Value: tgtRegion, DataType: "string"},
		{Name: "target_kube_type", Value: "kubernetes", DataType: "string"},
		{Name: "target_connection_env_type", Value: "kIksVpc", DataType: "string"},
		{Name: "target_brs_connection_name", Value: fmt.Sprintf("%s-vpc-tgt-conn", prefix), DataType: "string"},
		{Name: "existing_brs_instance_crn", Value: existing_brs_instance_crn, DataType: "string"},
		{Name: "region", Value: tgtRegion, DataType: "string"},
		{Name: "brs_endpoint_type", Value: "public", DataType: "string"},
		{Name: "source_cluster_config_endpoint_type", Value: "private", DataType: "string"},
		{Name: "dsc_replicas", Value: "1", DataType: "number"},
		{Name: "deployment_mode", Value: "full_backup_recovery", DataType: "string"},
		{Name: "recovery_type", Value: "cross-cluster", DataType: "string"},
		{Name: "recovery_namespace_prefix", Value: "migrated-", DataType: "string"},
		{Name: "enable_auto_protect", Value: "true", DataType: "bool"},
		{Name: "auto_protect_policy_name", Value: "Basic", DataType: "string"},
		{Name: "create_source_cluster_brs_vpe_gateway", Value: "false", DataType: "bool"},
		{Name: "create_target_cluster_brs_vpe_gateway", Value: "true", DataType: "bool"},
		{
			Name:     "recovery_storage_class_mapping",
			DataType: "map(string)",
			Value: map[string]string{
				"ibmc-block-silver": "ibmc-vpc-block-metro-5iops-tier",
				"ibmc-block-gold":   "ibmc-vpc-block-metro-10iops-tier",
			},
		},
	}

	options.PostApplyHook = failOnHookErr(t, func(opts *testschematic.TestSchematicOptions) error {
		srcReg := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "source_registration_id")
		tgtReg := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "target_cluster_registration_id")
		snapID := extractSchematicStringOutput(opts.LastTestTerraformOutputs, "recovery_snapshot_id")
		if srcReg == "" || tgtReg == "" || snapID == "" {
			return fmt.Errorf("expected non-empty source/target registration and snapshot outputs (src=%q, tgt=%q, snap=%q)", srcReg, tgtReg, snapID)
		}
		nsOut, err := kubectlCmd(tgtKC, "get", "namespaces", "-o", "jsonpath={.items[*].metadata.name}").CombinedOutput()
		if err != nil {
			return fmt.Errorf("failed listing target namespaces: %w (%s)", err, string(nsOut))
		}
		var migratedNS []string
		for _, ns := range strings.Fields(string(nsOut)) {
			if strings.HasPrefix(ns, "migrated-") {
				migratedNS = append(migratedNS, ns)
			}
		}
		if len(migratedNS) == 0 {
			return fmt.Errorf("expected at least one migrated-* namespace on target VPC cluster, got: %s", string(nsOut))
		}
		for _, ns := range migratedNS {
			pvcOut, err := kubectlCmd(tgtKC, "-n", ns, "get", "pvc", "-o", "jsonpath={range .items[*]}{.metadata.name}={.status.phase}:{.spec.storageClassName} {end}").CombinedOutput()
			if err != nil {
				return fmt.Errorf("failed listing PVCs in %s: %w (%s)", ns, err, string(pvcOut))
			}
			for _, entry := range strings.Fields(string(pvcOut)) {
				if strings.Contains(entry, "ibmc-block-") {
					return fmt.Errorf("PVC in %s was NOT remapped off Classic StorageClass: %s", ns, entry)
				}
				if !strings.Contains(entry, "=Bound:") {
					return fmt.Errorf("expected migrated PVC in %s to be Bound, got: %s", ns, entry)
				}
			}
		}
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableOCPNativeWorkloads deploys OpenShift-native resources
// (Route, ImageStream, custom SecurityContextConstraints + RoleBinding, and a
// custom CRD + Widget CR) onto a ROKS cluster, runs full backup and same-cluster
// recovery via the DA, and verifies all restored resources and Pod readiness
// inside the restored namespace via kubectl (COV-23).
func TestRunFullyConfigurableOCPNativeWorkloads(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-nat-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)

	sourceNS := fmt.Sprintf("%s-ocp-native", prefix)
	restoredNS := fmt.Sprintf("restored-%s", sourceNS)
	sccName := fmt.Sprintf("%s-restricted-scc", prefix)
	const crdName = "widgets.test.brs.ibm.com"

	// 1. Seed cluster-scoped CRD + custom SCC first so the namespaced Widget CR
	//    and RoleBinding can reference them immediately.
	clusterScopedManifest := fmt.Sprintf(`apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: %s
spec:
  group: test.brs.ibm.com
  names:
    kind: Widget
    listKind: WidgetList
    plural: widgets
    singular: widget
  scope: Namespaced
  versions:
    - name: v1alpha1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                payload:
                  type: string
---
apiVersion: security.openshift.io/v1
kind: SecurityContextConstraints
metadata:
  name: %s
allowHostDirVolumePlugin: false
allowHostIPC: false
allowHostNetwork: false
allowHostPID: false
allowHostPorts: false
allowPrivilegeEscalation: false
allowPrivilegedContainer: false
fsGroup:
  type: MustRunAs
readOnlyRootFilesystem: true
requiredDropCapabilities:
  - ALL
runAsUser:
  type: MustRunAsRange
seLinuxContext:
  type: MustRunAs
seccompProfiles:
  - runtime/default
supplementalGroups:
  type: RunAsAny
volumes:
  - configMap
  - emptyDir
  - projected
  - secret
`, crdName, sccName)

	assertProtectableNamespace(t, sourceNS)
	applyManifestWithRetry(t, kubeconfig, clusterScopedManifest, "apply cluster-scoped CRD/SCC", 15, 10*time.Second)
	defer func() {
		_ = kubectlCmd(kubeconfig, "delete", "scc", sccName, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "crd", crdName, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", restoredNS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", sourceNS, "--ignore-not-found", "--wait=false").Run()
	}()

	// Wait for the CRD to be established before creating the Widget CR.
	out, err := kubectlRunWithTimeout(2*time.Minute, kubeconfig, "wait", "--for=condition=Established", fmt.Sprintf("crd/%s", crdName), "--timeout=60s")
	require.NoError(t, err, "CRD %s did not become Established: %s", crdName, string(out))

	// 2. Seed namespaced OpenShift-native workload (ServiceAccount + SCC Role/RoleBinding,
	//    Deployment, Service, auto-host edge TLS Route, ImageStream, and Widget CR).
	namespacedManifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ocp-web-sa
  namespace: %[1]s
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: use-custom-scc
  namespace: %[1]s
rules:
  - apiGroups: ["security.openshift.io"]
    resources: ["securitycontextconstraints"]
    resourceNames: ["%[2]s"]
    verbs: ["use"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: use-custom-scc
  namespace: %[1]s
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: use-custom-scc
subjects:
  - kind: ServiceAccount
    name: ocp-web-sa
    namespace: %[1]s
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ocp-web
  namespace: %[1]s
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ocp-web
  template:
    metadata:
      labels:
        app: ocp-web
    spec:
      serviceAccountName: ocp-web-sa
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: web
          image: `+busyboxTestImage+`
          command: ["/bin/sh", "-c", "sleep infinity"]
          ports:
            - containerPort: 8080
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
---
apiVersion: v1
kind: Service
metadata:
  name: ocp-web
  namespace: %[1]s
spec:
  selector:
    app: ocp-web
  ports:
    - port: 8080
      targetPort: 8080
---
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: ocp-web
  namespace: %[1]s
spec:
  to:
    kind: Service
    name: ocp-web
  port:
    targetPort: 8080
  tls:
    termination: edge
---
apiVersion: image.openshift.io/v1
kind: ImageStream
metadata:
  name: ocp-web-is
  namespace: %[1]s
spec:
  tags:
    - name: latest
      from:
        kind: DockerImage
        name: `+busyboxTestImage+`
---
apiVersion: test.brs.ibm.com/v1alpha1
kind: Widget
metadata:
  name: sample-widget
  namespace: %[1]s
spec:
  payload: cov-23-preserved
`, sourceNS, sccName)

	assertProtectableNamespace(t, sourceNS)
	applyManifestWithRetry(t, kubeconfig, namespacedManifest, fmt.Sprintf("seed OpenShift-native workload in %s", sourceNS), 15, 10*time.Second)

	out, err = kubectlRunWithTimeout(6*time.Minute, kubeconfig, "-n", sourceNS, "rollout", "status", "deployment/ocp-web", "--timeout=300s")
	require.NoError(t, err, "Source ocp-web deployment did not become ready: %s", string(out))

	srcHostBytes, err := kubectlCmd(kubeconfig, "-n", sourceNS, "get", "route", "ocp-web", "-o", "jsonpath={.status.ingress[0].host}").CombinedOutput()
	require.NoError(t, err, "Failed to read source Route host: %s", string(srcHostBytes))
	sourceRouteHost := strings.TrimSpace(string(srcHostBytes))
	require.NotEmpty(t, sourceRouteHost, "Expected source OpenShift Route to have an admitted ingress host")

	options := newDASchematicOptions(t, "fc-ocpnat", clusterRegion, false, true)

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		switch v.Name {
		case "source_brs_connection_name":
			vars[i].Value = fmt.Sprintf("%s-ocpnat-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{
			Name:     "protection_groups",
			DataType: "list(object)",
			Value: []map[string]interface{}{
				{
					"name":             fmt.Sprintf("%s-ocpnat-pg", prefix),
					"policy_name":      fmt.Sprintf("%s-test-policy", prefix),
					"delete_snapshots": true,
					"objects": []map[string]interface{}{
						{"name": sourceNS},
					},
				},
			},
		},
		testschematic.TestSchematicTerraformVar{Name: "deployment_mode", Value: "full_backup_recovery", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_type", Value: "same-cluster", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_namespace_prefix", Value: "restored-", DataType: "string"},
	)
	options.TerraformVars = vars

	// Verify restored OpenShift-native resources before Schematics destroys the stack.
	options.PostApplyHook = failOnHookErr(t, func(_ *testschematic.TestSchematicOptions) error {
		// 1. Restored Pod reaches Ready (proves velero-plugin-for-openshift remapped SCC UID ranges).
		if out, err := kubectlRunWithTimeout(6*time.Minute, kubeconfig, "-n", restoredNS, "wait", "--for=condition=Ready", "pod", "-l", "app=ocp-web", "--timeout=300s"); err != nil { // #nosec G204
			return fmt.Errorf("restored ocp-web pod did not become Ready in %s: %w (%s)", restoredNS, err, string(out))
		}
		if sccAnn, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "pod", "-l", "app=ocp-web", "-o", `jsonpath={.items[0].metadata.annotations.openshift\.io/scc}`).CombinedOutput(); err != nil || strings.TrimSpace(string(sccAnn)) == "" {
			return fmt.Errorf("expected openshift.io/scc annotation on restored pod in %s, got %q (err=%v)", restoredNS, string(sccAnn), err)
		}
		// 2. Restored Route is admitted with TLS edge termination and a distinct host (no HostAlreadyClaimed collision).
		hostOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "route", "ocp-web", "-o", "jsonpath={.status.ingress[0].host}").CombinedOutput()
		if err != nil {
			return fmt.Errorf("failed to get restored Route in %s: %w (%s)", restoredNS, err, string(hostOut))
		}
		restoredHost := strings.TrimSpace(string(hostOut))
		if restoredHost == "" || restoredHost == sourceRouteHost {
			return fmt.Errorf("expected restored Route host in %s to be non-empty and distinct from %q, got %q", restoredNS, sourceRouteHost, restoredHost)
		}
		tlsOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "route", "ocp-web", "-o", "jsonpath={.spec.tls.termination}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(tlsOut)) != "edge" {
			return fmt.Errorf("expected restored Route TLS termination 'edge' in %s, got %q (err=%v)", restoredNS, string(tlsOut), err)
		}
		// 3. Restored ServiceAccount and Service exist.
		if saOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "sa", "ocp-web-sa").CombinedOutput(); err != nil {
			return fmt.Errorf("expected restored ServiceAccount ocp-web-sa in %s: %w (%s)", restoredNS, err, string(saOut))
		}
		if svcOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "svc", "ocp-web").CombinedOutput(); err != nil {
			return fmt.Errorf("expected restored Service ocp-web in %s: %w (%s)", restoredNS, err, string(svcOut))
		}
		// 4. Restored ImageStream preserves tag name and source image reference.
		isOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "imagestream", "ocp-web-is", "-o", "jsonpath={.spec.tags[0].name} {.spec.tags[0].from.name}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(isOut)) != "latest "+busyboxTestImage {
			return fmt.Errorf("expected restored ImageStream tag 'latest %s' in %s, got %q (err=%v)", busyboxTestImage, restoredNS, string(isOut), err)
		}
		// 5. Restored Role references custom SCC and RoleBinding binds to restoredNS ServiceAccount.
		roleResOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "role", "use-custom-scc", "-o", "jsonpath={.rules[0].resourceNames[0]}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(roleResOut)) != sccName {
			return fmt.Errorf("expected restored Role use-custom-scc resourceNames[0]=%q in %s, got %q (err=%v)", sccName, restoredNS, string(roleResOut), err)
		}
		rbSubjOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "rolebinding", "use-custom-scc", "-o", "jsonpath={.roleRef.name} {.subjects[0].namespace}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(rbSubjOut)) != "use-custom-scc "+restoredNS {
			return fmt.Errorf("expected restored RoleBinding use-custom-scc subject namespace %q, got %q (err=%v)", restoredNS, string(rbSubjOut), err)
		}
		// 6. Restored custom Widget CR preserves its spec.payload.
		crOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "widget", "sample-widget", "-o", "jsonpath={.spec.payload}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(crOut)) != "cov-23-preserved" {
			return fmt.Errorf("expected restored Widget CR payload 'cov-23-preserved' in %s, got %q (err=%v)", restoredNS, string(crOut), err)
		}
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableRWXFileStorage deploys a 2-replica workload sharing a
// ReadWriteMany (RWX) PVC backed by VPC File CSI (ibmc-vpc-file-*) or ODF/CephFS
// (ocs-storagecluster-cephfs), runs full backup and same-cluster recovery via
// the DA, and verifies the restored PVC binds as ReadWriteMany and preserves
// the shared marker file across replicas (COV-25).
func TestRunFullyConfigurableRWXFileStorage(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-rwx-%s", strings.ToLower(random.UniqueID()))
	rwxRegion := rfsValidRegions[common.CryptoIntn(len(rfsValidRegions))]
	existingTerraformOptions := setupTerraform(t, prefix, "./resources", map[string]interface{}{
		"region":              rwxRegion,
		"enable_vpc_file_csi": true,
	})
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)

	// Detect an available RWX storage class (VPC File CSI or ODF/CephFS).
	scOut, err := kubectlCmd(kubeconfig, "get", "storageclass", "-o", "jsonpath={.items[*].metadata.name}").CombinedOutput()
	require.NoError(t, err, "Failed to list storage classes: %s", string(scOut))
	installedSCs := map[string]bool{}
	for _, sc := range strings.Fields(string(scOut)) {
		installedSCs[sc] = true
	}
	var rwxStorageClass string
	for _, candidate := range []string{
		"ibmc-vpc-file-regional-max-bandwidth-sds",
		"ibmc-vpc-file-metro-500-iops",
		"ibmc-vpc-file-dp2",
		"ibmc-vpc-file-500-iops",
		"ibmc-vpc-file-1000-iops",
		"ibmc-vpc-file-min-iops",
		"ocs-storagecluster-cephfs",
	} {
		if installedSCs[candidate] {
			rwxStorageClass = candidate
			break
		}
	}
	require.NotEmpty(t, rwxStorageClass, "Expected a VPC File CSI or CephFS RWX storage class when enable_vpc_file_csi = true (installed: %s)", string(scOut))
	t.Logf("Using RWX storage class: %s", rwxStorageClass)

	sourceNS := fmt.Sprintf("%s-rwx-ns", prefix)
	restoredNS := fmt.Sprintf("restored-%s", sourceNS)
	const markerValue = "cov-25-rwx-data-intact"

	rwxManifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: anyuid-scc-binding
  namespace: %[1]s
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: system:openshift:scc:anyuid
subjects:
  - kind: ServiceAccount
    name: default
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: rwx-shared-data
  namespace: %[1]s
spec:
  accessModes:
    - ReadWriteMany
  storageClassName: %[2]s
  resources:
    requests:
      storage: 20Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: rwx-writer
  namespace: %[1]s
spec:
  replicas: 2
  selector:
    matchLabels:
      app: rwx-writer
  template:
    metadata:
      labels:
        app: rwx-writer
    spec:
      securityContext:
        runAsUser: 0
      containers:
        - name: writer
          image: `+busyboxTestImage+`
          command:
            - /bin/sh
            - -c
            - "sleep infinity"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: shared-vol
              mountPath: /shared
      volumes:
        - name: shared-vol
          persistentVolumeClaim:
            claimName: rwx-shared-data
`, sourceNS, rwxStorageClass)

	assertProtectableNamespace(t, sourceNS)
	applyManifestWithRetry(t, kubeconfig, rwxManifest, fmt.Sprintf("seed RWX File Storage workload in %s", sourceNS), 15, 10*time.Second)
	defer func() {
		_ = kubectlCmd(kubeconfig, "delete", "namespace", restoredNS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", sourceNS, "--ignore-not-found", "--wait=false").Run()
	}()

	out, err := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", sourceNS, "rollout", "status", "deployment/rwx-writer", "--timeout=360s")
	if err != nil {
		dumpNamespaceDiagnostics(t, kubeconfig, sourceNS)
	}
	require.NoError(t, err, "Source 2-replica rwx-writer deployment did not become ready: %s", string(out))
	seedPodFile(t, kubeconfig, sourceNS, "rwx-writer", "writer", "/shared/cov-25-rwx.txt", markerValue)

	options := newDASchematicOptions(t, "fc-rwx", rwxRegion, false, true)

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		switch v.Name {
		case "source_brs_connection_name":
			vars[i].Value = fmt.Sprintf("%s-rwx-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{
			Name:     "protection_groups",
			DataType: "list(object)",
			Value: []map[string]interface{}{
				{
					"name":                  fmt.Sprintf("%s-rwx-pg", prefix),
					"policy_name":           fmt.Sprintf("%s-test-policy", prefix),
					"leverage_csi_snapshot": true,
					"delete_snapshots":      true,
					"objects": []map[string]interface{}{
						{"name": sourceNS},
					},
				},
			},
		},
		testschematic.TestSchematicTerraformVar{Name: "deployment_mode", Value: "full_backup_recovery", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_type", Value: "same-cluster", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_namespace_prefix", Value: "restored-", DataType: "string"},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(_ *testschematic.TestSchematicOptions) error {
		// 1. Verify restored PVC is Bound with ReadWriteMany access mode.
		pvcPhase, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "pvc", "rwx-shared-data", "-o", "jsonpath={.status.phase}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(pvcPhase)) != "Bound" {
			return fmt.Errorf("expected restored RWX PVC rwx-shared-data in %s to be Bound, got %q (err=%v)", restoredNS, string(pvcPhase), err)
		}
		accessMode, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "pvc", "rwx-shared-data", "-o", "jsonpath={.spec.accessModes[0]}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(accessMode)) != "ReadWriteMany" {
			return fmt.Errorf("expected restored PVC accessMode ReadWriteMany in %s, got %q (err=%v)", restoredNS, string(accessMode), err)
		}
		// 2. Wait for restored 2-replica Deployment to become Ready.
		if rolloutOut, err := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", restoredNS, "rollout", "status", "deployment/rwx-writer", "--timeout=360s"); err != nil { // #nosec G204
			return fmt.Errorf("restored rwx-writer deployment did not become ready in %s: %w (%s)", restoredNS, err, string(rolloutOut))
		}
		// 3. Verify both restored pods read the shared RWX marker file intact.
		podNamesOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "pods", "-l", "app=rwx-writer", "-o", "jsonpath={.items[*].metadata.name}").CombinedOutput()
		podNames := strings.Fields(string(podNamesOut))
		if err != nil || len(podNames) < 2 {
			return fmt.Errorf("expected 2 restored rwx-writer pods in %s, got %v (err=%v)", restoredNS, podNames, err)
		}
		for _, podName := range podNames {
			got, readErr := kubectlExecReadRetry(t, kubeconfig, restoredNS, "pod/"+podName, "writer", "/shared/cov-25-rwx.txt", 3, 5*time.Second)
			if readErr != nil || !strings.Contains(got, markerValue) {
				return fmt.Errorf("expected restored RWX marker %q in %s/%s, got %q (err=%v)", markerValue, restoredNS, podName, got, readErr)
			}
		}
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunDay2LifecycleAndScaleOperations runs a 3-step sequential Terratest
// against the same DA Terraform state to verify Day-2 operations without
// destructive replacements (COV-27):
//
//  1. Baseline: dsc_replicas=1, pinned older chart URI, PG with [day2-a], is_paused=false.
//  2. Day-2 mutate: in-place DSC chart upgrade (assert DSC PVC UID preserved),
//     scale dsc_replicas 1->3, pause PG (is_paused=true), add namespace [day2-b]
//     (assert PG ID unchanged — no force-replacement).
//  3. Day-2 unpause & shrink: is_paused=false, remove [day2-b] back to [day2-a]
//     (assert PG ID still unchanged).
func TestRunDay2LifecycleAndScaleOperations(t *testing.T) {
	t.Parallel()

	require.NotEmpty(t, os.Getenv("TF_VAR_ibmcloud_api_key"), "TF_VAR_ibmcloud_api_key must be set")

	prefix := fmt.Sprintf("ocp-d2-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources", map[string]interface{}{
		"multi_zone": true,
	})
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	rgID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "cluster_resource_group_id")
	region := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)

	nsA := fmt.Sprintf("%s-day2-a", prefix)
	nsB := fmt.Sprintf("%s-day2-b", prefix)
	for _, ns := range []string{nsA, nsB} {
		out, err := kubectlCmd(kubeconfig, "create", "namespace", ns).CombinedOutput()
		require.NoError(t, err, "Failed to create namespace %s: %s", ns, string(out))
		nsCopy := ns
		defer func() {
			_ = kubectlCmd(kubeconfig, "delete", "namespace", nsCopy, "--ignore-not-found", "--wait=false").Run()
		}()
	}

	tempRepoDir, err := files.CopyTerraformFolderToTemp("..", prefix)
	require.NoError(t, err, "Failed to copy repository to temp folder")
	defer cleanupTempDirUnlessKeepOnFail(t, tempRepoDir)
	daDir := filepath.Join(tempRepoDir, fullyConfigurableTerraformDir)

	policyName := fmt.Sprintf("%s-day2-policy", prefix)
	pgName := fmt.Sprintf("%s-day2-pg", prefix)
	const (
		chartOld = "oci://icr.io/brs-charts/brs-ds-connector-chart:7.3.13-release-20260917-27d89876@sha256:f1258dbbd953b7bc4a434aab7406e5d6430e66dea23c2f5356de537b5dd5f56e1" // pragma: allowlist secret
		chartNew = "oci://icr.io/brs-charts/brs-ds-connector-chart:7.3.13-release-20261002-46146703@sha256:7add3258775c29182333794222ffac4b0d77f6bd176c3e4c042f53f6332cfae1"  // pragma: allowlist secret
	)

	buildVars := func(chartURI string, replicas int, zones int, isPaused bool, namespaces []string) map[string]interface{} {
		objs := make([]map[string]interface{}, 0, len(namespaces))
		for _, ns := range namespaces {
			objs = append(objs, map[string]interface{}{"name": ns})
		}
		return map[string]interface{}{
			// ibmcloud_api_key is picked up automatically from TF_VAR_ibmcloud_api_key.
			"provider_visibility":                 "public",
			"source_cluster_id":                   clusterID,
			"source_cluster_resource_group_id":    rgID,
			"region":                              region,
			"existing_brs_instance_crn":           existing_brs_instance_crn,
			"source_brs_connection_name":          fmt.Sprintf("%s-d2-conn", prefix),
			"source_brs_create_new_connection":    true,
			"source_kube_type":                    "openshift",
			"source_connection_env_type":          "kRoksVpc",
			"brs_endpoint_type":                   "public",
			"source_cluster_config_endpoint_type": "default",
			"enable_auto_protect":                 false,
			"dsc_chart_uri":                       chartURI,
			"dsc_replicas":                        replicas,
			"dsc_worker_pool_zones":               zones,
			"policies": []map[string]interface{}{
				{
					"name":              policyName,
					"create_new_policy": true,
					"schedule": map[string]interface{}{
						"unit":         "Days",
						"day_schedule": map[string]interface{}{"frequency": 1},
					},
					"retention": map[string]interface{}{
						"duration": 2,
						"unit":     "Days",
					},
				},
			},
			"protection_groups": []map[string]interface{}{
				{
					"name":             pgName,
					"policy_name":      policyName,
					"is_paused":        isPaused,
					"delete_snapshots": true,
					"objects":          objs,
				},
			},
		}
	}

	tfOpts := addTransientNetworkRetries(terraform.WithDefaultRetryableErrors(t, &terraform.Options{
		TerraformDir: daDir,
		Vars:         buildVars(chartOld, 1, 1, false, []string{nsA}),
	}))
	defer destroyTerraformUnlessKeepOnFail(t, tfOpts)

	// Step 1: Baseline apply (dsc_replicas=1, older chart, [nsA], is_paused=false)
	terraform.InitAndApplyContext(t, context.Background(), tfOpts)

	brsGUID := terraform.OutputContext(t, context.Background(), tfOpts, "brs_instance_guid")
	brsTenant := terraform.OutputContext(t, context.Background(), tfOpts, "brs_tenant_id")
	brsCRN := terraform.OutputContext(t, context.Background(), tfOpts, "brs_instance_crn")
	crnParts := strings.Split(brsCRN, ":")
	require.GreaterOrEqual(t, len(crnParts), 6, "Unexpected BRS CRN format: %s", brsCRN)
	brsRegion := crnParts[5]

	pgIDsStep1 := terraform.OutputMapContext(t, context.Background(), tfOpts, "protection_group_ids")
	pgID1 := pgIDsStep1[pgName]
	require.NotEmpty(t, pgID1, "Expected protection_group_ids[%s] after Step 1", pgName)
	apiPgID := numericBRSID(pgID1)

	verifyDay2State := func(stepLabel, wantChartVer string, wantReplicas int, wantPaused bool, wantNSCount int) []int64 {
		const dscNS = "ibm-brs-data-source-connector"
		repOut, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "statefulset", "dsc", "-o", "jsonpath={.status.readyReplicas}").CombinedOutput()
		require.NoError(t, err, "[%s] Failed reading statefulset/dsc readyReplicas: %s", stepLabel, string(repOut))
		assert.Equal(t, fmt.Sprintf("%d", wantReplicas), strings.TrimSpace(string(repOut)), "[%s] Expected statefulset/dsc readyReplicas=%d", stepLabel, wantReplicas)

		helmOut, helmStderr, err := runCommandCaptureStdout(exec.Command("helm", "list", "-n", dscNS, "--kubeconfig", kubeconfig, "-o", "json")) // #nosec G204
		require.NoError(t, err, "[%s] helm list failed: %s", stepLabel, helmStderr)
		assert.Contains(t, string(helmOut), wantChartVer, "[%s] Expected Helm chart version %s", stepLabel, wantChartVer)

		if wantReplicas >= 3 {
			zones := map[string]bool{}
			for i := 0; i < wantReplicas; i++ {
				nodeOut, nErr := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pod", fmt.Sprintf("dsc-%d", i), "-o", "jsonpath={.spec.nodeName}").CombinedOutput()
				require.NoError(t, nErr, "[%s] Failed reading nodeName for dsc-%d: %s", stepLabel, i, string(nodeOut))
				zOut, zErr := kubectlCmd(kubeconfig, "get", "node", strings.TrimSpace(string(nodeOut)), "-o", `jsonpath={.metadata.labels.topology\.kubernetes\.io/zone}`).CombinedOutput()
				require.NoError(t, zErr, "[%s] Failed reading zone for node %s: %s", stepLabel, string(nodeOut), string(zOut))
				zones[strings.TrimSpace(string(zOut))] = true
			}
			assert.Equal(t, 3, len(zones), "[%s] Expected 3 DSC pods across 3 distinct zones, got %v", stepLabel, zones)
		}

		pgBody, err := brsAPIGet(brsGUID, brsRegion, brsTenant, fmt.Sprintf("/v2/data-protect/protection-groups/%s", apiPgID))
		require.NoError(t, err, "[%s] Failed reading BRS PG %s", stepLabel, apiPgID)
		var pgState struct {
			IsPaused         bool `json:"isPaused"`
			KubernetesParams struct {
				LabelIDs [][]int64 `json:"labelIds"`
			} `json:"kubernetesParams"`
		}
		require.NoError(t, json.Unmarshal(pgBody, &pgState), "[%s] Failed parsing BRS PG JSON: %s", stepLabel, string(pgBody))
		assert.Equal(t, wantPaused, pgState.IsPaused, "[%s] Expected PG isPaused=%v", stepLabel, wantPaused)
		require.Len(t, pgState.KubernetesParams.LabelIDs, wantNSCount, "[%s] Expected PG kubernetesParams.labelIds to have %d namespace selector(s), got %v (raw: %s)", stepLabel, wantNSCount, pgState.KubernetesParams.LabelIDs, string(pgBody))
		labelIDs := make([]int64, 0, len(pgState.KubernetesParams.LabelIDs))
		for i, clause := range pgState.KubernetesParams.LabelIDs {
			require.Len(t, clause, 1, "[%s] Expected single label ID in labelIds[%d], got %v (raw: %s)", stepLabel, i, clause, string(pgBody))
			assert.Greater(t, clause[0], int64(0), "[%s] Expected positive BRS label ID in labelIds[%d]", stepLabel, i)
			labelIDs = append(labelIDs, clause[0])
		}
		return labelIDs
	}

	pvcUIDBytes1, err := kubectlCmd(kubeconfig, "-n", "ibm-brs-data-source-connector", "get", "pvc", "primary-vol-dsc-0", "-o", "jsonpath={.metadata.uid}").CombinedOutput()
	require.NoError(t, err, "Failed to read primary-vol-dsc-0 UID after Step 1: %s", string(pvcUIDBytes1))
	pvcUID1 := strings.TrimSpace(string(pvcUIDBytes1))
	require.NotEmpty(t, pvcUID1, "Expected non-empty primary-vol-dsc-0 UID after Step 1")
	step1LabelIDs := verifyDay2State("step-1-baseline", "7.3.13-release-20260917-27d89876", 1, false, 1)

	// Step 2: In-place DSC chart upgrade + scale 1->3 + pause PG + add nsB
	tfOpts.Vars = buildVars(chartNew, 3, 3, true, []string{nsA, nsB})
	terraform.ApplyContext(t, context.Background(), tfOpts)

	pgIDsStep2 := terraform.OutputMapContext(t, context.Background(), tfOpts, "protection_group_ids")
	assert.Equal(t, pgID1, pgIDsStep2[pgName], "Expected PG ID to remain unchanged (in-place update) after pausing and adding namespace")

	pvcUIDBytes2, err := kubectlCmd(kubeconfig, "-n", "ibm-brs-data-source-connector", "get", "pvc", "primary-vol-dsc-0", "-o", "jsonpath={.metadata.uid}").CombinedOutput()
	require.NoError(t, err, "Failed to read primary-vol-dsc-0 UID after Step 2: %s", string(pvcUIDBytes2))
	assert.Equal(t, pvcUID1, strings.TrimSpace(string(pvcUIDBytes2)), "Expected primary-vol-dsc-0 UID to survive in-place Helm upgrade without PVC loss")
	step2LabelIDs := verifyDay2State("step-2-scale-upgrade-pause", "7.3.13-release-20261002-46146703", 3, true, 2)
	assert.Contains(t, step2LabelIDs, step1LabelIDs[0], "Expected Step 1 namespace %s label ID %d to remain protected in Step 2 (%v)", nsA, step1LabelIDs[0], step2LabelIDs)
	assert.NotEqual(t, step2LabelIDs[0], step2LabelIDs[1], "Expected distinct BRS label IDs for %s and %s", nsA, nsB)

	// Step 3: Unpause PG + remove nsB back to [nsA]
	tfOpts.Vars = buildVars(chartNew, 3, 3, false, []string{nsA})
	terraform.ApplyContext(t, context.Background(), tfOpts)

	pgIDsStep3 := terraform.OutputMapContext(t, context.Background(), tfOpts, "protection_group_ids")
	assert.Equal(t, pgID1, pgIDsStep3[pgName], "Expected PG ID to remain unchanged after unpausing and removing namespace")
	step3LabelIDs := verifyDay2State("step-3-unpause-shrink", "7.3.13-release-20261002-46146703", 3, false, 1)
	assert.Equal(t, step1LabelIDs, step3LabelIDs, "Expected PG labelIds to shrink back to Step 1 namespace %s label ID after removing %s", nsA, nsB)
}

// TestRunMultiSnapshotPointInTimeRecovery runs 2 sequential backups on a
// stateful ROKS workload (mutating data between backup #1 and backup #2),
// verifies incremental backup #2 produces a distinct snapshot, restores
// specifically from snapshot #1 into prefix "pit-v1-", and asserts that the
// restored volume contains the original v1 data (point-in-time fidelity) (COV-28).
func TestRunMultiSnapshotPointInTimeRecovery(t *testing.T) {
	t.Parallel()

	apiKey := os.Getenv("TF_VAR_ibmcloud_api_key")
	require.NotEmpty(t, apiKey, "TF_VAR_ibmcloud_api_key must be set")

	prefix := fmt.Sprintf("ocp-pit-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	rgID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "cluster_resource_group_id")
	region := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)

	sourceNS := fmt.Sprintf("%s-pit-ns", prefix)
	restoredNS := fmt.Sprintf("pit-v1-%s", sourceNS)
	const (
		v1Marker = "v1-initial-state"
		v2Marker = "v2-mutated-state"
	)

	pitManifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: pit-data
  namespace: %[1]s
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: ibmc-vpc-block-metro-5iops-tier
  resources:
    requests:
      storage: 10Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: pit-app
  namespace: %[1]s
spec:
  replicas: 1
  selector:
    matchLabels:
      app: pit-app
  template:
    metadata:
      labels:
        app: pit-app
    spec:
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: `+busyboxTestImage+`
          command:
            - /bin/sh
            - -c
            - "sleep infinity"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: pit-data
`, sourceNS)

	assertProtectableNamespace(t, sourceNS)
	applyManifestWithRetry(t, kubeconfig, pitManifest, fmt.Sprintf("seed point-in-time workload in %s", sourceNS), 15, 10*time.Second)
	defer func() {
		_ = kubectlCmd(kubeconfig, "delete", "namespace", restoredNS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", sourceNS, "--ignore-not-found", "--wait=false").Run()
	}()

	out, err := kubectlRunWithTimeout(6*time.Minute, kubeconfig, "-n", sourceNS, "rollout", "status", "deployment/pit-app", "--timeout=300s")
	require.NoError(t, err, "Source pit-app deployment did not become ready: %s", string(out))
	seedPodFile(t, kubeconfig, sourceNS, "pit-app", "app", "/data/version.txt", v1Marker)

	tempRepoDir, err := files.CopyTerraformFolderToTemp("..", prefix)
	require.NoError(t, err, "Failed to copy repository to temp folder")
	defer cleanupTempDirUnlessKeepOnFail(t, tempRepoDir)
	daDir := filepath.Join(tempRepoDir, fullyConfigurableTerraformDir)
	scriptsDir := filepath.Join(tempRepoDir, "scripts")

	policyName := fmt.Sprintf("%s-pit-policy", prefix)
	pgName := fmt.Sprintf("%s-pit-pg", prefix)

	tfOpts := addTransientNetworkRetries(terraform.WithDefaultRetryableErrors(t, &terraform.Options{
		TerraformDir: daDir,
		Vars: map[string]interface{}{
			// ibmcloud_api_key is picked up automatically from TF_VAR_ibmcloud_api_key.
			"provider_visibility":                 "public",
			"source_cluster_id":                   clusterID,
			"source_cluster_resource_group_id":    rgID,
			"region":                              region,
			"existing_brs_instance_crn":           existing_brs_instance_crn,
			"source_brs_connection_name":          fmt.Sprintf("%s-pit-conn", prefix),
			"source_brs_create_new_connection":    true,
			"source_kube_type":                    "openshift",
			"source_connection_env_type":          "kRoksVpc",
			"brs_endpoint_type":                   "public",
			"source_cluster_config_endpoint_type": "default",
			"dsc_replicas":                        1,
			"enable_auto_protect":                 false,
			"deployment_mode":                     "backup_only",
			"policies": []map[string]interface{}{
				{
					"name":              policyName,
					"create_new_policy": true,
					"schedule": map[string]interface{}{
						"unit":         "Days",
						"day_schedule": map[string]interface{}{"frequency": 1},
					},
					"retention": map[string]interface{}{
						"duration": 2,
						"unit":     "Days",
					},
				},
			},
			"protection_groups": []map[string]interface{}{
				{
					"name":             pgName,
					"policy_name":      policyName,
					"delete_snapshots": true,
					"objects": []map[string]interface{}{
						{"name": sourceNS},
					},
				},
			},
		},
	}))
	defer destroyTerraformUnlessKeepOnFail(t, tfOpts)

	terraform.InitAndApplyContext(t, context.Background(), tfOpts)

	brsGUID := terraform.OutputContext(t, context.Background(), tfOpts, "brs_instance_guid")
	brsTenant := terraform.OutputContext(t, context.Background(), tfOpts, "brs_tenant_id")
	brsCRN := terraform.OutputContext(t, context.Background(), tfOpts, "brs_instance_crn")
	pgIDs := terraform.OutputMapContext(t, context.Background(), tfOpts, "protection_group_ids")
	pgID := pgIDs[pgName]
	require.NotEmpty(t, pgID, "Expected protection_group_ids[%s]", pgName)

	// Extract BRS region from CRN (crn:v1:bluemix:public:backup-recovery:<region>:...).
	crnParts := strings.Split(brsCRN, ":")
	require.GreaterOrEqual(t, len(crnParts), 6, "Unexpected BRS CRN format: %s", brsCRN)
	brsURL := fmt.Sprintf("https://%s.%s.backup-recovery.cloud.ibm.com", brsGUID, crnParts[5])

	runBackupAndGetSnapshot := func(ignoreSnapshotID string) string {
		trigCmd := exec.Command(filepath.Join(scriptsDir, "trigger_backup_run.sh"), brsURL, brsTenant, "public", brsGUID, pgID) // #nosec G204
		trigCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                          // pragma: allowlist secret
		trigOut, trigErr := trigCmd.CombinedOutput()
		require.NoError(t, trigErr, "trigger_backup_run.sh failed: %s", string(trigOut))

		waitCmd := exec.Command(filepath.Join(scriptsDir, "wait_for_backup_run.sh"), brsURL, brsTenant, "public", brsGUID, pgID, "45", "30") // #nosec G204
		waitEnv := append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                                          // pragma: allowlist secret
		if ignoreSnapshotID != "" {
			waitEnv = append(waitEnv, fmt.Sprintf("IGNORE_SNAPSHOT_ID=%s", ignoreSnapshotID))
		}
		waitCmd.Env = waitEnv
		waitOut, waitStderr, waitErr := runCommandCaptureStdout(waitCmd)
		require.NoError(t, waitErr, "wait_for_backup_run.sh failed: %s (stderr: %s)", string(waitOut), waitStderr)

		var res struct {
			SnapshotID string `json:"snapshot_id"`
		}
		require.NoError(t, json.Unmarshal(waitOut, &res), "Failed to parse wait_for_backup_run.sh JSON: %s (stderr: %s)", string(waitOut), waitStderr)
		require.NotEmpty(t, res.SnapshotID, "Expected non-empty snapshot_id")
		return res.SnapshotID
	}

	// Backup #1 (captures v1-initial-state)
	snapshotID1 := runBackupAndGetSnapshot("")

	// Mutate data on the live PVC to v2-mutated-state
	mutOut, err := kubectlCmd(kubeconfig, "-n", sourceNS, "exec", "deployment/pit-app", "--", "sh", "-c", fmt.Sprintf("printf '%%s\\n' '%s' > /data/version.txt && sync", v2Marker)).CombinedOutput()
	require.NoError(t, err, "Failed to mutate data before incremental backup #2: %s", string(mutOut))

	// Backup #2 (incremental backup capturing v2-mutated-state)
	snapshotID2 := runBackupAndGetSnapshot(snapshotID1)
	require.NotEqual(t, snapshotID1, snapshotID2, "Expected incremental backup #2 to produce a distinct snapshot ID")

	// Trigger point-in-time recovery specifically from Snapshot #1
	recCmd := exec.Command(filepath.Join(scriptsDir, "trigger_recovery.sh"), brsURL, brsTenant, "public", brsGUID, pgID, snapshotID1, fmt.Sprintf("pit-v1-%s", prefix), "pit-v1-", "") // #nosec G204
	recCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                                                                                      // pragma: allowlist secret
	recOut, recStderr, err := runCommandCaptureStdout(recCmd)
	require.NoError(t, err, "trigger_recovery.sh for snapshot #1 failed: %s (stderr: %s)", string(recOut), recStderr)
	lines := strings.Split(strings.TrimSpace(string(recOut)), "\n")
	recoveryID := strings.TrimSpace(lines[len(lines)-1])
	require.NotEmpty(t, recoveryID, "Expected non-empty recovery_id from trigger_recovery.sh")

	waitRecCmd := exec.Command(filepath.Join(scriptsDir, "wait_for_recovery_completion.sh"), brsURL, brsTenant, "public", brsGUID, recoveryID, "30", "30") // #nosec G204
	waitRecCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                                                      // pragma: allowlist secret
	waitRecOut, err := waitRecCmd.CombinedOutput()
	require.NoError(t, err, "wait_for_recovery_completion.sh failed: %s", string(waitRecOut))

	// Verify restored pod in pit-v1-<sourceNS> contains v1-initial-state (NOT v2-mutated-state)
	out, err = kubectlRunWithTimeout(6*time.Minute, kubeconfig, "-n", restoredNS, "rollout", "status", "deployment/pit-app", "--timeout=300s")
	require.NoError(t, err, "Restored pit-app deployment did not become ready in %s: %s", restoredNS, string(out))

	restoredData, err := kubectlCmd(kubeconfig, "-n", restoredNS, "exec", "deployment/pit-app", "--", "cat", "/data/version.txt").CombinedOutput()
	require.NoError(t, err, "Failed to read /data/version.txt from restored pod: %s", string(restoredData))
	assert.Equal(t, v1Marker, strings.TrimSpace(string(restoredData)), "Expected point-in-time restore from snapshot #1 to contain v1-initial-state, not v2-mutated-state")
}

// TestRunFullyConfigurableKMSEncryptedPVCs provisions a Key Protect root key
// and server-protect->kms IAM authorization, creates a KMS-encrypted VPC Block
// CSI StorageClass + stateful workload on ROKS, runs full backup and same-cluster
// recovery via the DA, and verifies the restored PVC binds using the KMS
// StorageClass and preserves encrypted volume data (COV-26).
func TestRunFullyConfigurableKMSEncryptedPVCs(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-kms-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources", map[string]interface{}{
		"enable_kms_encryption": true,
	})
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	kmsKeyCRN := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "kms_key_crn")
	require.NotEmpty(t, kmsKeyCRN, "Expected non-empty kms_key_crn output when enable_kms_encryption = true")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)

	scName := fmt.Sprintf("%s-kms-block", prefix)
	sourceNS := fmt.Sprintf("%s-kms-ns", prefix)
	restoredNS := fmt.Sprintf("restored-%s", sourceNS)
	const markerValue = "cov-26-kms-intact"

	kmsManifest := fmt.Sprintf(`apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: %[1]s
provisioner: vpc.block.csi.ibm.io
reclaimPolicy: Delete
volumeBindingMode: Immediate
allowVolumeExpansion: true
parameters:
  profile: "10iops-tier"
  billingType: hourly
  encrypted: "true"
  encryptionKey: "%[2]s"
  csi.storage.k8s.io/fstype: "ext4"
---
apiVersion: v1
kind: Namespace
metadata:
  name: %[3]s
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: kms-secret-data
  namespace: %[3]s
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: %[1]s
  resources:
    requests:
      storage: 10Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: kms-app
  namespace: %[3]s
spec:
  replicas: 1
  selector:
    matchLabels:
      app: kms-app
  template:
    metadata:
      labels:
        app: kms-app
    spec:
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: `+busyboxTestImage+`
          command:
            - /bin/sh
            - -c
            - "sleep infinity"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: kms-secret-data
`, scName, kmsKeyCRN, sourceNS)

	assertProtectableNamespace(t, sourceNS)
	applyManifestWithRetry(t, kubeconfig, kmsManifest, fmt.Sprintf("seed KMS-encrypted workload in %s", sourceNS), 25, 10*time.Second)
	defer func() {
		_ = kubectlCmd(kubeconfig, "delete", "namespace", restoredNS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", sourceNS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "storageclass", scName, "--ignore-not-found", "--wait=false").Run()
	}()

	out, err := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", sourceNS, "rollout", "status", "deployment/kms-app", "--timeout=360s")
	if err != nil {
		dumpNamespaceDiagnostics(t, kubeconfig, sourceNS)
	}
	require.NoError(t, err, "Source kms-app deployment did not become ready: %s", string(out))
	seedPodFile(t, kubeconfig, sourceNS, "kms-app", "app", "/data/secret.txt", markerValue)

	options := newDASchematicOptions(t, "fc-kms", clusterRegion, false, true)

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		switch v.Name {
		case "source_brs_connection_name":
			vars[i].Value = fmt.Sprintf("%s-kms-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{
			Name:     "protection_groups",
			DataType: "list(object)",
			Value: []map[string]interface{}{
				{
					"name":                  fmt.Sprintf("%s-kms-pg", prefix),
					"policy_name":           fmt.Sprintf("%s-test-policy", prefix),
					"leverage_csi_snapshot": true,
					"delete_snapshots":      true,
					"objects": []map[string]interface{}{
						{"name": sourceNS},
					},
				},
			},
		},
		testschematic.TestSchematicTerraformVar{Name: "deployment_mode", Value: "full_backup_recovery", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_type", Value: "same-cluster", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_namespace_prefix", Value: "restored-", DataType: "string"},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(_ *testschematic.TestSchematicOptions) error {
		pvcPhase, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "pvc", "kms-secret-data", "-o", "jsonpath={.status.phase}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(pvcPhase)) != "Bound" {
			return fmt.Errorf("expected restored KMS PVC kms-secret-data in %s to be Bound, got %q (err=%v)", restoredNS, string(pvcPhase), err)
		}
		pvcSC, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "pvc", "kms-secret-data", "-o", "jsonpath={.spec.storageClassName}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(pvcSC)) != scName {
			return fmt.Errorf("expected restored PVC storageClassName %q in %s, got %q (err=%v)", scName, restoredNS, string(pvcSC), err)
		}
		if rolloutOut, err := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", restoredNS, "rollout", "status", "deployment/kms-app", "--timeout=360s"); err != nil { // #nosec G204
			dumpNamespaceDiagnostics(t, kubeconfig, restoredNS)
			return fmt.Errorf("restored kms-app deployment did not become ready in %s: %w (%s)", restoredNS, err, string(rolloutOut))
		}
		dataOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "exec", "deployment/kms-app", "--", "cat", "/data/secret.txt").CombinedOutput()
		if err != nil || !strings.Contains(string(dataOut), markerValue) {
			return fmt.Errorf("expected restored KMS marker %q in %s, got %q (err=%v)", markerValue, restoredNS, string(dataOut), err)
		}
		return nil
	})

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableLabelNamesAnd7313Features validates IBM provider v2.12.0
// / IBM BaaS 7.3.13 features end-to-end (COV-29, COV-30), including full
// namespace-by-name post-restore resilience:
//   - upgrade_mode = "kAlwaysAsk" on source registration
//   - label_names using built-in kubernetes.io/metadata.name:<ns> (namespace-by-name protection)
//   - exclude_label_names ("backup-skip:true")
//   - cluster_scoped_resource_inclusion_policy = "kDependentOnly"
//   - Full lifecycle: Backup #1 -> delete namespace -> in-place restore (new UID) ->
//     mutate data -> Backup #2 on the same PG without manual repoint, asserting
//     non-zero backup stats and that incNS (not excNS) is backed up.
func TestRunFullyConfigurableLabelNamesAnd7313Features(t *testing.T) {
	t.Parallel()

	apiKey := os.Getenv("TF_VAR_ibmcloud_api_key")
	require.NotEmpty(t, apiKey, "TF_VAR_ibmcloud_api_key must be set")

	prefix := fmt.Sprintf("ocp-lbl-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	rgID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "cluster_resource_group_id")
	region := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)

	incNS := fmt.Sprintf("%s-lbl-inc", prefix)
	inc2NS := fmt.Sprintf("%s-lbl-tier", prefix)
	excNS := fmt.Sprintf("%s-lbl-exc", prefix)
	const (
		v1Marker = "v1-before-delete"
		v2Marker = "v2-after-restore"
	)

	nsManifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: lbl-data
  namespace: %[1]s
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: ibmc-vpc-block-metro-5iops-tier
  resources:
    requests:
      storage: 10Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: lbl-app
  namespace: %[1]s
spec:
  replicas: 1
  selector:
    matchLabels:
      app: lbl-app
  template:
    metadata:
      labels:
        app: lbl-app
    spec:
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: `+busyboxTestImage+`
          command:
            - /bin/sh
            - -c
            - "sleep infinity"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: lbl-data
---
apiVersion: v1
kind: Namespace
metadata:
  name: %[2]s
  labels:
    backup-tier: gold
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: tier-seed
  namespace: %[2]s
data:
  purpose: label-or-match
---
apiVersion: v1
kind: Namespace
metadata:
  name: %[3]s
  labels:
    backup-tier: gold
    backup-skip: "true"
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: exc-seed
  namespace: %[3]s
data:
  purpose: exclude-label-verification
`, incNS, inc2NS, excNS)

	assertProtectableNamespace(t, incNS)
	assertProtectableNamespace(t, inc2NS)
	assertProtectableNamespace(t, excNS)
	applyManifestWithRetry(t, kubeconfig, nsManifest, "seed labeled namespaces and workload", 15, 10*time.Second)
	defer func() {
		_ = kubectlCmd(kubeconfig, "delete", "namespace", incNS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", inc2NS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", excNS, "--ignore-not-found", "--wait=false").Run()
	}()

	out, err := kubectlRunWithTimeout(6*time.Minute, kubeconfig, "-n", incNS, "rollout", "status", "deployment/lbl-app", "--timeout=300s")
	require.NoError(t, err, "Source lbl-app deployment did not become ready in %s: %s", incNS, string(out))
	seedPodFile(t, kubeconfig, incNS, "lbl-app", "app", "/data/marker.txt", v1Marker)

	origUIDOut, err := kubectlCmd(kubeconfig, "get", "namespace", incNS, "-o", "jsonpath={.metadata.uid}").CombinedOutput()
	require.NoError(t, err, "Failed to read original UID of %s: %s", incNS, string(origUIDOut))
	origUID := strings.TrimSpace(string(origUIDOut))
	require.NotEmpty(t, origUID, "Expected non-empty original namespace UID")

	tempRepoDir, err := files.CopyTerraformFolderToTemp("..", prefix)
	require.NoError(t, err, "Failed to copy repository to temp folder")
	defer cleanupTempDirUnlessKeepOnFail(t, tempRepoDir)
	daDir := filepath.Join(tempRepoDir, fullyConfigurableTerraformDir)
	scriptsDir := filepath.Join(tempRepoDir, "scripts")

	policyName := fmt.Sprintf("%s-lbl-policy", prefix)
	pgName := fmt.Sprintf("%s-lbl-pg", prefix)

	tfOpts := addTransientNetworkRetries(terraform.WithDefaultRetryableErrors(t, &terraform.Options{
		TerraformDir: daDir,
		Vars: map[string]interface{}{
			// ibmcloud_api_key is picked up automatically from TF_VAR_ibmcloud_api_key.
			"provider_visibility":                 "public",
			"source_cluster_id":                   clusterID,
			"source_cluster_resource_group_id":    rgID,
			"region":                              region,
			"existing_brs_instance_crn":           existing_brs_instance_crn,
			"source_brs_connection_name":          fmt.Sprintf("%s-lbl-conn", prefix),
			"source_brs_create_new_connection":    true,
			"source_kube_type":                    "openshift",
			"source_connection_env_type":          "kRoksVpc",
			"brs_endpoint_type":                   "public",
			"source_cluster_config_endpoint_type": "default",
			"dsc_replicas":                        1,
			"enable_auto_protect":                 false,
			"deployment_mode":                     "backup_only",
			"upgrade_mode":                        "kAlwaysAsk",
			"policies": []map[string]interface{}{
				{
					"name":              policyName,
					"create_new_policy": true,
					"schedule": map[string]interface{}{
						"unit":         "Days",
						"day_schedule": map[string]interface{}{"frequency": 1},
					},
					"retention": map[string]interface{}{
						"duration": 2,
						"unit":     "Days",
					},
				},
			},
			"protection_groups": []map[string]interface{}{
				{
					"name":        pgName,
					"policy_name": policyName,
					"cluster_scoped_resource_inclusion_policy": "kDependentOnly",
					"delete_snapshots":                         true,
					"label_names": [][]string{
						{fmt.Sprintf("kubernetes.io/metadata.name:%s", incNS)},
						{"backup-tier:gold"},
					},
					"exclude_label_names": [][]string{
						{"backup-skip:true"},
					},
				},
			},
		},
	}))
	defer destroyTerraformUnlessKeepOnFail(t, tfOpts)

	terraform.InitAndApplyContext(t, context.Background(), tfOpts)

	brsGUID := terraform.OutputContext(t, context.Background(), tfOpts, "brs_instance_guid")
	brsTenant := terraform.OutputContext(t, context.Background(), tfOpts, "brs_tenant_id")
	brsCRN := terraform.OutputContext(t, context.Background(), tfOpts, "brs_instance_crn")
	srcRegID := terraform.OutputContext(t, context.Background(), tfOpts, "source_registration_id")
	pgIDs := terraform.OutputMapContext(t, context.Background(), tfOpts, "protection_group_ids")
	pgID := pgIDs[pgName]
	require.NotEmpty(t, pgID, "Expected protection_group_ids[%s]", pgName)

	apiPgID := numericBRSID(pgID)

	crnParts := strings.Split(brsCRN, ":")
	require.GreaterOrEqual(t, len(crnParts), 6, "Unexpected BRS CRN format: %s", brsCRN)
	brsRegion := crnParts[5]
	brsURL := fmt.Sprintf("https://%s.%s.backup-recovery.cloud.ibm.com", brsGUID, brsRegion)

	// Verify v2.12.0 registration upgradeMode and PG clusterScopedResourceInclusionPolicy via BRS API.
	regObj, regErr := verifyBRSRegistrationExists(brsGUID, brsRegion, brsTenant, srcRegID)
	require.NoError(t, regErr, "Failed verifying source registration in BRS API")
	k8sParams, _ := regObj["kubernetesParams"].(map[string]interface{})
	assert.Equal(t, "kAlwaysAsk", k8sParams["upgradeMode"], "Expected upgradeMode=kAlwaysAsk on BRS registration")

	pgBody, pgErr := brsAPIGet(brsGUID, brsRegion, brsTenant, fmt.Sprintf("/v2/data-protect/protection-groups/%s", apiPgID))
	require.NoError(t, pgErr, "Failed fetching PG %s from BRS API", apiPgID)
	assert.Contains(t, string(pgBody), `"kDependentOnly"`, "Expected clusterScopedResourceInclusionPolicy=kDependentOnly on BRS PG")

	runBackupAndVerify := func(phase, ignoreSnapshotID string) string {
		trigCmd := exec.Command(filepath.Join(scriptsDir, "trigger_backup_run.sh"), brsURL, brsTenant, "public", brsGUID, apiPgID) // #nosec G204
		trigCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                             // pragma: allowlist secret
		trigOut, trigErr := trigCmd.CombinedOutput()
		require.NoError(t, trigErr, "[%s] trigger_backup_run.sh failed: %s", phase, string(trigOut))

		waitCmd := exec.Command(filepath.Join(scriptsDir, "wait_for_backup_run.sh"), brsURL, brsTenant, "public", brsGUID, apiPgID, "45", "30") // #nosec G204
		waitEnv := append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                                             // pragma: allowlist secret
		if ignoreSnapshotID != "" {
			waitEnv = append(waitEnv, fmt.Sprintf("IGNORE_SNAPSHOT_ID=%s", ignoreSnapshotID))
		}
		waitCmd.Env = waitEnv
		waitOut, waitStderr, waitErr := runCommandCaptureStdout(waitCmd)
		require.NoError(t, waitErr, "[%s] wait_for_backup_run.sh failed: %s (stderr: %s)", phase, string(waitOut), waitStderr)

		var res struct {
			SnapshotID string `json:"snapshot_id"`
		}
		require.NoError(t, json.Unmarshal(waitOut, &res), "[%s] Failed to parse wait_for_backup_run.sh JSON: %s (stderr: %s)", phase, string(waitOut), waitStderr)
		require.NotEmpty(t, res.SnapshotID, "[%s] Expected non-empty snapshot_id", phase)

		// Inspect latest run object details to verify incNS & inc2NS (not excNS) were backed up
		// with non-zero bytes (catches silent 0-byte [1-10-8] failures after restore).
		inspOut, inspErr := brsAPIGet(brsGUID, brsRegion, brsTenant, fmt.Sprintf("/v2/data-protect/protection-groups/%s/runs?includeObjectDetails=true&numRuns=1", apiPgID))
		require.NoError(t, inspErr, "[%s] Failed to inspect latest backup run", phase)

		var runsResp struct {
			Runs []struct {
				Objects []struct {
					Object struct {
						Name string `json:"name"`
					} `json:"object"`
					LocalSnapshotInfo *struct {
						SnapshotInfo *struct {
							Status string `json:"status"`
							Stats  *struct {
								BytesRead        int64 `json:"bytesRead"`
								BytesWritten     int64 `json:"bytesWritten"`
								LogicalSizeBytes int64 `json:"logicalSizeBytes"`
							} `json:"stats"`
						} `json:"snapshotInfo"`
					} `json:"localSnapshotInfo"`
					ArchivalInfo *struct {
						ArchivalTargetResults []struct {
							Status string `json:"status"`
							Stats  *struct {
								BytesRead                int64 `json:"bytesRead"`
								BytesWritten             int64 `json:"bytesWritten"`
								LogicalSizeBytes         int64 `json:"logicalSizeBytes"`
								PhysicalBytesTransferred int64 `json:"physicalBytesTransferred"`
							} `json:"stats"`
						} `json:"archivalTargetResults"`
					} `json:"archivalInfo"`
				} `json:"objects"`
			} `json:"runs"`
		}
		require.NoError(t, json.Unmarshal(inspOut, &runsResp), "[%s] Failed to parse BRS runs response: %s", phase, string(inspOut))
		require.NotEmpty(t, runsResp.Runs, "[%s] Expected at least 1 backup run", phase)

		foundInc := false
		foundInc2 := false
		foundExc := false
		var incBytes int64
		for _, obj := range runsResp.Runs[0].Objects {
			if obj.Object.Name == incNS {
				foundInc = true
				if obj.LocalSnapshotInfo != nil && obj.LocalSnapshotInfo.SnapshotInfo != nil && obj.LocalSnapshotInfo.SnapshotInfo.Stats != nil {
					s := obj.LocalSnapshotInfo.SnapshotInfo.Stats
					incBytes += s.BytesRead + s.BytesWritten + s.LogicalSizeBytes
				}
				if obj.ArchivalInfo != nil {
					for _, ar := range obj.ArchivalInfo.ArchivalTargetResults {
						if ar.Stats != nil {
							incBytes += ar.Stats.BytesRead + ar.Stats.BytesWritten + ar.Stats.LogicalSizeBytes + ar.Stats.PhysicalBytesTransferred
						}
					}
				}
			}
			if obj.Object.Name == inc2NS {
				foundInc2 = true
			}
			if obj.Object.Name == excNS {
				foundExc = true
			}
		}
		assert.True(t, foundInc, "[%s] Expected included namespace %s in backup run objects", phase, incNS)
		assert.True(t, foundInc2, "[%s] Expected backup-tier:gold namespace %s in backup run objects (proves OR label_names matched)", phase, inc2NS)
		assert.False(t, foundExc, "[%s] Expected excluded namespace %s NOT to be in backup run objects (proves exclude_label_names filtered backup-tier:gold)", phase, excNS)
		if incBytes == 0 {
			if rawRun, mErr := json.Marshal(runsResp.Runs[0]); mErr == nil {
				t.Logf("[diag] [%s] zero backup stats for %s; raw runs[0]=%s", phase, incNS, string(rawRun))
			}
		}
		assert.Greater(t, incBytes, int64(0), "[%s] Expected non-zero backup stats for %s (guards against silent 0-byte [1-10-8] failure)", phase, incNS)

		return res.SnapshotID
	}

	// Phase 1 — Initial Backup #1 via kubernetes.io/metadata.name:<incNS>
	snapshotID1 := runBackupAndVerify("backup-1-initial", "")

	// Phase 2 — Delete incNS completely, then restore it in-place (same name, brand-new UID)
	delOut, err := kubectlRunWithTimeout(6*time.Minute, kubeconfig, "delete", "namespace", incNS, "--wait=true", "--timeout=300s")
	require.NoError(t, err, "Failed to delete namespace %s before restore: %s", incNS, string(delOut))

	recCmd := exec.Command(filepath.Join(scriptsDir, "trigger_recovery.sh"), brsURL, brsTenant, "public", brsGUID, apiPgID, snapshotID1, fmt.Sprintf("lbl-inplace-%s", prefix), "", "") // #nosec G204
	recCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                                                                                       // pragma: allowlist secret
	recOut, recStderr, err := runCommandCaptureStdout(recCmd)
	require.NoError(t, err, "trigger_recovery.sh (in-place restore of %s) failed: %s (stderr: %s)", incNS, string(recOut), recStderr)
	recLines := strings.Split(strings.TrimSpace(string(recOut)), "\n")
	recoveryID := strings.TrimSpace(recLines[len(recLines)-1])
	require.NotEmpty(t, recoveryID, "Expected non-empty recovery_id from trigger_recovery.sh")

	waitRecCmd := exec.Command(filepath.Join(scriptsDir, "wait_for_recovery_completion.sh"), brsURL, brsTenant, "public", brsGUID, recoveryID, "30", "30") // #nosec G204
	waitRecCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                                                      // pragma: allowlist secret
	waitRecOut, err := waitRecCmd.CombinedOutput()
	require.NoError(t, err, "wait_for_recovery_completion.sh failed: %s", string(waitRecOut))

	// Verify restored namespace has a NEW Kubernetes UID and preserves v1 data
	out, err = kubectlRunWithTimeout(6*time.Minute, kubeconfig, "-n", incNS, "rollout", "status", "deployment/lbl-app", "--timeout=300s")
	require.NoError(t, err, "Restored lbl-app deployment did not become ready in %s: %s", incNS, string(out))

	restoredUIDOut, err := kubectlCmd(kubeconfig, "get", "namespace", incNS, "-o", "jsonpath={.metadata.uid}").CombinedOutput()
	require.NoError(t, err, "Failed to read restored UID of %s: %s", incNS, string(restoredUIDOut))
	restoredUID := strings.TrimSpace(string(restoredUIDOut))
	assert.NotEqual(t, origUID, restoredUID, "Expected restored namespace %s to have a new Kubernetes UID", incNS)

	restoredData, err := kubectlCmd(kubeconfig, "-n", incNS, "exec", "deployment/lbl-app", "--", "cat", "/data/marker.txt").CombinedOutput()
	require.NoError(t, err, "Failed to read /data/marker.txt from restored pod: %s", string(restoredData))
	assert.Equal(t, v1Marker, strings.TrimSpace(string(restoredData)), "Expected restored PVC to preserve v1-before-delete marker")

	// Mutate data post-restore before running Backup #2
	mutOut, err := kubectlCmd(kubeconfig, "-n", incNS, "exec", "deployment/lbl-app", "--", "sh", "-c", fmt.Sprintf("printf '%%s\\n' '%s' > /data/marker.txt && sync", v2Marker)).CombinedOutput()
	require.NoError(t, err, "Failed to mutate data after restore: %s", string(mutOut))

	// Phase 3 — Re-backup on the SAME unchanged label-based PG (no manual repoint!)
	snapshotID2 := runBackupAndVerify("backup-2-post-restore", snapshotID1)
	assert.NotEqual(t, snapshotID1, snapshotID2, "Expected post-restore Backup #2 to produce a distinct snapshot ID")
}

// rfsValidRegions lists IBM Cloud regions that support Regional File Storage (profile: rfs).
var rfsValidRegions = []string{"us-south", "us-east", "eu-de", "eu-gb", "jp-tok"}

// dumpNamespaceDiagnostics prints best-effort pod/PVC/event and log diagnostics
// for ns when a deployment rollout times out.
func dumpNamespaceDiagnostics(t *testing.T, kubeconfig, ns string) {
	t.Helper()
	cmds := [][]string{
		{"-n", ns, "get", "pods,pvc,events", "-o", "wide"},
		{"-n", ns, "describe", "pvc"},
		{"-n", ns, "describe", "pods"},
		{"-n", ns, "logs", "--all-containers=true", "--tail=50", "--prefix=true", "-l", "app"},
	}
	for _, args := range cmds {
		out, err := kubectlCmd(kubeconfig, args...).CombinedOutput()
		t.Logf("[diag] kubectl %s (err=%v):\n%s", strings.Join(args, " "), err, string(out))
	}
}

// failOnHookErr wraps a testschematic PostApplyHook so returned errors actually
// fail the Go test (ibmcloud-terratest-wrapper only logs PostApplyHook errors)
// while still returning the error instead of aborting teardown via require.
func failOnHookErr(t *testing.T, fn func(*testschematic.TestSchematicOptions) error) func(*testschematic.TestSchematicOptions) error {
	t.Helper()
	return func(o *testschematic.TestSchematicOptions) error {
		err := fn(o)
		assert.NoError(t, err, "PostApplyHook verification failed")
		return err
	}
}

// dumpDSCDiagnostics prints best-effort DSC pod/PVC/event/log and PV diagnostics
// when a DSC storage E2E test fails before teardown.
func dumpDSCDiagnostics(t *testing.T, kubeconfig, dscNS string) {
	t.Helper()
	cmds := [][]string{
		{"-n", dscNS, "get", "pods,pvc,events,statefulset", "-o", "wide"},
		{"-n", dscNS, "describe", "pvc"},
		{"-n", dscNS, "describe", "pods"},
		{"-n", dscNS, "logs", "pod/dsc-0", "--all-containers=true", "--tail=80", "--prefix=true"},
		{"-n", dscNS, "logs", "pod/dsc-0", "--all-containers=true", "--previous", "--tail=80", "--prefix=true"},
		{"get", "pv", "-o", "wide"},
		{"-n", "kube-system", "get", "pods", "-l", "app=ibm-vpc-file-csi-node", "-o", "wide"},
	}
	for _, args := range cmds {
		out, err := kubectlCmd(kubeconfig, args...).CombinedOutput()
		t.Logf("[dsc-diag] kubectl %s (err=%v):\n%s", strings.Join(args, " "), err, string(out))
	}
}

// verifyDSCPVCAndPod verifies that the DSC PVC (primary-vol-dsc-0) is Bound on the
// expected StorageClass and CSI driver, and that pod dsc-0 is Ready.
func verifyDSCPVCAndPod(t *testing.T, kubeconfig, dscNS, expectedSC, expectedCSIDriver string) error {
	t.Helper()

	phaseOut, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pvc", "primary-vol-dsc-0", "-o", "jsonpath={.status.phase}").CombinedOutput()
	if err != nil || strings.TrimSpace(string(phaseOut)) != "Bound" {
		return fmt.Errorf("expected DSC PVC primary-vol-dsc-0 in %s to be Bound, got %q (err=%v)", dscNS, string(phaseOut), err)
	}

	pvNameOut, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pvc", "primary-vol-dsc-0", "-o", "jsonpath={.spec.volumeName}").CombinedOutput()
	pvName := strings.TrimSpace(string(pvNameOut))
	if err != nil || pvName == "" {
		return fmt.Errorf("expected non-empty volumeName for primary-vol-dsc-0 in %s, got %q (err=%v)", dscNS, pvName, err)
	}

	// The DSC Helm chart sets legacy annotation volume.beta.kubernetes.io/storage-class
	// instead of pvc.spec.storageClassName, so fall back to pv.spec.storageClassName.
	scOut, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pvc", "primary-vol-dsc-0", "-o", "jsonpath={.spec.storageClassName}").CombinedOutput()
	actualSC := strings.TrimSpace(string(scOut))
	if err == nil && actualSC == "" {
		scOut, err = kubectlCmd(kubeconfig, "get", "pv", pvName, "-o", "jsonpath={.spec.storageClassName}").CombinedOutput()
		actualSC = strings.TrimSpace(string(scOut))
	}
	if err != nil || actualSC != expectedSC {
		return fmt.Errorf("expected DSC PVC storageClassName %q in %s (PV %s), got %q (err=%v)", expectedSC, dscNS, pvName, actualSC, err)
	}

	driverOut, err := kubectlCmd(kubeconfig, "get", "pv", pvName, "-o", "jsonpath={.spec.csi.driver}").CombinedOutput()
	if err != nil || strings.TrimSpace(string(driverOut)) != expectedCSIDriver {
		return fmt.Errorf("expected PV %s CSI driver %q, got %q (err=%v)", pvName, expectedCSIDriver, string(driverOut), err)
	}

	readyOut, err := kubectlCmd(kubeconfig, "-n", dscNS, "get", "pod", "dsc-0", "-o", `jsonpath={.status.conditions[?(@.type=="Ready")].status}`).CombinedOutput()
	if err != nil || strings.TrimSpace(string(readyOut)) != "True" {
		return fmt.Errorf("expected DSC pod dsc-0 in %s Ready=True, got %q (err=%v)", dscNS, string(readyOut), err)
	}

	t.Logf("Verified DSC PVC primary-vol-dsc-0 (Bound, sc=%s, driver=%s) and pod dsc-0 (Ready=True) in %s", expectedSC, expectedCSIDriver, dscNS)
	return nil
}

// TestRunFullyConfigurableDSCOnVPCFileStorage verifies DSC installation on a
// custom uid/gid=1000 VPC Regional File StorageClass and end-to-end backup &
// same-cluster restore of a VPC File RWX workload (COV-32).
func TestRunFullyConfigurableDSCOnVPCFileStorage(t *testing.T) {
	if os.Getenv("RUN_ROKS_FILE_DSC") != "true" {
		t.Skip("Skipping ROKS DSC on VPC File (COV-32): BRS DSC chart 7.3.13 init_pv.sh runs 'cp -a' which fails mid-copy on RHCOS SELinux + NFSv4 (vpc.file.csi.ibm.io), leaving primary-vol-dsc-0 in Init:CrashLoopBackOff. IKS DSC on VPC File is validated in TestRunFullyConfigurableIKSDSCFileAndBlock and ROKS VPC File workloads in TestRunFullyConfigurableRWXFileStorage. Set RUN_ROKS_FILE_DSC=true to force.")
	}
	t.Parallel()

	prefix := fmt.Sprintf("ocp-dscf-%s", strings.ToLower(random.UniqueID()))
	dscfRegion := rfsValidRegions[common.CryptoIntn(len(rfsValidRegions))]
	existingTerraformOptions := setupTerraform(t, prefix, "./resources", map[string]interface{}{
		"region":              dscfRegion,
		"enable_vpc_file_csi": true,
	})
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	kubeconfig := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "kubeconfig_file_path")

	const dscFileSC = "ibmc-vpc-file-regional-max-bandwidth-sds-uid1000"
	const workloadFileSC = "ibmc-vpc-file-regional-max-bandwidth-sds"
	const markerValue = "cov-32-dsc-file-intact"
	sourceNS := fmt.Sprintf("%s-file-ns", prefix)
	restoredNS := fmt.Sprintf("restored-%s", sourceNS)

	scManifest := fmt.Sprintf(`apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: %[1]s
provisioner: vpc.file.csi.ibm.io
reclaimPolicy: Delete
allowVolumeExpansion: true
volumeBindingMode: WaitForFirstConsumer
parameters:
  profile: rfs
  encrypted: "false"
  uid: "1000"
  gid: "1000"
`, dscFileSC)

	applyManifestWithRetry(t, kubeconfig, scManifest, fmt.Sprintf("create DSC VPC File StorageClass %s", dscFileSC), 15, 10*time.Second)
	defer func() {
		_ = kubectlCmd(kubeconfig, "delete", "storageclass", dscFileSC, "--ignore-not-found", "--wait=false").Run()
	}()

	workloadManifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: anyuid-scc-binding
  namespace: %[1]s
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: system:openshift:scc:anyuid
subjects:
  - kind: ServiceAccount
    name: default
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: dscf-shared-data
  namespace: %[1]s
spec:
  accessModes:
    - ReadWriteMany
  storageClassName: %[2]s
  resources:
    requests:
      storage: 20Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: file-app
  namespace: %[1]s
spec:
  replicas: 1
  selector:
    matchLabels:
      app: file-app
  template:
    metadata:
      labels:
        app: file-app
    spec:
      securityContext:
        runAsUser: 0
      containers:
        - name: app
          image: `+busyboxTestImage+`
          command:
            - /bin/sh
            - -c
            - "sleep infinity"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: dscf-shared-data
`, sourceNS, workloadFileSC)

	assertProtectableNamespace(t, sourceNS)
	applyManifestWithRetry(t, kubeconfig, workloadManifest, fmt.Sprintf("seed VPC File workload in %s", sourceNS), 15, 10*time.Second)
	defer func() {
		_ = kubectlCmd(kubeconfig, "delete", "namespace", restoredNS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", sourceNS, "--ignore-not-found", "--wait=false").Run()
	}()

	rolloutOut, err := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", sourceNS, "rollout", "status", "deployment/file-app", "--timeout=360s")
	if err != nil {
		dumpNamespaceDiagnostics(t, kubeconfig, sourceNS)
	}
	require.NoError(t, err, "Source file-app deployment did not become ready in %s: %s", sourceNS, string(rolloutOut))
	seedPodFile(t, kubeconfig, sourceNS, "file-app", "app", "/data/marker.txt", markerValue)

	options := newDASchematicOptions(t, "fc-dscf", dscfRegion, false, true)

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		if v.Name == "source_brs_connection_name" {
			vars[i].Value = fmt.Sprintf("%s-dscf-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{Name: "source_dsc_storage_class", Value: dscFileSC, DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "dsc_helm_timeout", Value: "1200", DataType: "number"},
		testschematic.TestSchematicTerraformVar{
			Name:     "protection_groups",
			DataType: "list(object)",
			Value: []map[string]interface{}{
				{
					"name":                  fmt.Sprintf("%s-dscf-pg", prefix),
					"policy_name":           fmt.Sprintf("%s-test-policy", prefix),
					"leverage_csi_snapshot": true,
					"delete_snapshots":      true,
					"objects": []map[string]interface{}{
						{"name": sourceNS},
					},
				},
			},
		},
		testschematic.TestSchematicTerraformVar{Name: "deployment_mode", Value: "full_backup_recovery", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_type", Value: "same-cluster", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_namespace_prefix", Value: "restored-", DataType: "string"},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(_ *testschematic.TestSchematicOptions) error {
		if err := verifyDSCPVCAndPod(t, kubeconfig, "ibm-brs-data-source-connector", dscFileSC, "vpc.file.csi.ibm.io"); err != nil {
			return err
		}
		pvcPhase, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "pvc", "dscf-shared-data", "-o", "jsonpath={.status.phase}").CombinedOutput()
		if err != nil || strings.TrimSpace(string(pvcPhase)) != "Bound" {
			return fmt.Errorf("expected restored PVC dscf-shared-data in %s to be Bound, got %q (err=%v)", restoredNS, string(pvcPhase), err)
		}
		if out, err := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", restoredNS, "rollout", "status", "deployment/file-app", "--timeout=360s"); err != nil { // #nosec G204
			dumpNamespaceDiagnostics(t, kubeconfig, restoredNS)
			return fmt.Errorf("restored file-app deployment did not become ready in %s: %w (%s)", restoredNS, err, string(out))
		}
		dataOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "exec", "deployment/file-app", "--", "cat", "/data/marker.txt").CombinedOutput()
		if err != nil || !strings.Contains(string(dataOut), markerValue) {
			return fmt.Errorf("expected restored marker %q in %s, got %q (err=%v)", markerValue, restoredNS, string(dataOut), err)
		}
		return nil
	})
	options.PreDestroyHook = func(_ *testschematic.TestSchematicOptions) error {
		if t.Failed() {
			dumpDSCDiagnostics(t, kubeconfig, "ibm-brs-data-source-connector")
		}
		return nil
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableDSCOnODFStorage provisions a 3-zone bx2.16x64 ROKS
// cluster with OpenShift Data Foundation (ODF), installs the DSC on
// ocs-storagecluster-ceph-rbd, and verifies end-to-end backup & same-cluster
// restore of both Ceph RBD (RWO) and CephFS (RWX) workloads (COV-33).
func TestRunFullyConfigurableDSCOnODFStorage(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("ocp-odf-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources", map[string]interface{}{
		"multi_zone":       true,
		"worker_flavor":    "bx2.16x64",
		"workers_per_zone": 2,
		"enable_odf":       true,
	})
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	kubeconfig := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "kubeconfig_file_path")
	clusterRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")

	const odfRBDSC = "ocs-storagecluster-ceph-rbd"
	const odfCephFSSC = "ocs-storagecluster-cephfs"
	const rbdMarker = "cov-33-odf-rbd-intact"
	const cephfsMarker = "cov-33-odf-cephfs-intact"
	sourceNS := fmt.Sprintf("%s-odf-ns", prefix)
	restoredNS := fmt.Sprintf("restored-%s", sourceNS)

	odfManifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: rbd-data
  namespace: %[1]s
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: %[2]s
  resources:
    requests:
      storage: 5Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: odf-rbd-app
  namespace: %[1]s
spec:
  replicas: 1
  selector:
    matchLabels:
      app: odf-rbd-app
  template:
    metadata:
      labels:
        app: odf-rbd-app
    spec:
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: `+busyboxTestImage+`
          command:
            - /bin/sh
            - -c
            - "sleep infinity"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: rbd-data
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: cephfs-data
  namespace: %[1]s
spec:
  accessModes:
    - ReadWriteMany
  storageClassName: %[3]s
  resources:
    requests:
      storage: 5Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: odf-cephfs-app
  namespace: %[1]s
spec:
  replicas: 2
  selector:
    matchLabels:
      app: odf-cephfs-app
  template:
    metadata:
      labels:
        app: odf-cephfs-app
    spec:
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: `+busyboxTestImage+`
          command:
            - /bin/sh
            - -c
            - "sleep infinity"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: shared
              mountPath: /shared
      volumes:
        - name: shared
          persistentVolumeClaim:
            claimName: cephfs-data
`, sourceNS, odfRBDSC, odfCephFSSC)

	assertProtectableNamespace(t, sourceNS)
	applyManifestWithRetry(t, kubeconfig, odfManifest, fmt.Sprintf("seed ODF RBD and CephFS workloads in %s", sourceNS), 15, 10*time.Second)
	defer func() {
		_ = kubectlCmd(kubeconfig, "delete", "namespace", restoredNS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", sourceNS, "--ignore-not-found", "--wait=false").Run()
	}()

	for _, deploy := range []string{"odf-rbd-app", "odf-cephfs-app"} {
		out, err := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", sourceNS, "rollout", "status", "deployment/"+deploy, "--timeout=360s")
		if err != nil {
			dumpNamespaceDiagnostics(t, kubeconfig, sourceNS)
		}
		require.NoError(t, err, "Source %s deployment did not become ready in %s: %s", deploy, sourceNS, string(out))
	}
	seedPodFile(t, kubeconfig, sourceNS, "odf-rbd-app", "app", "/data/rbd.txt", rbdMarker)
	seedPodFile(t, kubeconfig, sourceNS, "odf-cephfs-app", "app", "/shared/cephfs.txt", cephfsMarker)

	options := newDASchematicOptions(t, "fc-odf", clusterRegion, false, false)

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		if v.Name == "source_brs_connection_name" {
			vars[i].Value = fmt.Sprintf("%s-odf-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{Name: "source_dsc_storage_class", Value: odfRBDSC, DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "source_create_dsc_worker_pool", Value: "false", DataType: "bool"},
		testschematic.TestSchematicTerraformVar{Name: "dsc_helm_timeout", Value: "1200", DataType: "number"},
		testschematic.TestSchematicTerraformVar{
			Name:     "protection_groups",
			DataType: "list(object)",
			Value: []map[string]interface{}{
				{
					"name":                  fmt.Sprintf("%s-odf-pg", prefix),
					"policy_name":           fmt.Sprintf("%s-test-policy", prefix),
					"leverage_csi_snapshot": true,
					"delete_snapshots":      true,
					"objects": []map[string]interface{}{
						{"name": sourceNS},
					},
				},
			},
		},
		testschematic.TestSchematicTerraformVar{Name: "deployment_mode", Value: "full_backup_recovery", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_type", Value: "same-cluster", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_namespace_prefix", Value: "restored-", DataType: "string"},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(_ *testschematic.TestSchematicOptions) error {
		if err := verifyDSCPVCAndPod(t, kubeconfig, "ibm-brs-data-source-connector", odfRBDSC, "openshift-storage.rbd.csi.ceph.com"); err != nil {
			return err
		}

		pvcChecks := []struct {
			name       string
			accessMode string
			sc         string
		}{
			{name: "rbd-data", accessMode: "ReadWriteOnce", sc: odfRBDSC},
			{name: "cephfs-data", accessMode: "ReadWriteMany", sc: odfCephFSSC},
		}
		for _, c := range pvcChecks {
			phaseOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "pvc", c.name, "-o", "jsonpath={.status.phase}").CombinedOutput()
			if err != nil || strings.TrimSpace(string(phaseOut)) != "Bound" {
				return fmt.Errorf("expected restored PVC %s in %s to be Bound, got %q (err=%v)", c.name, restoredNS, string(phaseOut), err)
			}
			amOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "pvc", c.name, "-o", "jsonpath={.spec.accessModes[0]}").CombinedOutput()
			if err != nil || strings.TrimSpace(string(amOut)) != c.accessMode {
				return fmt.Errorf("expected restored PVC %s accessMode %s in %s, got %q (err=%v)", c.name, c.accessMode, restoredNS, string(amOut), err)
			}
			scOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "pvc", c.name, "-o", "jsonpath={.spec.storageClassName}").CombinedOutput()
			if err != nil || strings.TrimSpace(string(scOut)) != c.sc {
				return fmt.Errorf("expected restored PVC %s storageClassName %s in %s, got %q (err=%v)", c.name, c.sc, restoredNS, string(scOut), err)
			}
		}

		for _, deploy := range []string{"odf-rbd-app", "odf-cephfs-app"} {
			if out, err := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", restoredNS, "rollout", "status", "deployment/"+deploy, "--timeout=360s"); err != nil { // #nosec G204
				dumpNamespaceDiagnostics(t, kubeconfig, restoredNS)
				return fmt.Errorf("restored %s deployment did not become ready in %s: %w (%s)", deploy, restoredNS, err, string(out))
			}
		}

		rbdOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "exec", "deployment/odf-rbd-app", "--", "cat", "/data/rbd.txt").CombinedOutput()
		if err != nil || !strings.Contains(string(rbdOut), rbdMarker) {
			return fmt.Errorf("expected restored RBD marker %q in %s, got %q (err=%v)", rbdMarker, restoredNS, string(rbdOut), err)
		}
		cephfsOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "exec", "deployment/odf-cephfs-app", "--", "cat", "/shared/cephfs.txt").CombinedOutput()
		if err != nil || !strings.Contains(string(cephfsOut), cephfsMarker) {
			return fmt.Errorf("expected restored CephFS marker %q in %s, got %q (err=%v)", cephfsMarker, restoredNS, string(cephfsOut), err)
		}
		return nil
	})
	options.PreDestroyHook = func(_ *testschematic.TestSchematicOptions) error {
		if t.Failed() {
			dumpDSCDiagnostics(t, kubeconfig, "ibm-brs-data-source-connector")
		}
		return nil
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableIKSDSCFileAndBlock exercises IKS as the source
// cluster with vpc-file-csi-driver 2.0 enabled, installs the DSC on the
// uid/gid=1000 VPC Regional File StorageClass, and verifies backup &
// same-cluster restore of both VPC Block (RWO) and VPC File (RWX) workloads (COV-34).
func TestRunFullyConfigurableIKSDSCFileAndBlock(t *testing.T) {
	t.Parallel()

	prefix := fmt.Sprintf("iks-dscf-%s", strings.ToLower(random.UniqueID()))
	iksRegion := rfsValidRegions[common.CryptoIntn(len(rfsValidRegions))]
	existingTerraformOptions := setupTerraform(t, prefix, "./resources", map[string]interface{}{
		"region":              iksRegion,
		"use_iks":             true,
		"enable_vpc_file_csi": true,
	})
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	kubeconfig := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "kubeconfig_file_path")

	const dscFileSC = "ibmc-vpc-file-regional-max-bandwidth-sds-uid1000"
	const blockSC = "ibmc-vpc-block-metro-5iops-tier"
	const blockMarker = "cov-34-iks-block-intact"
	const fileMarker = "cov-34-iks-file-intact"
	sourceNS := fmt.Sprintf("%s-iks-ns", prefix)
	restoredNS := fmt.Sprintf("restored-%s", sourceNS)

	// Prefer fast-provisioning zoned VPC File (dp2) SCs for the workload PVC so
	// Velero's temporary restore pod does not exceed BRS's ~9.5m timeout while
	// still validating vpc.file.csi.ibm.io RWX backup/restore with the rfs DSC.
	scOut, err := kubectlCmd(kubeconfig, "get", "storageclass", "-o", "jsonpath={.items[*].metadata.name}").CombinedOutput()
	require.NoError(t, err, "Failed to list storage classes: %s", string(scOut))
	installedSCs := map[string]bool{}
	for _, sc := range strings.Fields(string(scOut)) {
		installedSCs[sc] = true
	}
	var workloadFileSC string
	for _, candidate := range []string{
		"ibmc-vpc-file-500-iops",
		"ibmc-vpc-file-1000-iops",
		"ibmc-vpc-file-dp2",
		"ibmc-vpc-file-min-iops",
		"ibmc-vpc-file-regional-max-bandwidth-sds",
	} {
		if installedSCs[candidate] {
			workloadFileSC = candidate
			break
		}
	}
	require.NotEmpty(t, workloadFileSC, "Expected a VPC File CSI RWX storage class when enable_vpc_file_csi = true (installed: %s)", string(scOut))
	t.Logf("Using workload VPC File storage class: %s", workloadFileSC)

	scManifest := fmt.Sprintf(`apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: %[1]s
provisioner: vpc.file.csi.ibm.io
reclaimPolicy: Delete
allowVolumeExpansion: true
volumeBindingMode: WaitForFirstConsumer
parameters:
  profile: rfs
  encrypted: "false"
  uid: "1000"
  gid: "1000"
`, dscFileSC)

	applyManifestWithRetry(t, kubeconfig, scManifest, fmt.Sprintf("create DSC VPC File StorageClass %s", dscFileSC), 15, 10*time.Second)
	defer func() {
		_ = kubectlCmd(kubeconfig, "delete", "storageclass", dscFileSC, "--ignore-not-found", "--wait=false").Run()
	}()

	workloadManifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: iks-block-data
  namespace: %[1]s
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: %[2]s
  resources:
    requests:
      storage: 10Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: iks-block-app
  namespace: %[1]s
spec:
  replicas: 1
  selector:
    matchLabels:
      app: iks-block-app
  template:
    metadata:
      labels:
        app: iks-block-app
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        fsGroup: 1000
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: `+busyboxTestImage+`
          command:
            - /bin/sh
            - -c
            - "sleep infinity"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: iks-block-data
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: iks-file-data
  namespace: %[1]s
spec:
  accessModes:
    - ReadWriteMany
  storageClassName: %[3]s
  resources:
    requests:
      storage: 20Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: iks-file-app
  namespace: %[1]s
spec:
  replicas: 1
  selector:
    matchLabels:
      app: iks-file-app
  template:
    metadata:
      labels:
        app: iks-file-app
    spec:
      securityContext:
        runAsUser: 0
      containers:
        - name: app
          image: `+busyboxTestImage+`
          command:
            - /bin/sh
            - -c
            - "sleep infinity"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: shared
              mountPath: /shared
      volumes:
        - name: shared
          persistentVolumeClaim:
            claimName: iks-file-data
`, sourceNS, blockSC, workloadFileSC)

	assertProtectableNamespace(t, sourceNS)
	applyManifestWithRetry(t, kubeconfig, workloadManifest, fmt.Sprintf("seed IKS block and file workloads in %s", sourceNS), 15, 10*time.Second)
	defer func() {
		_ = kubectlCmd(kubeconfig, "delete", "namespace", restoredNS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", sourceNS, "--ignore-not-found", "--wait=false").Run()
	}()

	for _, deploy := range []string{"iks-block-app", "iks-file-app"} {
		out, err := kubectlRunWithTimeout(11*time.Minute, kubeconfig, "-n", sourceNS, "rollout", "status", "deployment/"+deploy, "--timeout=600s")
		if err != nil {
			dumpNamespaceDiagnostics(t, kubeconfig, sourceNS)
		}
		require.NoError(t, err, "Source %s deployment did not become ready in %s: %s", deploy, sourceNS, string(out))
	}

	// Write marker files out-of-band via kubectl exec after rollout (instead of container
	// startup commands) so an empty restored PVC cannot falsely pass by re-creating them.
	seedPodFile(t, kubeconfig, sourceNS, "iks-block-app", "app", "/data/block.txt", blockMarker)
	seedPodFile(t, kubeconfig, sourceNS, "iks-file-app", "app", "/shared/file.txt", fileMarker)

	options := newDASchematicOptions(t, "fc-iksdsc", iksRegion, false, true)

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		switch v.Name {
		case "source_kube_type":
			vars[i].Value = "kubernetes"
		case "source_connection_env_type":
			vars[i].Value = "kIksVpc"
		case "source_brs_connection_name":
			vars[i].Value = fmt.Sprintf("%s-iks-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{Name: "source_dsc_storage_class", Value: dscFileSC, DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "dsc_helm_timeout", Value: "1200", DataType: "number"},
		testschematic.TestSchematicTerraformVar{
			Name:     "protection_groups",
			DataType: "list(object)",
			Value: []map[string]interface{}{
				{
					"name":                  fmt.Sprintf("%s-iks-pg", prefix),
					"policy_name":           fmt.Sprintf("%s-test-policy", prefix),
					"leverage_csi_snapshot": true,
					"delete_snapshots":      true,
					"objects": []map[string]interface{}{
						{"name": sourceNS},
					},
				},
			},
		},
		testschematic.TestSchematicTerraformVar{Name: "deployment_mode", Value: "full_backup_recovery", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_type", Value: "same-cluster", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_namespace_prefix", Value: "restored-", DataType: "string"},
	)
	options.TerraformVars = vars

	options.PostApplyHook = failOnHookErr(t, func(_ *testschematic.TestSchematicOptions) error {
		if err := verifyDSCPVCAndPod(t, kubeconfig, "ibm-brs-data-source-connector", dscFileSC, "vpc.file.csi.ibm.io"); err != nil {
			return err
		}
		for _, pvc := range []string{"iks-block-data", "iks-file-data"} {
			phaseOut, err := kubectlCmd(kubeconfig, "-n", restoredNS, "get", "pvc", pvc, "-o", "jsonpath={.status.phase}").CombinedOutput()
			if err != nil || strings.TrimSpace(string(phaseOut)) != "Bound" {
				return fmt.Errorf("expected restored PVC %s in %s to be Bound, got %q (err=%v)", pvc, restoredNS, string(phaseOut), err)
			}
		}
		for _, deploy := range []string{"iks-block-app", "iks-file-app"} {
			if out, err := kubectlRunWithTimeout(11*time.Minute, kubeconfig, "-n", restoredNS, "rollout", "status", "deployment/"+deploy, "--timeout=600s"); err != nil { // #nosec G204
				dumpNamespaceDiagnostics(t, kubeconfig, restoredNS)
				return fmt.Errorf("restored %s deployment did not become ready in %s: %w (%s)", deploy, restoredNS, err, string(out))
			}
			if out, err := kubectlRunWithTimeout(11*time.Minute, kubeconfig, "-n", restoredNS, "wait", "--for=condition=Ready", "pod", "-l", "app="+deploy, "--timeout=600s"); err != nil { // #nosec G204
				dumpNamespaceDiagnostics(t, kubeconfig, restoredNS)
				return fmt.Errorf("restored %s pod did not become Ready in %s: %w (%s)", deploy, restoredNS, err, string(out))
			}
		}
		execWithRetry := func(deploy, filePath, expectedMarker string) error {
			var lastOut []byte
			var lastErr error
			for attempt := 1; attempt <= 6; attempt++ {
				lastOut, lastErr = kubectlCmd(kubeconfig, "-n", restoredNS, "exec", "deployment/"+deploy, "-c", "app", "--", "cat", filePath).CombinedOutput()
				if lastErr == nil && strings.Contains(string(lastOut), expectedMarker) {
					return nil
				}
				if attempt < 6 {
					time.Sleep(10 * time.Second)
				}
			}
			dumpNamespaceDiagnostics(t, kubeconfig, restoredNS)
			return fmt.Errorf("expected restored marker %q at %s in %s/%s, got %q (err=%v)", expectedMarker, filePath, restoredNS, deploy, string(lastOut), lastErr)
		}
		if err := execWithRetry("iks-block-app", "/data/block.txt", blockMarker); err != nil {
			return err
		}
		if err := execWithRetry("iks-file-app", "/shared/file.txt", fileMarker); err != nil {
			return err
		}
		return nil
	})
	options.PreDestroyHook = func(_ *testschematic.TestSchematicOptions) error {
		if t.Failed() {
			dumpDSCDiagnostics(t, kubeconfig, "ibm-brs-data-source-connector")
		}
		return nil
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunRootRestoreHooks exercises v2.12.0 pre_recovery_hooks (with
// volume_mounts) and post_recovery_hooks end-to-end via the root module's
// var.recoveries against a live ROKS cluster and BRS 7.3.13 API (COV-31 E2E).
func TestRunRootRestoreHooks(t *testing.T) {
	t.Parallel()

	apiKey := os.Getenv("TF_VAR_ibmcloud_api_key")
	require.NotEmpty(t, apiKey, "TF_VAR_ibmcloud_api_key must be set")

	prefix := fmt.Sprintf("ocp-rhk-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	clusterCRN := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_crn")
	rgID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "cluster_resource_group_id")
	region := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	kubeconfig := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "kubeconfig_file_path")

	sourceNS := fmt.Sprintf("%s-rh-ns", prefix)
	restoredNS := fmt.Sprintf("restored-%s", sourceNS)
	const baseMarker = "cov-31-base-data"
	const preHookMarker = "cov-31-pre-hook-ok"
	const postHookMarker = "cov-31-post-hook-ok"

	rhManifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: hook-data
  namespace: %[1]s
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: ibmc-vpc-block-metro-5iops-tier
  resources:
    requests:
      storage: 10Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: hook-app
  namespace: %[1]s
spec:
  replicas: 1
  selector:
    matchLabels:
      app: hook-app
  template:
    metadata:
      labels:
        app: hook-app
    spec:
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: `+busyboxTestImage+`
          command:
            - /bin/sh
            - -c
            - "sleep infinity"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: hook-data
`, sourceNS)

	assertProtectableNamespace(t, sourceNS)
	applyManifestWithRetry(t, kubeconfig, rhManifest, fmt.Sprintf("seed restore_hooks workload in %s", sourceNS), 15, 10*time.Second)
	defer func() {
		_ = kubectlCmd(kubeconfig, "delete", "namespace", restoredNS, "--ignore-not-found", "--wait=false").Run()
		_ = kubectlCmd(kubeconfig, "delete", "namespace", sourceNS, "--ignore-not-found", "--wait=false").Run()
	}()
	rolloutOut, err := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", sourceNS, "rollout", "status", "deployment/hook-app", "--timeout=360s")
	if err != nil {
		dumpNamespaceDiagnostics(t, kubeconfig, sourceNS)
	}
	require.NoError(t, err, "Source hook-app deployment did not become ready in %s: %s", sourceNS, string(rolloutOut))

	// Write base.txt out-of-band after rollout so an empty restored PVC cannot re-create it on boot.
	seedPodFile(t, kubeconfig, sourceNS, "hook-app", "app", "/data/base.txt", baseMarker)

	tempRepoDir, err := files.CopyTerraformFolderToTemp("..", prefix)
	require.NoError(t, err, "Failed to copy repository to temp folder")
	defer cleanupTempDirUnlessKeepOnFail(t, tempRepoDir)
	scriptsDir := filepath.Join(tempRepoDir, "scripts")
	harnessDir := filepath.Join(tempRepoDir, "tests", "fixtures", "restore-hooks")

	baseVars := map[string]interface{}{
		// ibmcloud_api_key is picked up automatically from TF_VAR_ibmcloud_api_key
		// so Terratest does not print the raw key in -var CLI logs.
		"region":                    region,
		"prefix":                    prefix,
		"cluster_id":                clusterID,
		"cluster_crn":               clusterCRN,
		"cluster_resource_group_id": rgID,
		"existing_brs_instance_crn": existing_brs_instance_crn,
		"source_ns":                 sourceNS,
		"recoveries":                []map[string]interface{}{},
	}

	recoveryName := fmt.Sprintf("%s-rh-restore", prefix)
	tfOpts := addTransientNetworkRetries(terraform.WithDefaultRetryableErrors(t, &terraform.Options{
		TerraformDir: harnessDir,
		Vars:         baseVars,
		Upgrade:      true,
	}))
	defer func() {
		if t.Failed() && common.DoNotDestroyOnFailure() {
			return
		}
		// BRS recovery audit records are immutable and reject DELETE; drop from state before destroy.
		if rmOut, rmErr := terraform.RunTerraformCommandContextE(t, context.Background(), tfOpts, "state", "rm", fmt.Sprintf("module.backup_recovery.ibm_backup_recovery.recover_snapshot[%q]", recoveryName)); rmErr != nil {
			t.Logf("Note: terraform state rm for recover_snapshot[%q] returned %v (output: %s)", recoveryName, rmErr, rmOut)
		}
		terraform.DestroyContext(t, context.Background(), tfOpts)
	}()

	// Phase 1 — Deploy backup_recovery with deployment_mode = "full_backup_recovery"
	// and recoveries = [] so Terraform itself triggers and completes Backup #1 once
	// (preventing a redundant Backup #2 when Phase 2 adds var.recoveries).
	terraform.InitAndApplyContext(t, context.Background(), tfOpts)

	brsURL := terraform.OutputContext(t, context.Background(), tfOpts, "brs_instance_url")
	brsTenant := terraform.OutputContext(t, context.Background(), tfOpts, "brs_tenant_id")
	brsGUID := terraform.OutputContext(t, context.Background(), tfOpts, "brs_instance_guid")
	pgIDs := terraform.OutputMapContext(t, context.Background(), tfOpts, "protection_group_ids")
	pgName := fmt.Sprintf("%s-rh-pg", prefix)
	pgID := pgIDs[pgName]
	require.NotEmpty(t, pgID, "Expected protection_group_ids[%q] to be populated", pgName)

	waitCmd := exec.Command(filepath.Join(scriptsDir, "wait_for_backup_run.sh"), brsURL, brsTenant, "public", brsGUID, pgID, "45", "30", "/tmp") // #nosec G204
	waitCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                                               // pragma: allowlist secret
	waitOut, waitStderr, err := runCommandCaptureStdout(waitCmd)
	require.NoError(t, err, "wait_for_backup_run.sh failed: %s (stderr: %s)", string(waitOut), waitStderr)

	var snapResult struct {
		SnapshotID string `json:"snapshot_id"`
	}
	require.NoError(t, json.Unmarshal(waitOut, &snapResult), "Failed to parse wait_for_backup_run.sh JSON: %s (stderr: %s)", string(waitOut), waitStderr)
	snapshotID := snapResult.SnapshotID
	require.NotEmpty(t, snapshotID, "Expected non-empty snapshot_id from wait_for_backup_run.sh")

	// Phase 2 — Re-apply with recover_namespace_params + pre/post restore_hooks.
	tfOpts.Vars["recoveries"] = []map[string]interface{}{
		{
			"name":                 recoveryName,
			"snapshot_environment": "kKubernetes",
			"kubernetes_params": map[string]interface{}{
				"recovery_action": "RecoverNamespaces",
				"objects": []map[string]interface{}{
					{"snapshot_id": snapshotID},
				},
				"recover_namespace_params": map[string]interface{}{
					"target_environment": "kKubernetes",
					"kubernetes_target_params": map[string]interface{}{
						"rename_recovered_namespaces_params": map[string]interface{}{
							"prefix": "restored-",
						},
						"objects": []map[string]interface{}{
							{
								"snapshot_id": snapshotID,
								"restore_hooks": []map[string]interface{}{
									{
										"name":                           "cov31-restore-hook",
										"post_hook_error_policy":         "kFail",
										"pre_recovery_hook_timeout_secs": 300,
										"label_selector": []map[string]interface{}{
											{"key": "app", "value": "hook-app"},
										},
										"pre_recovery_hooks": []map[string]interface{}{
											{
												"command":         fmt.Sprintf("/bin/sh -c 'echo %s > /data/pre-restore-hook.txt'", preHookMarker),
												"container_image": busyboxTestImage,
												"container_name":  "pre-hook-init",
												"volume_mounts": []map[string]interface{}{
													{"name": "data", "mount_path": "/data"},
												},
											},
										},
										"post_recovery_hooks": []map[string]interface{}{
											{
												// Verify pre-restore-hook.txt already exists before writing post-restore-hook.txt
												// so post_hook_error_policy=kFail enforces pre-hook -> post-hook ordering.
												"command":              fmt.Sprintf("/bin/sh -c 'test -f /data/pre-restore-hook.txt && echo %s > /data/post-restore-hook.txt'", postHookMarker),
												"command_timeout_secs": 120,
												"container_name":       "app",
												"wait_for_ready":       true,
												"wait_timeout_secs":    300,
											},
										},
									},
								},
							},
						},
					},
				},
			},
		},
	}

	terraform.ApplyContext(t, context.Background(), tfOpts)

	recoveryIDs := terraform.OutputMapContext(t, context.Background(), tfOpts, "recovery_ids")
	recoveryID := recoveryIDs[recoveryName]
	require.NotEmpty(t, recoveryID, "Expected recovery_ids[%q] to be populated", recoveryName)

	waitRecCmd := exec.Command(filepath.Join(scriptsDir, "wait_for_recovery_completion.sh"), brsURL, brsTenant, "public", brsGUID, recoveryID, "30", "30") // #nosec G204
	waitRecCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                                                      // pragma: allowlist secret
	waitRecOut, err := waitRecCmd.CombinedOutput()
	require.NoError(t, err, "wait_for_recovery_completion.sh failed: %s", string(waitRecOut))

	out, err := kubectlRunWithTimeout(7*time.Minute, kubeconfig, "-n", restoredNS, "rollout", "status", "deployment/hook-app", "--timeout=360s")
	if err != nil {
		dumpNamespaceDiagnostics(t, kubeconfig, restoredNS)
	}
	require.NoError(t, err, "Restored hook-app deployment did not become ready in %s: %s", restoredNS, string(out))

	for _, check := range []struct {
		path string
		want string
	}{
		{path: "/data/base.txt", want: baseMarker},
		{path: "/data/pre-restore-hook.txt", want: preHookMarker},
		{path: "/data/post-restore-hook.txt", want: postHookMarker},
	} {
		// -c app: the restored pod also has the pre-hook-init container, so without it kubectl
		// prints a "Defaulted container" line on stderr that CombinedOutput mixes into the file contents.
		gotBytes, readErr := kubectlCmd(kubeconfig, "-n", restoredNS, "exec", "deployment/hook-app", "-c", "app", "--", "cat", check.path).CombinedOutput()
		require.NoError(t, readErr, "Failed reading %s in restored pod (%s): %s", check.path, restoredNS, string(gotBytes))
		assert.Equal(t, check.want, strings.TrimSpace(string(gotBytes)), "Unexpected content in %s", check.path)
	}
}
