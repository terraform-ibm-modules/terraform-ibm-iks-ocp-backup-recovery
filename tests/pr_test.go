// Tests in this file are run in the PR pipeline and the continuous testing pipeline
package test

import (
	"context"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gruntwork-io/terratest/modules/files"
	"github.com/gruntwork-io/terratest/modules/logger"
	"github.com/gruntwork-io/terratest/modules/random"
	"github.com/gruntwork-io/terratest/modules/terraform"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/terraform-ibm-modules/ibmcloud-terratest-wrapper/common"
	"github.com/terraform-ibm-modules/ibmcloud-terratest-wrapper/testhelper"
	"github.com/terraform-ibm-modules/ibmcloud-terratest-wrapper/testschematic"
)

const resourceGroup = "E2E Test"
const defaultExistingBRSInstanceCRN = "crn:v1:bluemix:public:backup-recovery:au-syd:a/0f628e88c6594675bbefa097a63b9293:e0c89382-56e2-453f-906e-a2b91a60f19a::"

// existing_brs_instance_crn defaults to the shared au-syd E2E BRS instance and
// can be overridden via EXISTING_BRS_INSTANCE_CRN or TF_VAR_existing_brs_instance_crn
// when running the test suite in another IBM Cloud account.
var existing_brs_instance_crn = func() string {
	for _, envKey := range []string{"EXISTING_BRS_INSTANCE_CRN", "TF_VAR_existing_brs_instance_crn"} {
		if v := strings.TrimSpace(os.Getenv(envKey)); v != "" {
			return v
		}
	}
	return defaultExistingBRSInstanceCRN
}()

const fullyConfigurableTerraformDir = "solutions/fully-configurable"
const iksExampleDir = "examples/kubernetes"
const ocpExampleDir = "examples/openshift"
const crossClusterExampleDir = "examples/backup-recovery-cross-cluster"
const vpeExampleDir = "examples/backup-recovery-with-vpe"

var excludeDirs = []string{".terraform", ".docs", ".github", ".git", ".idea", "common-dev-assets", "examples", "tests", "reference-architectures"}

var includeFiletypes = []string{".tf", ".yaml", ".py", ".tpl", ".md", ".sh"}

// Current supported regions — keep this list >= number of parallel tests (9)
// to minimise same-region collisions, which slow down IKS cluster provisioning
// and can push total wall-clock time over the GitHub Actions job limit.
// Note: ca-mon is excluded because eu-de Schematics runners consistently time
// out reaching ca-mon.private.iaas.cloud.ibm.com:443.
var validRegions = []string{
	"eu-de",
	"br-sao",
	"jp-osa",
	"us-east",
	"us-south",
	"eu-gb",
	"ca-tor",
	"au-syd",
	"jp-tok",
	"eu-es",
}

type tarIncludePatterns struct {
	excludeDirs []string

	includeFiletypes []string

	includeDirs []string
}

func getTarIncludePatternsRecursively(dir string, dirsToExclude []string, fileTypesToInclude []string) ([]string, error) {
	r := tarIncludePatterns{dirsToExclude, fileTypesToInclude, nil}
	err := filepath.WalkDir(dir, func(path string, entry fs.DirEntry, err error) error {
		return walk(&r, path, entry, err)
	})
	if err != nil {
		fmt.Println("error")
		return r.includeDirs, err
	}
	return r.includeDirs, nil
}

func walk(r *tarIncludePatterns, s string, d fs.DirEntry, err error) error {
	if err != nil {
		return err
	}
	if d.IsDir() {
		for _, excludeDir := range r.excludeDirs {
			if strings.Contains(s, excludeDir) {
				return nil
			}
		}
		if s == ".." {
			r.includeDirs = append(r.includeDirs, "*.tf")
			return nil
		}
		for _, includeFiletype := range r.includeFiletypes {
			r.includeDirs = append(r.includeDirs, strings.ReplaceAll(s+"/*"+includeFiletype, "../", ""))
		}
	}
	return nil
}

// TestMain sets up shared services before running tests.
func TestMain(m *testing.M) {
	os.Exit(m.Run())
}

type clusterAddonWaitOptions struct {
	EnableVPCFileCSI bool
	EnableODF        bool
}

// waitForClusterAddonsReady verifies storage addon data-plane readiness after
// cluster creation and ibm_container_addons complete (IBM Cloud's addon API can
// report Ready before CSI controllers, node DaemonSets, StorageClasses, admission
// webhooks, or ODF StorageCluster finish reconciling).
// Mirrors scripts/cluster-post-config/validate-cluster-addons.sh in iks-roks-e2e.
func waitForClusterAddonsReady(t *testing.T, kubeconfig string, opts clusterAddonWaitOptions) error {
	t.Helper()

	if _, err := exec.LookPath("kubectl"); err != nil {
		if opts.EnableVPCFileCSI || opts.EnableODF {
			return fmt.Errorf("kubectl is required to validate VPC File CSI / ODF addon readiness: %w", err)
		}
		t.Logf("Skipping post-addon data-plane readiness check: kubectl not found in PATH")
		return nil
	}

	kubectl := func(args ...string) (string, error) {
		fullArgs := append([]string{"--kubeconfig", kubeconfig}, args...)
		out, err := exec.CommandContext(context.Background(), "kubectl", fullArgs...).CombinedOutput() // #nosec G204
		return strings.TrimSpace(string(out)), err
	}

	checkDeploymentReady := func(ns, name string) (bool, string) {
		out, err := kubectl("-n", ns, "get", "deployment", name, "-o", "jsonpath={.status.readyReplicas}")
		if err != nil {
			return false, fmt.Sprintf("deployment %s/%s not found: %s", ns, name, out)
		}
		ready, parseErr := strconv.Atoi(strings.TrimSpace(out))
		if parseErr != nil || ready < 1 {
			return false, fmt.Sprintf("deployment %s/%s readyReplicas=%q", ns, name, out)
		}
		return true, fmt.Sprintf("deployment %s/%s readyReplicas=%d", ns, name, ready)
	}

	checkDaemonSetReady := func(ns, name string) (bool, string) {
		out, err := kubectl("-n", ns, "get", "daemonset", name, "-o", "jsonpath={.status.currentNumberScheduled} {.status.numberReady}")
		if err != nil {
			return false, fmt.Sprintf("daemonset %s/%s not found: %s", ns, name, out)
		}
		fields := strings.Fields(out)
		if len(fields) != 2 {
			return false, fmt.Sprintf("daemonset %s/%s unexpected status %q", ns, name, out)
		}
		scheduled, err1 := strconv.Atoi(fields[0])
		ready, err2 := strconv.Atoi(fields[1])
		if err1 != nil || err2 != nil || scheduled < 1 || ready != scheduled {
			return false, fmt.Sprintf("daemonset %s/%s ready=%s scheduled=%s", ns, name, fields[1], fields[0])
		}
		return true, fmt.Sprintf("daemonset %s/%s ready=%d/%d", ns, name, ready, scheduled)
	}

	// 1. VPC Block CSI (always enabled in tests/resources).
	t.Log("Validating vpc-block-csi-driver data-plane readiness...")
	blockReady := false
	var lastBlockStatus string
	for attempt := 1; attempt <= 40; attempt++ {
		if out, err := kubectl("get", "csidriver", "vpc.block.csi.ibm.io"); err != nil {
			lastBlockStatus = fmt.Sprintf("csidriver vpc.block.csi.ibm.io missing: %s", out)
		} else if out, err := kubectl("get", "storageclass", "ibmc-vpc-block-10iops-tier", "ibmc-vpc-block-metro-5iops-tier"); err != nil {
			lastBlockStatus = fmt.Sprintf("required block storageclasses missing: %s", out)
		} else if ok, msg := checkDeploymentReady("kube-system", "ibm-vpc-block-csi-controller"); !ok {
			lastBlockStatus = msg
		} else if ok, msg := checkDaemonSetReady("kube-system", "ibm-vpc-block-csi-node"); !ok {
			lastBlockStatus = msg
		} else {
			t.Logf("vpc-block-csi-driver is ready (attempt %d/40)", attempt)
			blockReady = true
			break
		}
		t.Logf("Waiting for vpc-block-csi-driver (%d/40): %s", attempt, lastBlockStatus)
		time.Sleep(15 * time.Second)
	}
	if !blockReady {
		return fmt.Errorf("vpc-block-csi-driver did not become ready within 10m: %s", lastBlockStatus)
	}

	// 2. VPC File CSI (optional).
	if opts.EnableVPCFileCSI {
		t.Log("Validating vpc-file-csi-driver data-plane readiness...")
		fileReady := false
		var lastFileStatus string
		for attempt := 1; attempt <= 40; attempt++ {
			if out, err := kubectl("get", "csidriver", "vpc.file.csi.ibm.io"); err != nil {
				lastFileStatus = fmt.Sprintf("csidriver vpc.file.csi.ibm.io missing: %s", out)
			} else if ok, msg := checkDeploymentReady("kube-system", "ibm-vpc-file-csi-controller"); !ok {
				lastFileStatus = msg
			} else if ok, msg := checkDaemonSetReady("kube-system", "ibm-vpc-file-csi-node"); !ok {
				lastFileStatus = msg
			} else if out, err := kubectl("get", "storageclass", "-o", "jsonpath={.items[*].metadata.name}"); err != nil || !strings.Contains(out, "ibmc-vpc-file-") {
				lastFileStatus = fmt.Sprintf("ibmc-vpc-file-* storageclass not found yet (err=%v, out=%q)", err, out)
			} else {
				t.Logf("vpc-file-csi-driver is ready (attempt %d/40)", attempt)
				fileReady = true
				break
			}
			t.Logf("Waiting for vpc-file-csi-driver (%d/40): %s", attempt, lastFileStatus)
			time.Sleep(15 * time.Second)
		}
		if !fileReady {
			return fmt.Errorf("vpc-file-csi-driver did not become ready within 10m: %s", lastFileStatus)
		}

		// Known fresh-cluster issue: cached "'rfs' profile is not accessible" error in
		// ibm-vpc-file-csi-controller logs clears after a single rollout restart.
		logsOut, logsErr := kubectl("-n", "kube-system", "logs", "deployment/ibm-vpc-file-csi-controller", "--tail=100", "--all-containers=true")
		if logsErr == nil {
			lower := strings.ToLower(logsOut)
			if strings.Contains(lower, "rfs") && strings.Contains(lower, "not accessible") {
				t.Log("Detected cached 'rfs' profile error in ibm-vpc-file-csi-controller; issuing one-time rollout restart...")
				if out, err := kubectl("-n", "kube-system", "rollout", "restart", "deployment/ibm-vpc-file-csi-controller"); err != nil {
					return fmt.Errorf("failed to restart ibm-vpc-file-csi-controller: %s (%w)", out, err)
				}
				if out, err := kubectl("-n", "kube-system", "rollout", "status", "deployment/ibm-vpc-file-csi-controller", "--timeout=3m"); err != nil {
					return fmt.Errorf("ibm-vpc-file-csi-controller did not recover after restart: %s (%w)", out, err)
				}
			}
		}
	}

	// 3. OpenShift Data Foundation (optional, 3-zone ROKS).
	// Aligned with iks-roks-e2e validate-cluster-addons.sh: gate on ODF StorageClasses,
	// StorageCluster phase == Ready, and running Ceph MON/OSD pods. Log odf-operator
	// CSV phase as informational rather than blocking (some ODF installs do not surface
	// an odf-operator CSV name matching that substring in openshift-storage).
	if opts.EnableODF {
		t.Log("Validating openshift-data-foundation data-plane readiness (up to 40m)...")
		odfReady := false
		var lastODFStatus string
		for attempt := 1; attempt <= 80; attempt++ {
			csvOut, _ := kubectl("-n", "openshift-storage", "get", "csv", "-o", "jsonpath={range .items[*]}{.metadata.name}={.status.phase}{\"\\n\"}{end}")
			csvInfo := strings.TrimSpace(strings.ReplaceAll(csvOut, "\n", ", "))
			if csvInfo == "" {
				csvInfo = "<none>"
			}
			if scOut, scErr := kubectl("get", "storageclass", "ocs-storagecluster-ceph-rbd", "ocs-storagecluster-cephfs"); scErr != nil {
				lastODFStatus = fmt.Sprintf("ODF storageclasses missing: %s (csv=%s)", scOut, csvInfo)
			} else if phaseOut, phaseErr := kubectl("-n", "openshift-storage", "get", "storagecluster", "ocs-storagecluster", "-o", "jsonpath={.status.phase}"); phaseErr != nil || strings.TrimSpace(phaseOut) != "Ready" {
				lastODFStatus = fmt.Sprintf("StorageCluster/ocs-storagecluster phase=%q (err=%v, csv=%s)", phaseOut, phaseErr, csvInfo)
			} else if monOut, monErr := kubectl("-n", "openshift-storage", "get", "pods", "-l", "app=rook-ceph-mon", "--field-selector=status.phase=Running", "-o", "name"); monErr != nil || strings.TrimSpace(monOut) == "" {
				lastODFStatus = fmt.Sprintf("no Running rook-ceph-mon pods yet (err=%v, csv=%s)", monErr, csvInfo)
			} else if osdOut, osdErr := kubectl("-n", "openshift-storage", "get", "pods", "-l", "app=rook-ceph-osd", "--field-selector=status.phase=Running", "-o", "name"); osdErr != nil || strings.TrimSpace(osdOut) == "" {
				lastODFStatus = fmt.Sprintf("no Running rook-ceph-osd pods yet (err=%v, csv=%s)", osdErr, csvInfo)
			} else {
				t.Logf("openshift-data-foundation is ready (attempt %d/80, csv=%s)", attempt, csvInfo)
				odfReady = true
				break
			}
			t.Logf("Waiting for openshift-data-foundation (%d/80): %s", attempt, lastODFStatus)
			time.Sleep(30 * time.Second)
		}
		if !odfReady {
			if diagOut, _ := kubectl("-n", "openshift-storage", "get", "storagecluster,csv,pods", "-o", "wide"); diagOut != "" {
				t.Logf("[diag] openshift-storage resources:\n%s", diagOut)
			}
			if scDiag, _ := kubectl("get", "sc"); scDiag != "" {
				t.Logf("[diag] cluster storageclasses:\n%s", scDiag)
			}
			return fmt.Errorf("openshift-data-foundation did not become ready within 40m: %s", lastODFStatus)
		}
	}

	return nil
}

// setupTerraformE provisions a temporary copy of realTerraformDir, applies it,
// and returns the options or an error without calling t.FailNow(), making it
// safe to invoke from child goroutines. Optional extraVars are merged into the
// base vars (prefix, region, resource_group) before the apply — use this when
// the target stack declares additional variables (e.g. existing_brs_instance_crn).
func setupTerraformE(t *testing.T, prefix, realTerraformDir string, extraVars ...map[string]interface{}) (*terraform.Options, error) {
	tempTerraformDir, err := files.CopyTerraformFolderToTemp(realTerraformDir, prefix)
	if err != nil {
		return nil, fmt.Errorf("failed to create temporary Terraform folder: %w", err)
	}

	region := validRegions[common.CryptoIntn(len(validRegions))]

	vars := map[string]interface{}{
		"prefix":         prefix,
		"region":         region,
		"resource_group": resourceGroup,
	}
	for _, extra := range extraVars {
		for k, v := range extra {
			vars[k] = v
		}
	}

	existingTerraformOptions := terraform.WithDefaultRetryableErrors(t, &terraform.Options{
		TerraformDir: tempTerraformDir,
		Vars:         vars,
		// Set Upgrade to true to ensure latest version of providers and modules are used by terratest.
		// This is the same as setting the -upgrade=true flag with terraform.
		Upgrade: true,
	})
	// Retry transient ROKS OAuth / cluster config endpoint timeouts that can occur
	// immediately after ibm_container_vpc_cluster finishes provisioning.
	existingTerraformOptions.RetryableTerraformErrors[".*Error downloading the cluster config.*i/o timeout.*"] = "Transient ROKS OAuth endpoint timeout after cluster creation"
	existingTerraformOptions.MaxRetries = 3
	existingTerraformOptions.TimeBetweenRetries = 30 * time.Second

	if _, err := terraform.InitContextE(t, context.Background(), existingTerraformOptions); err != nil {
		return nil, fmt.Errorf("terraform init failed for %s: %w", prefix, err)
	}
	if _, err := terraform.WorkspaceSelectOrNewContextE(t, context.Background(), existingTerraformOptions, prefix); err != nil {
		return nil, fmt.Errorf("terraform workspace select/new failed for %s: %w", prefix, err)
	}
	if _, err := terraform.InitAndApplyContextE(t, context.Background(), existingTerraformOptions); err != nil {
		// Clean up any partially provisioned cluster/VPC/COS before aborting,
		// since callers register defer cleanupTerraform only after setup returns.
		if !common.DoNotDestroyOnFailure() {
			if cleanErr := cleanupTerraformE(t, existingTerraformOptions, prefix); cleanErr != nil {
				logger.Log(t, fmt.Sprintf("WARNING: cleanup after apply failure for %s errored: %v", prefix, cleanErr))
			}
		} else {
			logger.Log(t, fmt.Sprintf("DO_NOT_DESTROY_ON_FAILURE is set — preserving partially provisioned resources for %s", prefix))
		}
		return nil, fmt.Errorf("init and apply of temp existing resource %s failed: %w", prefix, err)
	}

	// Validate storage addon data-plane readiness after cluster + ibm_container_addons complete.
	if filepath.Base(filepath.Clean(realTerraformDir)) == "resources" {
		enableFile, _ := vars["enable_vpc_file_csi"].(bool)
		enableODF, _ := vars["enable_odf"].(bool)
		kubeconfigPath, outErr := terraform.OutputContextE(t, context.Background(), existingTerraformOptions, "kubeconfig_file_path")
		if outErr != nil {
			if !common.DoNotDestroyOnFailure() {
				if cleanErr := cleanupTerraformE(t, existingTerraformOptions, prefix); cleanErr != nil {
					logger.Log(t, fmt.Sprintf("WARNING: cleanup after kubeconfig output failure for %s errored: %v", prefix, cleanErr))
				}
			}
			return nil, fmt.Errorf("failed reading kubeconfig_file_path output for %s: %w", prefix, outErr)
		}
		if waitErr := waitForClusterAddonsReady(t, kubeconfigPath, clusterAddonWaitOptions{
			EnableVPCFileCSI: enableFile,
			EnableODF:        enableODF,
		}); waitErr != nil {
			if !common.DoNotDestroyOnFailure() {
				if cleanErr := cleanupTerraformE(t, existingTerraformOptions, prefix); cleanErr != nil {
					logger.Log(t, fmt.Sprintf("WARNING: cleanup after addon readiness failure for %s errored: %v", prefix, cleanErr))
				}
			}
			return nil, fmt.Errorf("cluster addon data-plane readiness validation failed for %s: %w", prefix, waitErr)
		}
	}

	return existingTerraformOptions, nil
}

// setupTerraform provisions a temporary copy of realTerraformDir, applies it,
// and fails the test on error. Call only from the main test goroutine; use
// setupTerraformE inside child goroutines.
func setupTerraform(t *testing.T, prefix, realTerraformDir string, extraVars ...map[string]interface{}) *terraform.Options {
	opts, err := setupTerraformE(t, prefix, realTerraformDir, extraVars...)
	require.NoError(t, err, "setupTerraform failed for %s", prefix)
	return opts
}

// cleanupTerraformE destroys temporary prerequisite resources without calling
// t.FailNow(), making it safe to invoke from child goroutines and nil-safe.
func cleanupTerraformE(t *testing.T, options *terraform.Options, prefix string) error {
	if options == nil {
		return nil
	}
	if t.Failed() && common.DoNotDestroyOnFailure() {
		fmt.Println("Terratest failed. Debug the test and delete resources manually.")
		return nil
	}
	logger.Log(t, "START: Destroy (existing resources)")
	_, destroyErr := terraform.DestroyContextE(t, context.Background(), options)
	_, wsErr := terraform.WorkspaceDeleteContextE(t, context.Background(), options, prefix)
	logger.Log(t, "END: Destroy (existing resources)")
	if destroyErr != nil {
		return fmt.Errorf("terraform destroy failed for %s: %w", prefix, destroyErr)
	}
	if wsErr != nil {
		return fmt.Errorf("terraform workspace delete failed for %s: %w", prefix, wsErr)
	}
	return nil
}

func cleanupTerraform(t *testing.T, options *terraform.Options, prefix string) {
	assert.NoError(t, cleanupTerraformE(t, options, prefix), "cleanupTerraform failed for %s", prefix)
}

func getSchematicTerraformVars(t *testing.T, prefix string, options *testschematic.TestSchematicOptions, existingTerraformOptions *terraform.Options) []testschematic.TestSchematicTerraformVar {
	return []testschematic.TestSchematicTerraformVar{
		{Name: "ibmcloud_api_key", Value: options.RequiredEnvironmentVars["TF_VAR_ibmcloud_api_key"], DataType: "string", Secure: true},
		{Name: "source_cluster_id", Value: terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id"), DataType: "string"},
		{Name: "source_cluster_resource_group_id", Value: terraform.OutputContext(t, context.Background(), existingTerraformOptions, "cluster_resource_group_id"), DataType: "string"},
		{Name: "enable_auto_protect", Value: "false", DataType: "bool"},
		{Name: "existing_brs_instance_crn", Value: existing_brs_instance_crn, DataType: "string"},
		{Name: "source_brs_connection_name", Value: fmt.Sprintf("%s-conn", prefix), DataType: "string"},
		{Name: "brs_endpoint_type", Value: "public", DataType: "string"},
		{Name: "source_cluster_config_endpoint_type", Value: "private", DataType: "string"},
		{Name: "dsc_replicas", Value: "1", DataType: "number"},
		{Name: "source_brs_create_new_connection", Value: "true", DataType: "bool"},
		{Name: "region", Value: terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region"), DataType: "string"},
		{Name: "source_connection_env_type", Value: "kRoksVpc", DataType: "string"},
		{Name: "source_kube_type", Value: "openshift", DataType: "string"},
		{Name: "policies", Value: []map[string]interface{}{
			{
				"name":              fmt.Sprintf("%s-test-policy", prefix),
				"create_new_policy": true,
				"schedule": map[string]interface{}{
					"unit": "Hours",
					"hour_schedule": map[string]interface{}{
						"frequency": 6,
					},
				},
				"retention": map[string]interface{}{
					"duration": 4,
					"unit":     "Weeks",
				},
				"use_default_backup_target": true,
			},
		}, DataType: "list"},
	}
}

func TestRunFullyConfigurableInSchematics(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	// if error producing tar patterns (very unexpected) fail test immediately
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	// Provision resources first
	prefix := fmt.Sprintf("ocp-brs-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "ocp-fc",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

	options.TerraformVars = getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			// The DSC helm release re-updates on every plan because the BRS
			// registration token rotates by design and the chart version resolves
			// dynamically. This is expected, non-destructive churn.
			"module.protect_cluster.helm_release.data_source_connector",
			// wait_before_helm_destroy stores the kubeconfig path in input for its
			// destroy-time provisioner. That path differs between Schematics jobs
			// (each runs in a fresh temp dir), causing a side-effect-free in-place
			// update (no provisioner runs on update).
			"module.protect_cluster.terraform_data.wait_before_helm_destroy",
			// wait_for_dsc_node_ready stores the kubeconfig path in input.
			// That path differs between Schematics jobs (each runs in a fresh
			// temp dir), causing a side-effect-free in-place update.
			"module.protect_cluster.terraform_data.wait_for_dsc_node_ready[0]",
			// purge_stale_dsc_pvc has registration_token in triggers_replace.
			// The token rotates by design between Schematics jobs so the resource
			// shows as [update] (replace) on re-plan. The re-run is a no-op when a
			// live DSC pod is present (upgrade path guard). Side-effect-free churn.
			"module.protect_cluster.terraform_data.purge_stale_dsc_pvc",
			// dsc_immutable_values stores the kubeconfig path in input for its
			// destroy-time PVC cleanup provisioner. That path differs between
			// Schematics jobs, causing a side-effect-free in-place update.
			"module.protect_cluster.terraform_data.dsc_immutable_values",
			// check_existing_registration stores the kubeconfig path in input.
			// That path differs between Schematics jobs (each runs in a fresh
			// temp dir), causing a side-effect-free in-place update.
			"module.protect_cluster.terraform_data.check_existing_registration",
			// wait_for_source_discovery stores the kubeconfig path in input.
			// Same ephemeral-path churn pattern as the other terraform_data resources.
			"module.protect_cluster.terraform_data.wait_for_source_discovery",
		},
	}
	// TODO(provider-fix): re-enable these once ibm provider PR #6906 is merged+released.
	// Schematics runs "terraform refresh" (= apply -refresh-only) before every destroy.
	// TF_CLI_ARGS_apply=-refresh=false makes it a no-op, preventing CustomizeDiff on
	// ibm_backup_recovery_connection_registration_token from hard-erroring.
	// TF_CLI_ARGS_destroy=-refresh=false skips the inline pre-destroy refresh.
	// options.AddWorkspaceEnvVar("TF_CLI_ARGS_apply", "-refresh=false", false, false)
	// options.AddWorkspaceEnvVar("TF_CLI_ARGS_destroy", "-refresh=false", false, false)
	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// Upgrade Test does not require KMS encryption
func TestRunUpgradeFullyConfigurable(t *testing.T) {
	t.Parallel()

	// Avoid provisioning a 45-minute prerequisite ROKS cluster when the upgrade
	// test will be skipped (e.g. -short or a BREAKING CHANGE / SKIP UPGRADE TEST
	// commit message in the PR).
	if skip, err := testhelper.ShouldSkipUpgradeTest(t); err != nil {
		t.Logf("Warning: could not pre-check upgrade skip (%v); proceeding to RunSchematicUpgradeTest", err)
	} else if skip {
		t.Skip("Skipping upgrade test before provisioning prerequisite cluster (short mode or BREAKING CHANGE / SKIP UPGRADE TEST)")
	}

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	// if error producing tar patterns (very unexpected) fail test immediately
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	// Provision existing resources first
	prefix := fmt.Sprintf("ocp-existing-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-upg",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	// Override connection name to distinguish the upgrade test's connection from
	// the standard schematics test's connection when running in parallel.
	for i, v := range vars {
		if v.Name == "source_brs_connection_name" {
			vars[i].Value = fmt.Sprintf("%s-upgrade-conn", prefix)
		}
	}
	options.TerraformVars = vars

	options.IgnoreDestroys = testhelper.Exemptions{
		List: []string{
			"module.protect_cluster.time_rotating.token_rotation",
			"module.protect_cluster.ibm_backup_recovery_connection_registration_token.registration_token",
			"module.protect_cluster.terraform_data.cleanup_brs_agent_resources",
			"module.protect_cluster.module.backup_recovery_instance.ibm_backup_recovery_connection_registration_token.registration_token[0]",
			fmt.Sprintf(`module.protect_cluster.module.backup_recovery_instance.ibm_backup_recovery_protection_policy.protection_policy["%s-test-policy"]`, prefix),
			// wait_before_helm_destroy moved from triggers_replace to input, which
			// is a one-time structural change that forces a replace when upgrading
			// from the base version. Post-merge this becomes a plain in-place update
			// (covered by IgnoreUpdates below).
			"module.protect_cluster.terraform_data.wait_before_helm_destroy",
			// wait_for_source_discovery changed from time_sleep to terraform_data in
			// this PR. The old time_sleep resource exists in state from the base version
			// and must be exempted as a destroy.
			"module.protect_cluster.time_sleep.wait_for_source_discovery",
			// anyuid_scc_rolebinding was removed in this PR (over-permissive SCC
			// binding). The upgrade plan shows it as a destroy because it exists
			// in state from the base version but is no longer in the module.
			"module.protect_cluster.kubernetes_role_binding_v1.anyuid_scc_rolebinding[0]",
			// brs_source_deregistration_wait changed from time_sleep to terraform_data
			// in this PR. The old time_sleep exists in base-version state and will be
			// planned as a destroy.
			"module.protect_cluster.time_sleep.brs_source_deregistration_wait",
			// dsc_worker_pool_flavor default changed from bx2.4x16 → bxf.4x16 in this
			// PR. Because flavor is an immutable field on ibm_container_vpc_worker_pool,
			// the upgrade plan shows it as [delete, create]. The worker pool is
			// immediately recreated so this is a safe one-time replacement.
			"module.protect_cluster.ibm_container_vpc_worker_pool.data_source_connector[0]",
			// token_rotation_trigger is nested inside backup_recovery_instance submodule
			// as of backup-recovery v1.12.4. The triggers_replace.rotation timestamp
			// shifts on re-plan because rotation_hours was added in v1.12.4, changing
			// the computed next-rotation time. This is a one-time upgrade-plan artefact.
			"module.protect_cluster.module.backup_recovery_instance.terraform_data.token_rotation_trigger[0]",
			// purge_stale_dsc_pvc triggers_replace includes registration_token which is
			// unknown after apply and produces a different hash on every re-plan. The
			// resource is already in IgnoreUpdates but the upgrade plan shows it as
			// [delete create] rather than [update], so it must also be exempted here.
			"module.protect_cluster.terraform_data.purge_stale_dsc_pvc",
			// backup-recovery v2.0.0 disables token rotation by default
			// (token_rotation_hours = null), so the time_rotating resource is removed
			// on upgrade from main.
			"module.brs_instance.time_rotating.token_rotation[0]",
			// backup-recovery v1.13.0 switches token_rotation to rotation_hours=20 and
			// moves connectors_metadata discovery into module.brs_instance, causing
			// one-time replace diffs on the upgrade plan from main (v1.12.3).
			"module.brs_instance.terraform_data.token_rotation_trigger[0]",
			"module.brs_instance.ibm_backup_recovery_connection_registration_token.registration_token[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
		},
	}
	options.IgnoreAdds = testhelper.Exemptions{
		List: []string{
			"module.protect_cluster.module.backup_recovery_instance.ibm_backup_recovery_connection_registration_token.registration_token[0]",
			"module.protect_cluster.module.backup_recovery_instance.ibm_backup_recovery_data_source_connection.connection[0]",
			fmt.Sprintf(`module.protect_cluster.module.backup_recovery_instance.ibm_backup_recovery_protection_policy.protection_policy["%s-test-policy"]`, prefix),
			// wait_for_dsc_node_ready is a new resource added in this PR that
			// does not exist in the base version. The upgrade plan will show it
			// as an add, which is expected and harmless.
			"module.protect_cluster.terraform_data.wait_for_dsc_node_ready[0]",
			// wait_for_source_discovery changed from time_sleep to terraform_data.
			// The new terraform_data resource appears as an add on upgrade.
			"module.protect_cluster.terraform_data.wait_for_source_discovery",
			// brs_source_deregistration_wait changed from time_sleep to terraform_data.
			// The new terraform_data resource appears as an add on upgrade.
			"module.protect_cluster.terraform_data.brs_source_deregistration_wait",
			// check_existing_registration is a new resource added in this PR that
			// guards against double-registration. Does not exist in the base version.
			"module.protect_cluster.terraform_data.check_existing_registration",
			// source_vpc_block_csi_addon replaces the legacy full-addon source_cluster_addons
			// resource (which is safely dropped from state via a removed block without
			// uninstalling other cluster addons such as ODF or vpc-file-csi-driver).
			"ibm_container_addons.source_vpc_block_csi_addon[0]",
		},
	}
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			// The DSC helm release re-updates on every plan because the BRS
			// registration token rotates by design and the chart version resolves
			// dynamically. This is expected, non-destructive churn.
			"module.protect_cluster.helm_release.data_source_connector",
			// wait_before_helm_destroy stores the kubeconfig path in input for its
			// destroy-time provisioner. That path differs between Schematics jobs
			// (each runs in a fresh temp dir), causing a side-effect-free in-place
			// update (no provisioner runs on update).
			"module.protect_cluster.terraform_data.wait_before_helm_destroy",
			// wait_for_dsc_node_ready stores the kubeconfig path in input.
			// That path differs between Schematics jobs (each runs in a fresh
			// temp dir), causing a side-effect-free in-place update.
			"module.protect_cluster.terraform_data.wait_for_dsc_node_ready[0]",
			// source_registration is updated in-place on upgrade because the new
			// module version registers updated image versions against the same source.
			"module.protect_cluster.ibm_backup_recovery_source_registration.source_registration",
			// Provider binding changes from ibm → ibm.cluster for cluster-side managed
			// resources. This is a metadata-only in-place update introduced by the
			// dual-provider alias change in this PR; no resource is replaced.
			"module.protect_cluster.ibm_resource_tag.cluster_brs_tag[0]",
			"module.protect_cluster.ibm_container_vpc_worker_pool.data_source_connector[0]",
			// wait_for_dsc_stabilization create_duration changed from 5m to 10m
			// to allow the DSC gRPC tunnel to BRS to fully establish before
			// source_registration is called — in-place update, no replacement.
			"module.protect_cluster.time_sleep.wait_for_dsc_stabilization",
			// purge_stale_dsc_pvc was added in the same release cycle; it does not
			// exist in the previous released version so the upgrade plan shows it
			// as an in-place update rather than an add.
			"module.protect_cluster.terraform_data.purge_stale_dsc_pvc",
			// check_existing_registration stores the kubeconfig path in input.
			// That path differs between Schematics jobs, causing a side-effect-free
			// in-place update. Also exempted in TestRunFullyConfigurableInSchematics.
			"module.protect_cluster.terraform_data.check_existing_registration",
			// wait_for_source_discovery stores the kubeconfig path in input.
			// Same ephemeral-path churn pattern as the other terraform_data resources.
			"module.protect_cluster.terraform_data.wait_for_source_discovery",
			// brs_source_deregistration_wait no longer identifies the source by
			// registration_id (that reference inverted the destroy edge and made the
			// poller run before the deregistration DELETE). It now matches on
			// connection_id + cluster_endpoint, which is an in-place input update on
			// upgrade; no provisioner runs on update.
			"module.protect_cluster.terraform_data.brs_source_deregistration_wait",
			// token_rotation moved into backup_recovery_instance submodule as of
			// backup-recovery v1.12.4 and gained rotation_hours=20, shifting the
			// computed rotation_rfc3339 on every re-plan. This is an in-place update
			// (no replacement of the BRS instance or policy) and is expected churn
			// from the new rotation schedule introduced in v1.12.4.
			"module.protect_cluster.module.backup_recovery_instance.time_rotating.token_rotation[0]",
			"module.brs_instance.time_rotating.token_rotation[0]",
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			// hashicorp/kubernetes 3.5.0 treats unset metadata.annotations and
			// metadata.labels as null rather than {} (written by 3.1.0 in v4.1.0),
			// causing a metadata-only in-place update on upgrade.
			"module.source_cluster_prep.kubernetes_cluster_role_binding_v1.brsagent_admin[0]",
		},
	}

	// TODO(provider-fix): re-enable these once ibm provider PR #6906 is merged+released.
	// Same reason as TestRunFullyConfigurableInSchematics — prevents the Schematics
	// pre-destroy refresh and inline destroy refresh from hard-erroring on stale
	// ibm_backup_recovery_data_source_connection state.
	// options.AddWorkspaceEnvVar("TF_CLI_ARGS_apply", "-refresh=false", false, false)
	// options.AddWorkspaceEnvVar("TF_CLI_ARGS_destroy", "-refresh=false", false, false)
	require.NoError(t, options.RunSchematicUpgradeTest(), "This should not have errored")
}

// Shared setup function for all examples
func setupOptions(t *testing.T, prefix string, dir string, exemptionList []string) *testhelper.TestOptions {
	region := validRegions[common.CryptoIntn(len(validRegions))]
	options := testhelper.TestOptionsDefaultWithVars(&testhelper.TestOptions{
		Testing:       t,
		TerraformDir:  dir,
		Prefix:        prefix,
		ResourceGroup: resourceGroup,
		Region:        region,
		IgnoreUpdates: testhelper.Exemptions{
			List: exemptionList,
		},
	})

	if options.TerraformVars == nil {
		options.TerraformVars = map[string]interface{}{}
	}
	options.TerraformVars["existing_brs_instance_crn"] = existing_brs_instance_crn

	return options
}

func TestRunIKSExample(t *testing.T) {
	t.Parallel()

	options := setupOptions(t, "brs-iks", iksExampleDir, []string{})

	output, err := options.RunTestConsistency()
	assert.NoError(t, err, "This should not have errored")
	assert.NotNil(t, output, "Expected some output")
}

func TestRunIKSPrivateExample(t *testing.T) {
	t.Parallel()

	options := setupOptions(t, "brs-iksp", iksExampleDir, []string{})
	options.TerraformVars["private_only"] = true

	output, err := options.RunTestConsistency()
	assert.NoError(t, err, "This should not have errored")
	assert.NotNil(t, output, "Expected some output")
}

func TestRunOCPExample(t *testing.T) {
	t.Parallel()

	options := setupOptions(t, "brs-ocp", ocpExampleDir, []string{})

	output, err := options.RunTestConsistency()
	assert.NoError(t, err, "This should not have errored")
	assert.NotNil(t, output, "Expected some output")
}

func TestRunOCPPrivateExample(t *testing.T) {
	t.Parallel()

	options := setupOptions(t, "brs-ocpp", ocpExampleDir, []string{})
	options.TerraformVars["private_only"] = true

	output, err := options.RunTestConsistency()
	assert.NoError(t, err, "This should not have errored")
	assert.NotNil(t, output, "Expected some output")
}

// verifyVPEDNSFromDSCPod asserts that the BRS private hostname resolves to one
// of the VPE Gateway reserved IPs from inside the DSC pod (dsc-0), confirming
// that DSC->BRS traffic routes over the IBM private backbone.
// When kubeconfigOutputKey is provided, the kubeconfig path is read from that
// Terraform output; otherwise it globs <TerraformDir>/kubeconfig/*/config.yml.
func verifyVPEDNSFromDSCPod(t *testing.T, opts *testhelper.TestOptions, vpeIPsOutputKey string, kubeconfigOutputKey ...string) error {
	brsPrivateHost, err := terraform.OutputContextE(t, context.Background(), opts.TerraformOptions, "brs_private_hostname")
	if err != nil {
		return fmt.Errorf("failed reading brs_private_hostname output: %w", err)
	}
	if brsPrivateHost == "" {
		return fmt.Errorf("brs_private_hostname output is empty")
	}

	vpeIPsJSON, err := terraform.OutputJSONContextE(t, context.Background(), opts.TerraformOptions, vpeIPsOutputKey)
	if err != nil {
		return fmt.Errorf("failed reading %s output JSON: %w", vpeIPsOutputKey, err)
	}
	var vpeIPsMap map[string][]string
	if err := json.Unmarshal([]byte(vpeIPsJSON), &vpeIPsMap); err != nil {
		return fmt.Errorf("failed to parse %s output JSON: %w", vpeIPsOutputKey, err)
	}

	expectedIPs := map[string]bool{}
	for _, ips := range vpeIPsMap {
		for _, ip := range ips {
			if ip != "" {
				expectedIPs[ip] = true
			}
		}
	}
	if len(expectedIPs) == 0 {
		return fmt.Errorf("expected at least one reserved IP in %s output, got: %s", vpeIPsOutputKey, vpeIPsJSON)
	}

	// Locate the admin kubeconfig written by data.ibm_container_cluster_config.
	var kubeconfigPath string
	if len(kubeconfigOutputKey) > 0 && kubeconfigOutputKey[0] != "" {
		rawKC, kcErr := terraform.OutputContextE(t, context.Background(), opts.TerraformOptions, kubeconfigOutputKey[0])
		if kcErr != nil {
			return fmt.Errorf("failed reading kubeconfig output %q: %w", kubeconfigOutputKey[0], kcErr)
		}
		kubeconfigPath = strings.TrimSpace(rawKC)
		if kubeconfigPath == "" {
			return fmt.Errorf("cannot run in-pod VPE DNS exec check: output %q is empty", kubeconfigOutputKey[0])
		}
		if _, statErr := os.Stat(kubeconfigPath); statErr != nil {
			return fmt.Errorf("cannot run in-pod VPE DNS exec check: kubeconfig %s not found: %w", kubeconfigPath, statErr)
		}
	} else {
		kubeconfigs, globErr := filepath.Glob(filepath.Join(opts.TerraformOptions.TerraformDir, "kubeconfig", "*", "config.yml"))
		if globErr != nil || len(kubeconfigs) == 0 {
			return fmt.Errorf("cannot run in-pod VPE DNS exec check: no kubeconfig found under %s/kubeconfig (err=%v)", opts.TerraformOptions.TerraformDir, globErr)
		}
		kubeconfigPath = kubeconfigs[0]
	}

	// Retry up to 60s to allow VPC private DNS propagation after VPEG creation.
	var lastOut string
	for attempt := 1; attempt <= 6; attempt++ {
		cmd := exec.CommandContext(
			context.Background(),
			"kubectl", "--request-timeout=15s", "--kubeconfig", kubeconfigPath,
			"exec", "-n", "ibm-brs-data-source-connector", "dsc-0", "--",
			"getent", "hosts", brsPrivateHost,
		) // #nosec G204 -- arguments are test-controlled Terraform outputs and static constants
		outBytes, execErr := cmd.CombinedOutput()
		lastOut = strings.TrimSpace(string(outBytes))
		if execErr == nil {
			for _, line := range strings.Split(lastOut, "\n") {
				fields := strings.Fields(line)
				if len(fields) > 0 && expectedIPs[fields[0]] {
					t.Logf("Verified VPE DNS routing: %s resolved to VPEG IP %s", brsPrivateHost, fields[0])
					return nil
				}
			}
		}
		t.Logf("Attempt %d/6: waiting for %s to resolve to VPEG IP (got: %q)", attempt, brsPrivateHost, lastOut)
		time.Sleep(10 * time.Second)
	}

	return fmt.Errorf("expected %s to resolve to one of %v from dsc-0, last getent output: %q", brsPrivateHost, expectedIPs, lastOut)
}

func TestRunVPEExample(t *testing.T) {
	t.Parallel()

	options := setupOptions(t, "brs-vpe", vpeExampleDir, []string{})

	options.PostApplyHook = func(o *testhelper.TestOptions) error {
		return verifyVPEDNSFromDSCPod(t, o, "brs_vpe_ips")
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

func TestRunCrossClusterExample(t *testing.T) {
	t.Parallel()

	options := setupOptions(t, "brs-cross", crossClusterExampleDir, []string{})

	options.TerraformVars["brs_create_new_connection"] = true

	options.IgnoreUpdates.List = append(options.IgnoreUpdates.List,
		fmt.Sprintf(`module.source_backup_recovery.module.backup_recovery_instance.ibm_backup_recovery_protection_policy.protection_policy["%s-continuous-backup"]`, options.Prefix),
	)

	options.PostApplyHook = func(o *testhelper.TestOptions) error {
		if err := verifyVPEDNSFromDSCPod(t, o, "source_vpe_ips", "source_kubeconfig_file_path"); err != nil {
			return fmt.Errorf("source cluster VPE DNS check failed: %w", err)
		}
		if err := verifyVPEDNSFromDSCPod(t, o, "target_vpe_ips", "target_kubeconfig_file_path"); err != nil {
			return fmt.Errorf("target cluster VPE DNS check failed: %w", err)
		}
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

func TestRunCrossClusterExistingConnection(t *testing.T) {
	t.Parallel()

	// Provision pre-existing BRS connections using dedicated helper directory.
	// Pass existing_brs_instance_crn so both source_connection and target_connection
	// receive a non-null CRN for their crn_parser sub-module.
	prefix := fmt.Sprintf("brs-xc-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources-cross-cluster", map[string]interface{}{
		"existing_brs_instance_crn": existing_brs_instance_crn,
	})
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	// The cross-cluster example must run in the same region as the pre-provisioned
	// BRS connections so that brs_create_new_connection=false can locate them.
	// setupTerraform picks its own random region; read it back from the output.
	existingRegion := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")

	options := setupOptions(t, prefix, crossClusterExampleDir, []string{})

	// Override the random region chosen by setupOptions with the one used for the
	// pre-provisioned connections so the two terraform states stay consistent.
	options.Region = existingRegion
	options.TerraformVars["region"] = existingRegion
	options.TerraformVars["existing_brs_instance_crn"] = existing_brs_instance_crn
	options.TerraformVars["brs_create_new_connection"] = false
	options.TerraformVars["source_connection_name"] = terraform.OutputContext(t, context.Background(), existingTerraformOptions, "source_connection_name")
	options.TerraformVars["target_connection_name"] = terraform.OutputContext(t, context.Background(), existingTerraformOptions, "target_connection_name")

	// The continuous-backup protection policy re-plans as an in-place update on the
	// consistency check: its backup_policy value churns by design, so the second plan
	// always shows a no-op update. Exempt it, exactly as TestRunCrossClusterExample does.
	options.IgnoreUpdates.List = append(options.IgnoreUpdates.List,
		fmt.Sprintf(`module.source_backup_recovery.module.backup_recovery_instance.ibm_backup_recovery_protection_policy.protection_policy["%s-continuous-backup"]`, options.Prefix),
	)

	// parallelism=1 on destroy prevents VPC removal from racing worker-node cleanup.
	options.PreDestroyHook = func(o *testhelper.TestOptions) error {
		o.TerraformOptions.ExtraArgs.Destroy = append(o.TerraformOptions.ExtraArgs.Destroy, "-parallelism=1")
		return nil
	}

	output, err := options.RunTestConsistency()
	assert.NoError(t, err, "This should not have errored")
	assert.NotNil(t, output, "Expected some output ")
}
