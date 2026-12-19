// Tests in this file are run in the PR pipeline and the continuous testing pipeline
package test

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"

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

func TestRunIKSClassicExample(t *testing.T) {
	t.Parallel()

	region := validRegions[common.CryptoIntn(len(validRegions))]
	options := setupOptions(t, "brs-iksc", iksClassicExampleDir, []string{
		"module.backup_recover_protect_iks.ibm_backup_recovery_source_registration.source_registration",
		"module.iks_base[0].ibm_container_vpc_cluster.cluster[0]",
		"ibm_container_cluster.classic_cluster[0]",
	})

	options.TerraformVars = map[string]interface{}{
		"classic_cluster":           true,
		"prefix":                    "brs-iks-classic",
		"region":                    region,
		"resource_group":            resourceGroup,
		"existing_brs_instance_crn": existing_brs_instance_crn,
	}

	output, err := options.RunTestConsistency()
	assert.Nil(t, err, "This should not have errored")
	assert.NotNil(t, output, "Expected some output")
}

func TestRunOCPClassicExample(t *testing.T) {
	t.Parallel()

	region := validRegions[common.CryptoIntn(len(validRegions))]
	options := setupOptions(t, "brs-ocpc", ocpClassicExampleDir, []string{
		"module.backup_recover_protect_ocp.ibm_backup_recovery_source_registration.source_registration",
		"module.ocp_base[0].ibm_container_vpc_cluster.cluster[0]",
		"ibm_container_cluster.classic_cluster[0]",
	})

	options.TerraformVars = map[string]interface{}{
		"classic_cluster":           true,
		"prefix":                    "brs-ocp-classic",
		"region":                    region,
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
		fmt.Sprintf(`module.source_backup_recovery.module.backup_recovery_instance.ibm_backup_recovery_protection_policy.protection_policy["%s-continuous-backup"]`, options.Prefix),
	)

	options.PostApplyHook = func(o *testhelper.TestOptions) error {
		status := terraform.OutputContext(t, context.Background(), o.TerraformOptions, "cross_cluster_recovery_status")
		if !strings.Contains(status, "Recovery triggered") {
			return fmt.Errorf("expected cross-cluster recovery to be triggered, got status: %q", status)
		}
		ns := terraform.OutputContext(t, context.Background(), o.TerraformOptions, "source_workload_namespace")
		if ns == "" {
			return fmt.Errorf("expected non-empty source_workload_namespace output")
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

// TestRunFullyConfigurableSameClusterRecovery exercises the DA in
// full_backup_recovery + same-cluster mode with auto-protect and the default
// Basic policy (COV-02 + COV-13).
func TestRunFullyConfigurableSameClusterRecovery(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-rec-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-rec",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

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
	options.TerraformVars["source_ibmcloud_api_key"] = sourceAPIKey // pragma: allowlist secret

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

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	uid := strings.ToLower(random.UniqueID())
	srcPrefix := fmt.Sprintf("ocp-cc-s-%s", uid)
	tgtPrefix := fmt.Sprintf("ocp-cc-t-%s", uid)

	// Provision source and target clusters concurrently to reduce wall-clock time.
	var srcOpts, tgtOpts *terraform.Options
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		srcOpts = setupTerraform(t, srcPrefix, "./resources")
	}()
	go func() {
		defer wg.Done()
		tgtOpts = setupTerraform(t, tgtPrefix, "./resources")
	}()
	wg.Wait()

	defer func() {
		var cleanWg sync.WaitGroup
		if srcOpts != nil {
			cleanWg.Add(1)
			go func() {
				defer cleanWg.Done()
				cleanupTerraform(t, srcOpts, srcPrefix)
			}()
		}
		if tgtOpts != nil {
			cleanWg.Add(1)
			go func() {
				defer cleanWg.Done()
				cleanupTerraform(t, tgtOpts, tgtPrefix)
			}()
		}
		cleanWg.Wait()
	}()

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-cc",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
			"module.target_cluster_prep[0].helm_release.data_source_connector[0]",
			"module.target_cluster_registration[0].terraform_data.wait_before_helm_destroy[0]",
			"module.target_cluster_prep[0].terraform_data.wait_for_dsc_node_ready[0]",
			"module.target_cluster_prep[0].terraform_data.purge_stale_dsc_pvc[0]",
			"module.target_cluster_prep[0].terraform_data.dsc_immutable_values[0]",
			"module.target_cluster_prep[0].terraform_data.check_existing_registration[0]",
			"module.target_cluster_registration[0].terraform_data.wait_for_source_discovery[0]",
		},
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableQuiesceHooks exercises application-consistent backup
// protection groups with pre/post snapshot quiescing hooks (COV-06).
func TestRunFullyConfigurableQuiesceHooks(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-qsc-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)

	quiesceNS := fmt.Sprintf("%s-quiesce-ns", prefix)
	quiesceManifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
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
          image: registry.access.redhat.com/ubi9/ubi-minimal:latest
          command: ["/bin/sh", "-c", "sleep infinity"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
`, quiesceNS)
	qApply := exec.Command("kubectl", "--kubeconfig", kubeconfig, "apply", "-f", "-") // #nosec G204
	qApply.Stdin = strings.NewReader(quiesceManifest)
	qOut, qErr := qApply.CombinedOutput()
	require.NoError(t, qErr, "Failed to seed quiesce workload in %s: %s", quiesceNS, string(qOut))
	t.Cleanup(func() {
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", quiesceNS, "--ignore-not-found").Run() // #nosec G204
	})
	qOut, qErr = exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", quiesceNS, "rollout", "status", "deployment/app-primary", "--timeout=300s").CombinedOutput() // #nosec G204
	require.NoError(t, qErr, "Quiesce app-primary deployment did not become ready in %s: %s", quiesceNS, string(qOut))

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-qsc",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
													"commands":      []string{"sh", "-c", "sync && echo pre-snapshot"},
													"container":     "test-app",
													"fail_on_error": true,
													"timeout":       60,
												},
											},
											"post_snapshot_hooks": []map[string]interface{}{
												{
													"commands":      []string{"sh", "-c", "echo post-snapshot"},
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
	)
	options.TerraformVars = vars
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableMultiZoneHADSC exercises a 3-zone HA Data Source
// Connector deployment (dsc_replicas = 3, dsc_worker_pool_zones = 3) with
// custom pod CPU/memory sizing on a 3-zone ROKS VPC cluster (COV-08).
func TestRunFullyConfigurableMultiZoneHADSC(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-ha-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources", map[string]interface{}{
		"multi_zone": true,
	})
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-ha",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		switch v.Name {
		case "dsc_replicas":
			vars[i].Value = "3"
		case "source_brs_connection_name":
			vars[i].Value = fmt.Sprintf("%s-ha-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{Name: "dsc_worker_pool_zones", Value: "3", DataType: "number"},
		testschematic.TestSchematicTerraformVar{Name: "dsc_pod_cpu_requests", Value: "2", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "dsc_pod_cpu_limits", Value: "4", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "dsc_pod_memory_requests", Value: "5Gi", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "dsc_pod_memory_limits", Value: "8Gi", DataType: "string"},
	)
	options.TerraformVars = vars
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableSharedWorkerPoolDSC exercises deploying the Data
// Source Connector onto existing cluster worker nodes without creating a
// dedicated DSC worker pool (source_create_dsc_worker_pool = false, COV-09).
func TestRunFullyConfigurableSharedWorkerPoolDSC(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-shr-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-shr",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableTaintedNodesDatamover exercises deploying BRS onto a
// cluster with a tainted worker pool (workload=dedicated:NoSchedule) and custom
// datamover_tolerations so cohesity-dm schedules onto the tainted node (COV-10).
func TestRunFullyConfigurableTaintedNodesDatamover(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-tnt-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources", map[string]interface{}{
		"create_tainted_worker_pool": true,
	})
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-tnt",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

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

			tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
			require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

			prefix := fmt.Sprintf("ocp-%s-%s", tc.shortTag, strings.ToLower(random.UniqueID()))
			existingTerraformOptions := setupTerraform(t, prefix, "./resources")
			defer cleanupTerraform(t, existingTerraformOptions, prefix)

			options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
				Testing:               t,
				Prefix:                fmt.Sprintf("fc-%s", tc.shortTag),
				TarIncludePatterns:    tarIncludePatterns,
				TemplateFolder:        fullyConfigurableTerraformDir,
				Tags:                  []string{"test-schematic"},
				DeleteWorkspaceOnFail: false,
			})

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
			options.IgnoreUpdates = testhelper.Exemptions{
				List: []string{
					"module.source_cluster_prep.helm_release.data_source_connector[0]",
					"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
					"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
					"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
					"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
					"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
					"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
				},
			}

			require.NoError(t, options.RunSchematicTest(), "This should not have errored")
		})
	}
}

// TestRunFullyConfigurableNonCSIBackup exercises protection groups configured
// for non-CSI / non-snapshot backups with volume_backup_failure = true and
// enable_indexing = false (COV-12).
func TestRunFullyConfigurableNonCSIBackup(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-ncsi-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)
	nonCSINS := fmt.Sprintf("%s-noncsi-ns", prefix)
	seedSimpleNamespace(t, kubeconfig, nonCSINS)

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-ncsi",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		if v.Name == "source_brs_connection_name" {
			vars[i].Value = fmt.Sprintf("%s-ncsi-conn", prefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{
			Name:     "protection_groups",
			DataType: "list",
			Value: []map[string]interface{}{
				{
					"name":                  fmt.Sprintf("%s-non-csi-pg", prefix),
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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableMultiPGRecoverySelection exercises explicit
// recovery_protection_group_name selection when multiple protection groups are
// defined in full_backup_recovery mode (COV-14).
func TestRunFullyConfigurableMultiPGRecoverySelection(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-mpg-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)
	primaryNS := fmt.Sprintf("%s-mpg-pri", prefix)
	secondaryNS := fmt.Sprintf("%s-mpg-sec", prefix)
	seedSimpleNamespace(t, kubeconfig, primaryNS)
	seedSimpleNamespace(t, kubeconfig, secondaryNS)

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-mpg",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
					"name":             fmt.Sprintf("%s-pg-primary", prefix),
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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableHeterogeneousROKSToIKS exercises heterogeneous
// cross-cluster recovery from a ROKS VPC source cluster to an IKS VPC target
// cluster using target_kube_type and target_connection_env_type (COV-15).
func TestRunFullyConfigurableHeterogeneousROKSToIKS(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	uid := strings.ToLower(random.UniqueID())
	srcPrefix := fmt.Sprintf("ocp-het-s-%s", uid)
	tgtPrefix := fmt.Sprintf("iks-het-t-%s", uid)

	// Provision ROKS source cluster and IKS target cluster concurrently.
	var srcOpts, tgtOpts *terraform.Options
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		srcOpts = setupTerraform(t, srcPrefix, "./resources")
	}()
	go func() {
		defer wg.Done()
		tgtOpts = setupTerraform(t, tgtPrefix, "./resources", map[string]interface{}{
			"use_iks": true,
		})
	}()
	wg.Wait()

	defer func() {
		var cleanWg sync.WaitGroup
		if srcOpts != nil {
			cleanWg.Add(1)
			go func() {
				defer cleanWg.Done()
				cleanupTerraform(t, srcOpts, srcPrefix)
			}()
		}
		if tgtOpts != nil {
			cleanWg.Add(1)
			go func() {
				defer cleanWg.Done()
				cleanupTerraform(t, tgtOpts, tgtPrefix)
			}()
		}
		cleanWg.Wait()
	}()

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-het",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

	vars := getSchematicTerraformVars(t, srcPrefix, options, srcOpts)
	for i, v := range vars {
		switch v.Name {
		case "enable_auto_protect":
			vars[i].Value = "true"
		case "source_brs_connection_name":
			vars[i].Value = fmt.Sprintf("%s-het-src-conn", srcPrefix)
		}
	}
	vars = append(vars,
		testschematic.TestSchematicTerraformVar{Name: "deployment_mode", Value: "full_backup_recovery", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_type", Value: "cross-cluster", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "auto_protect_policy_name", Value: "Basic", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "recovery_namespace_prefix", Value: "restored-het-", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_cluster_id", Value: terraform.OutputContext(t, context.Background(), tgtOpts, "workload_cluster_id"), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_cluster_resource_group_id", Value: terraform.OutputContext(t, context.Background(), tgtOpts, "cluster_resource_group_id"), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_cluster_region", Value: terraform.OutputContext(t, context.Background(), tgtOpts, "region"), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_kube_type", Value: "kubernetes", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_connection_env_type", Value: "kIksVpc", DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "target_brs_connection_name", Value: fmt.Sprintf("%s-het-tgt-conn", tgtPrefix), DataType: "string"},
		testschematic.TestSchematicTerraformVar{Name: "create_target_cluster_brs_vpe_gateway", Value: "true", DataType: "bool"},
	)
	options.TerraformVars = vars
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
			"module.target_cluster_prep[0].helm_release.data_source_connector[0]",
			"module.target_cluster_registration[0].terraform_data.wait_before_helm_destroy[0]",
			"module.target_cluster_prep[0].terraform_data.wait_for_dsc_node_ready[0]",
			"module.target_cluster_prep[0].terraform_data.purge_stale_dsc_pvc[0]",
			"module.target_cluster_prep[0].terraform_data.dsc_immutable_values[0]",
			"module.target_cluster_prep[0].terraform_data.check_existing_registration[0]",
			"module.target_cluster_registration[0].terraform_data.wait_for_source_discovery[0]",
		},
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableCustomImagesAndChartURI exercises explicit
// dsc_chart_uri pinning and registration_images overrides for private
// or air-gapped registry deployments (COV-17).
func TestRunFullyConfigurableCustomImagesAndChartURI(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-img-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-img",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableAdvancedPolicies exercises advanced DA var.policies
// features: WORM DataLock (Administrative mode with short retention for clean
// teardown), week_schedule, extended_retention, blackout_window, run_timeouts,
// and mixing create_new_policy = true with create_new_policy = false (COV-18).
func TestRunFullyConfigurableAdvancedPolicies(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-pol-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)
	polNS := fmt.Sprintf("%s-pol-ns", prefix)
	seedSimpleNamespace(t, kubeconfig, polNS)

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-pol",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
					"extended_retention": []map[string]interface{}{
						{
							"schedule": map[string]interface{}{
								"unit":      "Weeks",
								"frequency": 1,
							},
							"retention": map[string]interface{}{
								"duration": 7,
								"unit":     "Days",
								"data_lock_config": map[string]interface{}{
									"mode":     "Administrative",
									"unit":     "Days",
									"duration": 1,
								},
							},
							"run_type": "Regular",
						},
					},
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
					"run_timeouts": []map[string]interface{}{
						{
							"timeout_mins": 120,
							"backup_type":  "kRegular",
						},
					},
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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableNewBRSInstance exercises provisioning a brand-new
// BRS instance via the DA (create_new_brs_instance = true, without
// existing_brs_instance_crn) and registering a cluster against it (COV-18).
func TestRunFullyConfigurableNewBRSInstance(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-brs-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-newbrs",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableAdvancedPGFiltersAndTags exercises add_cluster_tags = true
// (verifying zero tag drift on idempotency check), cluster-scoped selected_resources,
// label include/exclude filters, advanced_configs, and cancel_pg_runs.sh on destroy (COV-19).
func TestRunFullyConfigurableAdvancedPGFiltersAndTags(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-flt-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)
	fltNS := fmt.Sprintf("%s-flt-ns", prefix)
	seedSimpleNamespace(t, kubeconfig, fltNS)

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-flt",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
					"name":               fmt.Sprintf("%s-adv-flt-pg", prefix),
					"policy_name":        fmt.Sprintf("%s-test-policy", prefix),
					"priority":           "kHigh",
					"abort_in_blackouts": true,
					"delete_snapshots":   true,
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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableCrossRegionAndToggles exercises cross-region BRS +
// multi-region source/target cluster wiring (source_cluster_region != BRS region
// != target_cluster_region), manage_vpc_block_csi_addon = false,
// create_source_cluster_brs_vpe_gateway = false, and
// create_target_cluster_brs_vpe_gateway = true (COV-20).
func TestRunFullyConfigurableCrossRegionAndToggles(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-xreg-%s", strings.ToLower(random.UniqueID()))
	srcPrefix := fmt.Sprintf("%s-src", prefix)
	tgtPrefix := fmt.Sprintf("%s-tgt", prefix)

	// Pick two distinct regions for source and target clusters (both distinct from
	// the au-syd BRS instance when possible).
	srcRegion := "us-south"
	tgtRegion := "eu-de"

	var srcOpts, tgtOpts *terraform.Options
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		srcOpts = setupTerraform(t, srcPrefix, "./resources", map[string]interface{}{
			"region": srcRegion,
		})
	}()
	go func() {
		defer wg.Done()
		tgtOpts = setupTerraform(t, tgtPrefix, "./resources", map[string]interface{}{
			"region": tgtRegion,
		})
	}()
	wg.Wait()
	defer cleanupTerraform(t, srcOpts, srcPrefix)
	defer cleanupTerraform(t, tgtOpts, tgtPrefix)

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-xreg",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.target_cluster_prep[0].helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.target_cluster_prep[0].terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.target_cluster_prep[0].terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.target_cluster_prep[0].terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.target_cluster_prep[0].terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
			"module.target_cluster_registration[0].terraform_data.wait_for_source_discovery[0]",
		},
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// fetchClusterKubeconfig downloads an admin kubeconfig for clusterID into a
// temporary directory and returns the path to the generated kubeconfig file.
func fetchClusterKubeconfig(t *testing.T, clusterID string) string {
	t.Helper()
	tmpDir := t.TempDir()
	outPath := filepath.Join(tmpDir, "kubeconfig.yml")
	cmd := exec.Command("ibmcloud", "ks", "cluster", "config", "--cluster", clusterID, "--admin", "--output", "yaml") // #nosec G204
	out, err := cmd.CombinedOutput()
	require.NoError(t, err, "Failed to fetch kubeconfig for cluster %s: %s", clusterID, string(out))
	require.NoError(t, os.WriteFile(outPath, out, 0o600), "Failed to write kubeconfig")
	return outPath
}

// seedSimpleNamespace creates a user namespace containing a tiny ConfigMap so
// BRS indexes it as a protectable source/label (ROKS's built-in "default"
// namespace is not reliably indexed by BRS), and registers cleanup.
func seedSimpleNamespace(t *testing.T, kubeconfig, ns string) {
	t.Helper()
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
	cmd := exec.Command("kubectl", "--kubeconfig", kubeconfig, "apply", "-f", "-") // #nosec G204
	cmd.Stdin = strings.NewReader(manifest)
	out, err := cmd.CombinedOutput()
	require.NoError(t, err, "Failed to seed namespace %s: %s", ns, string(out))
	t.Cleanup(func() {
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", ns, "--ignore-not-found").Run() // #nosec G204
	})
}

// TestRunDoubleRegistrationGuardE2E pre-creates a conflicting
// brs-backup-agent-test namespace on the cluster and verifies that the DA
// fails fast during apply via check-existing-registration.sh (COV-21).
func TestRunDoubleRegistrationGuardE2E(t *testing.T) {
	t.Parallel()

	apiKey := os.Getenv("TF_VAR_ibmcloud_api_key")
	require.NotEmpty(t, apiKey, "TF_VAR_ibmcloud_api_key must be set")

	prefix := fmt.Sprintf("ocp-grd-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	rgID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "cluster_resource_group_id")
	region := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "region")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)

	const conflictNS = "brs-backup-agent-test"
	createCmd := exec.Command("kubectl", "--kubeconfig", kubeconfig, "create", "namespace", conflictNS) // #nosec G204
	out, err := createCmd.CombinedOutput()
	require.NoError(t, err, "Failed to create conflict namespace %s: %s", conflictNS, string(out))
	defer func() {
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", conflictNS, "--ignore-not-found").Run() // #nosec G204
	}()

	tempRepoDir, err := files.CopyTerraformFolderToTemp("..", prefix)
	require.NoError(t, err, "Failed to copy repository to temp folder")
	daDir := filepath.Join(tempRepoDir, fullyConfigurableTerraformDir)

	tfOpts := terraform.WithDefaultRetryableErrors(t, &terraform.Options{
		TerraformDir: daDir,
		Vars: map[string]interface{}{
			"ibmcloud_api_key":                    apiKey, // pragma: allowlist secret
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
			"source_cluster_config_endpoint_type": "private",
			"dsc_replicas":                        1,
			"enable_auto_protect":                 false,
			"deployment_mode":                     "backup_only",
		},
	})
	defer terraform.DestroyContext(t, context.Background(), tfOpts)

	applyOut, applyErr := terraform.InitAndApplyContextE(t, context.Background(), tfOpts)
	require.Error(t, applyErr, "Expected apply to fail fast when a conflicting brs-backup-agent-* namespace exists")
	combined := applyOut + "\n" + applyErr.Error()
	assert.True(t,
		strings.Contains(combined, "brs-backup-agent") || strings.Contains(combined, "check-existing-registration"),
		"Expected error output to mention brs-backup-agent conflict or check-existing-registration, got: %s", combined,
	)
}

// TestRunStaleDSCPVCRecoveryE2E creates an orphaned DSC PVC (with 0 pods) in
// ibm-brs-data-source-connector and verifies that purge-stale-dsc-pvc.sh purges
// the stale PVC so DSC Helm installation succeeds cleanly (COV-21).
func TestRunStaleDSCPVCRecoveryE2E(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-pvc-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)

	const dscNS = "ibm-brs-data-source-connector"
	orphanManifest := `apiVersion: v1
kind: Namespace
metadata:
  name: ibm-brs-data-source-connector
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data-dsc-0
  namespace: ibm-brs-data-source-connector
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: ibmc-vpc-block-5iops-tier
  resources:
    requests:
      storage: 10Gi
`
	applyCmd := exec.Command("kubectl", "--kubeconfig", kubeconfig, "apply", "-f", "-") // #nosec G204
	applyCmd.Stdin = strings.NewReader(orphanManifest)
	out, err := applyCmd.CombinedOutput()
	require.NoError(t, err, "Failed to seed orphaned DSC PVC in %s: %s", dscNS, string(out))

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-pvc",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

	vars := getSchematicTerraformVars(t, prefix, options, existingTerraformOptions)
	for i, v := range vars {
		if v.Name == "source_brs_connection_name" {
			vars[i].Value = fmt.Sprintf("%s-pvc-conn", prefix)
		}
	}
	options.TerraformVars = vars
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

	require.NoError(t, options.RunSchematicTest(), "Expected stale DSC PVC to be purged and DSC to install cleanly")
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

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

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

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-clsvpc",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.target_cluster_prep[0].helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.target_cluster_prep[0].terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.target_cluster_prep[0].terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.target_cluster_prep[0].terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.target_cluster_prep[0].terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
			"module.target_cluster_registration[0].terraform_data.wait_for_source_discovery[0]",
		},
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableOCPNativeWorkloads deploys OpenShift-native resources
// (Route, ImageStream, custom SecurityContextConstraints + RoleBinding, and a
// custom CRD + Widget CR) onto a ROKS cluster, runs full backup and same-cluster
// recovery via the DA, and verifies all restored resources and Pod readiness
// inside the restored namespace via kubectl (COV-23).
func TestRunFullyConfigurableOCPNativeWorkloads(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-nat-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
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

	applyClusterCmd := exec.Command("kubectl", "--kubeconfig", kubeconfig, "apply", "-f", "-") // #nosec G204
	applyClusterCmd.Stdin = strings.NewReader(clusterScopedManifest)
	out, err := applyClusterCmd.CombinedOutput()
	require.NoError(t, err, "Failed to apply cluster-scoped CRD/SCC: %s", string(out))
	defer func() {
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "scc", sccName, "--ignore-not-found").Run()          // #nosec G204
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "crd", crdName, "--ignore-not-found").Run()          // #nosec G204
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", restoredNS, "--ignore-not-found").Run() // #nosec G204
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", sourceNS, "--ignore-not-found").Run()   // #nosec G204
	}()

	// Wait for the CRD to be established before creating the Widget CR.
	waitCRDCmd := exec.Command("kubectl", "--kubeconfig", kubeconfig, "wait", "--for=condition=Established", fmt.Sprintf("crd/%s", crdName), "--timeout=60s") // #nosec G204
	out, err = waitCRDCmd.CombinedOutput()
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
          image: registry.access.redhat.com/ubi9/ubi-minimal:latest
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
        name: registry.access.redhat.com/ubi9/ubi-minimal:latest
---
apiVersion: test.brs.ibm.com/v1alpha1
kind: Widget
metadata:
  name: sample-widget
  namespace: %[1]s
spec:
  payload: cov-23-preserved
`, sourceNS, sccName)

	applyNSCmd := exec.Command("kubectl", "--kubeconfig", kubeconfig, "apply", "-f", "-") // #nosec G204
	applyNSCmd.Stdin = strings.NewReader(namespacedManifest)
	out, err = applyNSCmd.CombinedOutput()
	require.NoError(t, err, "Failed to seed OpenShift-native workload in %s: %s", sourceNS, string(out))

	rolloutCmd := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", sourceNS, "rollout", "status", "deployment/ocp-web", "--timeout=300s") // #nosec G204
	out, err = rolloutCmd.CombinedOutput()
	require.NoError(t, err, "Source ocp-web deployment did not become ready: %s", string(out))

	srcHostBytes, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", sourceNS, "get", "route", "ocp-web", "-o", "jsonpath={.status.ingress[0].host}").CombinedOutput() // #nosec G204
	require.NoError(t, err, "Failed to read source Route host: %s", string(srcHostBytes))
	sourceRouteHost := strings.TrimSpace(string(srcHostBytes))
	require.NotEmpty(t, sourceRouteHost, "Expected source OpenShift Route to have an admitted ingress host")

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-ocpnat",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

	// Verify restored OpenShift-native resources before Schematics destroys the stack.
	options.PostApplyHook = func(_ *testschematic.TestSchematicOptions) error {
		// 1. Restored Pod reaches Ready (proves velero-plugin-for-openshift remapped SCC UID ranges).
		if out, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "wait", "--for=condition=Ready", "pod", "-l", "app=ocp-web", "--timeout=300s").CombinedOutput(); err != nil { // #nosec G204
			return fmt.Errorf("restored ocp-web pod did not become Ready in %s: %w (%s)", restoredNS, err, string(out))
		}
		// 2. Restored Route is admitted with a distinct host (no HostAlreadyClaimed collision).
		hostOut, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "get", "route", "ocp-web", "-o", "jsonpath={.status.ingress[0].host}").CombinedOutput() // #nosec G204
		if err != nil {
			return fmt.Errorf("failed to get restored Route in %s: %w (%s)", restoredNS, err, string(hostOut))
		}
		restoredHost := strings.TrimSpace(string(hostOut))
		if restoredHost == "" || restoredHost == sourceRouteHost {
			return fmt.Errorf("expected restored Route host in %s to be non-empty and distinct from %q, got %q", restoredNS, sourceRouteHost, restoredHost)
		}
		// 3. Restored ImageStream preserves the 'latest' tag.
		isOut, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "get", "imagestream", "ocp-web-is", "-o", "jsonpath={.spec.tags[0].name}").CombinedOutput() // #nosec G204
		if err != nil || strings.TrimSpace(string(isOut)) != "latest" {
			return fmt.Errorf("expected restored ImageStream tag 'latest' in %s, got %q (err=%v)", restoredNS, string(isOut), err)
		}
		// 4. Restored RoleBinding referencing custom SCC exists.
		if rbOut, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "get", "rolebinding", "use-custom-scc").CombinedOutput(); err != nil { // #nosec G204
			return fmt.Errorf("expected restored RoleBinding use-custom-scc in %s: %w (%s)", restoredNS, err, string(rbOut))
		}
		// 5. Restored custom Widget CR preserves its spec.payload.
		crOut, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "get", "widget", "sample-widget", "-o", "jsonpath={.spec.payload}").CombinedOutput() // #nosec G204
		if err != nil || strings.TrimSpace(string(crOut)) != "cov-23-preserved" {
			return fmt.Errorf("expected restored Widget CR payload 'cov-23-preserved' in %s, got %q (err=%v)", restoredNS, string(crOut), err)
		}
		return nil
	}

	require.NoError(t, options.RunSchematicTest(), "This should not have errored")
}

// TestRunFullyConfigurableRWXFileStorage deploys a 2-replica workload sharing a
// ReadWriteMany (RWX) PVC backed by VPC File CSI (ibmc-vpc-file-*) or ODF/CephFS
// (ocs-storagecluster-cephfs), runs full backup and same-cluster recovery via
// the DA, and verifies the restored PVC binds as ReadWriteMany and preserves
// the shared marker file across replicas (COV-25).
func TestRunFullyConfigurableRWXFileStorage(t *testing.T) {
	t.Parallel()

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-rwx-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources")
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
	kubeconfig := fetchClusterKubeconfig(t, clusterID)

	// Detect an available RWX storage class (VPC File CSI or ODF/CephFS).
	scOut, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "get", "storageclass", "-o", "jsonpath={.items[*].metadata.name}").CombinedOutput() // #nosec G204
	require.NoError(t, err, "Failed to list storage classes: %s", string(scOut))
	installedSCs := map[string]bool{}
	for _, sc := range strings.Fields(string(scOut)) {
		installedSCs[sc] = true
	}
	var rwxStorageClass string
	for _, candidate := range []string{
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
	if rwxStorageClass == "" {
		t.Skipf("Skipping RWX File Storage test: no VPC File CSI or CephFS RWX storage class found (installed: %s)", string(scOut))
	}
	t.Logf("Using RWX storage class: %s", rwxStorageClass)

	sourceNS := fmt.Sprintf("%s-rwx-ns", prefix)
	restoredNS := fmt.Sprintf("restored-%s", sourceNS)
	const markerValue = "cov-25-rwx-data-intact"

	rwxManifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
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
      storage: 10Gi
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
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: writer
          image: registry.access.redhat.com/ubi9/ubi-minimal:latest
          command:
            - /bin/sh
            - -c
            - "echo '%[3]s' > /shared/cov-25-rwx.txt && sleep infinity"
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
`, sourceNS, rwxStorageClass, markerValue)

	applyCmd := exec.Command("kubectl", "--kubeconfig", kubeconfig, "apply", "-f", "-") // #nosec G204
	applyCmd.Stdin = strings.NewReader(rwxManifest)
	out, err := applyCmd.CombinedOutput()
	require.NoError(t, err, "Failed to seed RWX File Storage workload in %s: %s", sourceNS, string(out))
	defer func() {
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", restoredNS, "--ignore-not-found").Run() // #nosec G204
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", sourceNS, "--ignore-not-found").Run()   // #nosec G204
	}()

	rolloutCmd := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", sourceNS, "rollout", "status", "deployment/rwx-writer", "--timeout=360s") // #nosec G204
	out, err = rolloutCmd.CombinedOutput()
	require.NoError(t, err, "Source 2-replica rwx-writer deployment did not become ready: %s", string(out))

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-rwx",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

	options.PostApplyHook = func(_ *testschematic.TestSchematicOptions) error {
		// 1. Verify restored PVC is Bound with ReadWriteMany access mode.
		pvcPhase, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "get", "pvc", "rwx-shared-data", "-o", "jsonpath={.status.phase}").CombinedOutput() // #nosec G204
		if err != nil || strings.TrimSpace(string(pvcPhase)) != "Bound" {
			return fmt.Errorf("expected restored RWX PVC rwx-shared-data in %s to be Bound, got %q (err=%v)", restoredNS, string(pvcPhase), err)
		}
		accessMode, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "get", "pvc", "rwx-shared-data", "-o", "jsonpath={.spec.accessModes[0]}").CombinedOutput() // #nosec G204
		if err != nil || strings.TrimSpace(string(accessMode)) != "ReadWriteMany" {
			return fmt.Errorf("expected restored PVC accessMode ReadWriteMany in %s, got %q (err=%v)", restoredNS, string(accessMode), err)
		}
		// 2. Wait for restored 2-replica Deployment to become Ready.
		if rolloutOut, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "rollout", "status", "deployment/rwx-writer", "--timeout=360s").CombinedOutput(); err != nil { // #nosec G204
			return fmt.Errorf("restored rwx-writer deployment did not become ready in %s: %w (%s)", restoredNS, err, string(rolloutOut))
		}
		// 3. Verify shared RWX data file survived backup & restore intact.
		dataOut, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "exec", "deployment/rwx-writer", "--", "cat", "/shared/cov-25-rwx.txt").CombinedOutput() // #nosec G204
		if err != nil || !strings.Contains(string(dataOut), markerValue) {
			return fmt.Errorf("expected restored RWX marker %q in %s, got %q (err=%v)", markerValue, restoredNS, string(dataOut), err)
		}
		return nil
	}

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

	apiKey := os.Getenv("TF_VAR_ibmcloud_api_key")
	require.NotEmpty(t, apiKey, "TF_VAR_ibmcloud_api_key must be set")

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
		out, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "create", "namespace", ns).CombinedOutput() // #nosec G204
		require.NoError(t, err, "Failed to create namespace %s: %s", ns, string(out))
		nsCopy := ns
		defer func() {
			_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", nsCopy, "--ignore-not-found").Run() // #nosec G204
		}()
	}

	tempRepoDir, err := files.CopyTerraformFolderToTemp("..", prefix)
	require.NoError(t, err, "Failed to copy repository to temp folder")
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
			"ibmcloud_api_key":                    apiKey, // pragma: allowlist secret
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
			"source_cluster_config_endpoint_type": "private",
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

	tfOpts := terraform.WithDefaultRetryableErrors(t, &terraform.Options{
		TerraformDir: daDir,
		Vars:         buildVars(chartOld, 1, 1, false, []string{nsA}),
	})
	defer terraform.DestroyContext(t, context.Background(), tfOpts)

	// Step 1: Baseline apply (dsc_replicas=1, older chart, [nsA], is_paused=false)
	terraform.InitAndApplyContext(t, context.Background(), tfOpts)

	pgIDsStep1 := terraform.OutputMapContext(t, context.Background(), tfOpts, "protection_group_ids")
	pgID1 := pgIDsStep1[pgName]
	require.NotEmpty(t, pgID1, "Expected protection_group_ids[%s] after Step 1", pgName)

	pvcUIDBytes1, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", "ibm-brs-data-source-connector", "get", "pvc", "-o", "jsonpath={.items[0].metadata.uid}").CombinedOutput() // #nosec G204
	require.NoError(t, err, "Failed to read DSC PVC UID after Step 1: %s", string(pvcUIDBytes1))
	pvcUID1 := strings.TrimSpace(string(pvcUIDBytes1))
	require.NotEmpty(t, pvcUID1, "Expected non-empty DSC PVC UID after Step 1")

	// Step 2: In-place DSC chart upgrade + scale 1->3 + pause PG + add nsB
	tfOpts.Vars = buildVars(chartNew, 3, 3, true, []string{nsA, nsB})
	terraform.ApplyContext(t, context.Background(), tfOpts)

	pgIDsStep2 := terraform.OutputMapContext(t, context.Background(), tfOpts, "protection_group_ids")
	assert.Equal(t, pgID1, pgIDsStep2[pgName], "Expected PG ID to remain unchanged (in-place update) after pausing and adding namespace")

	pvcUIDBytes2, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", "ibm-brs-data-source-connector", "get", "pvc", "-o", "jsonpath={.items[0].metadata.uid}").CombinedOutput() // #nosec G204
	require.NoError(t, err, "Failed to read DSC PVC UID after Step 2: %s", string(pvcUIDBytes2))
	assert.Equal(t, pvcUID1, strings.TrimSpace(string(pvcUIDBytes2)), "Expected DSC PVC UID to survive in-place Helm upgrade without PVC loss")

	// Step 3: Unpause PG + remove nsB back to [nsA]
	tfOpts.Vars = buildVars(chartNew, 3, 3, false, []string{nsA})
	terraform.ApplyContext(t, context.Background(), tfOpts)

	pgIDsStep3 := terraform.OutputMapContext(t, context.Background(), tfOpts, "protection_group_ids")
	assert.Equal(t, pgID1, pgIDsStep3[pgName], "Expected PG ID to remain unchanged after unpausing and removing namespace")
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
  storageClassName: ibmc-vpc-block-5iops-tier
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
          image: registry.access.redhat.com/ubi9/ubi-minimal:latest
          command:
            - /bin/sh
            - -c
            - "if [ ! -f /data/version.txt ]; then echo '%[2]s' > /data/version.txt; fi && sleep infinity"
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
`, sourceNS, v1Marker)

	applyCmd := exec.Command("kubectl", "--kubeconfig", kubeconfig, "apply", "-f", "-") // #nosec G204
	applyCmd.Stdin = strings.NewReader(pitManifest)
	out, err := applyCmd.CombinedOutput()
	require.NoError(t, err, "Failed to seed point-in-time workload in %s: %s", sourceNS, string(out))
	defer func() {
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", restoredNS, "--ignore-not-found").Run() // #nosec G204
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", sourceNS, "--ignore-not-found").Run()   // #nosec G204
	}()

	out, err = exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", sourceNS, "rollout", "status", "deployment/pit-app", "--timeout=300s").CombinedOutput() // #nosec G204
	require.NoError(t, err, "Source pit-app deployment did not become ready: %s", string(out))

	tempRepoDir, err := files.CopyTerraformFolderToTemp("..", prefix)
	require.NoError(t, err, "Failed to copy repository to temp folder")
	daDir := filepath.Join(tempRepoDir, fullyConfigurableTerraformDir)
	scriptsDir := filepath.Join(tempRepoDir, "scripts")

	policyName := fmt.Sprintf("%s-pit-policy", prefix)
	pgName := fmt.Sprintf("%s-pit-pg", prefix)

	tfOpts := terraform.WithDefaultRetryableErrors(t, &terraform.Options{
		TerraformDir: daDir,
		Vars: map[string]interface{}{
			"ibmcloud_api_key":                    apiKey, // pragma: allowlist secret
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
			"source_cluster_config_endpoint_type": "private",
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
	})
	defer terraform.DestroyContext(t, context.Background(), tfOpts)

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

	runBackupAndGetSnapshot := func() string {
		trigCmd := exec.Command(filepath.Join(scriptsDir, "trigger_backup_run.sh"), brsURL, brsTenant, "public", brsGUID, pgID) // #nosec G204
		trigCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                          // pragma: allowlist secret
		trigOut, trigErr := trigCmd.CombinedOutput()
		require.NoError(t, trigErr, "trigger_backup_run.sh failed: %s", string(trigOut))

		waitCmd := exec.Command(filepath.Join(scriptsDir, "wait_for_backup_run.sh"), brsURL, brsTenant, "public", brsGUID, pgID, "45", "30") // #nosec G204
		waitCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                                       // pragma: allowlist secret
		waitOut, waitErr := waitCmd.Output()
		require.NoError(t, waitErr, "wait_for_backup_run.sh failed: %s", string(waitOut))

		var res struct {
			SnapshotID string `json:"snapshot_id"`
		}
		require.NoError(t, json.Unmarshal(waitOut, &res), "Failed to parse wait_for_backup_run.sh JSON: %s", string(waitOut))
		require.NotEmpty(t, res.SnapshotID, "Expected non-empty snapshot_id")
		return res.SnapshotID
	}

	// Backup #1 (captures v1-initial-state)
	snapshotID1 := runBackupAndGetSnapshot()

	// Mutate data on the live PVC to v2-mutated-state
	mutOut, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", sourceNS, "exec", "deployment/pit-app", "--", "sh", "-c", fmt.Sprintf("echo '%s' > /data/version.txt", v2Marker)).CombinedOutput() // #nosec G204
	require.NoError(t, err, "Failed to mutate data before incremental backup #2: %s", string(mutOut))

	// Backup #2 (incremental backup capturing v2-mutated-state)
	snapshotID2 := runBackupAndGetSnapshot()
	require.NotEqual(t, snapshotID1, snapshotID2, "Expected incremental backup #2 to produce a distinct snapshot ID")

	// Trigger point-in-time recovery specifically from Snapshot #1
	recCmd := exec.Command(filepath.Join(scriptsDir, "trigger_recovery.sh"), brsURL, brsTenant, "public", brsGUID, pgID, snapshotID1, fmt.Sprintf("pit-v1-%s", prefix), "pit-v1-", "") // #nosec G204
	recCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                                                                                      // pragma: allowlist secret
	recOut, err := recCmd.Output()
	require.NoError(t, err, "trigger_recovery.sh for snapshot #1 failed: %s", string(recOut))
	lines := strings.Split(strings.TrimSpace(string(recOut)), "\n")
	recoveryID := strings.TrimSpace(lines[len(lines)-1])
	require.NotEmpty(t, recoveryID, "Expected non-empty recovery_id from trigger_recovery.sh")

	waitRecCmd := exec.Command(filepath.Join(scriptsDir, "wait_for_recovery_completion.sh"), brsURL, brsTenant, "public", brsGUID, recoveryID, "30", "30") // #nosec G204
	waitRecCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                                                      // pragma: allowlist secret
	waitRecOut, err := waitRecCmd.CombinedOutput()
	require.NoError(t, err, "wait_for_recovery_completion.sh failed: %s", string(waitRecOut))

	// Verify restored pod in pit-v1-<sourceNS> contains v1-initial-state (NOT v2-mutated-state)
	out, err = exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "rollout", "status", "deployment/pit-app", "--timeout=300s").CombinedOutput() // #nosec G204
	require.NoError(t, err, "Restored pit-app deployment did not become ready in %s: %s", restoredNS, string(out))

	restoredData, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "exec", "deployment/pit-app", "--", "cat", "/data/version.txt").CombinedOutput() // #nosec G204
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

	tarIncludePatterns, recurseErr := getTarIncludePatternsRecursively("..", excludeDirs, includeFiletypes)
	require.NoError(t, recurseErr, "Schematic Test had unexpected error traversing directory tree")

	prefix := fmt.Sprintf("ocp-kms-%s", strings.ToLower(random.UniqueID()))
	existingTerraformOptions := setupTerraform(t, prefix, "./resources", map[string]interface{}{
		"enable_kms_encryption": true,
	})
	defer cleanupTerraform(t, existingTerraformOptions, prefix)

	clusterID := terraform.OutputContext(t, context.Background(), existingTerraformOptions, "workload_cluster_id")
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
volumeBindingMode: WaitForFirstConsumer
reclaimPolicy: Delete
parameters:
  profile: 5iops-tier
  encrypted: "true"
  encryptionKey: "%[2]s"
  csi.storage.k8s.io/fstype: ext4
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
          image: registry.access.redhat.com/ubi9/ubi-minimal:latest
          command:
            - /bin/sh
            - -c
            - "echo '%[4]s' > /data/secret.txt && sleep infinity"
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
`, scName, kmsKeyCRN, sourceNS, markerValue)

	applyCmd := exec.Command("kubectl", "--kubeconfig", kubeconfig, "apply", "-f", "-") // #nosec G204
	applyCmd.Stdin = strings.NewReader(kmsManifest)
	out, err := applyCmd.CombinedOutput()
	require.NoError(t, err, "Failed to seed KMS-encrypted workload in %s: %s", sourceNS, string(out))
	defer func() {
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", restoredNS, "--ignore-not-found").Run() // #nosec G204
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", sourceNS, "--ignore-not-found").Run()   // #nosec G204
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "storageclass", scName, "--ignore-not-found").Run()  // #nosec G204
	}()

	out, err = exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", sourceNS, "rollout", "status", "deployment/kms-app", "--timeout=360s").CombinedOutput() // #nosec G204
	require.NoError(t, err, "Source kms-app deployment did not become ready: %s", string(out))

	options := testschematic.TestSchematicOptionsDefault(&testschematic.TestSchematicOptions{
		Testing:               t,
		Prefix:                "fc-kms",
		TarIncludePatterns:    tarIncludePatterns,
		TemplateFolder:        fullyConfigurableTerraformDir,
		Tags:                  []string{"test-schematic"},
		DeleteWorkspaceOnFail: false,
	})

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
	options.IgnoreUpdates = testhelper.Exemptions{
		List: []string{
			"module.source_cluster_prep.helm_release.data_source_connector[0]",
			"module.protect_cluster.terraform_data.wait_before_helm_destroy[0]",
			"module.source_cluster_prep.terraform_data.wait_for_dsc_node_ready[0]",
			"module.source_cluster_prep.terraform_data.purge_stale_dsc_pvc[0]",
			"module.source_cluster_prep.terraform_data.dsc_immutable_values[0]",
			"module.source_cluster_prep.terraform_data.check_existing_registration[0]",
			"module.protect_cluster.terraform_data.wait_for_source_discovery[0]",
		},
	}

	options.PostApplyHook = func(_ *testschematic.TestSchematicOptions) error {
		pvcPhase, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "get", "pvc", "kms-secret-data", "-o", "jsonpath={.status.phase}").CombinedOutput() // #nosec G204
		if err != nil || strings.TrimSpace(string(pvcPhase)) != "Bound" {
			return fmt.Errorf("expected restored KMS PVC kms-secret-data in %s to be Bound, got %q (err=%v)", restoredNS, string(pvcPhase), err)
		}
		pvcSC, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "get", "pvc", "kms-secret-data", "-o", "jsonpath={.spec.storageClassName}").CombinedOutput() // #nosec G204
		if err != nil || strings.TrimSpace(string(pvcSC)) != scName {
			return fmt.Errorf("expected restored PVC storageClassName %q in %s, got %q (err=%v)", scName, restoredNS, string(pvcSC), err)
		}
		if rolloutOut, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "rollout", "status", "deployment/kms-app", "--timeout=360s").CombinedOutput(); err != nil { // #nosec G204
			return fmt.Errorf("restored kms-app deployment did not become ready in %s: %w (%s)", restoredNS, err, string(rolloutOut))
		}
		dataOut, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", restoredNS, "exec", "deployment/kms-app", "--", "cat", "/data/secret.txt").CombinedOutput() // #nosec G204
		if err != nil || !strings.Contains(string(dataOut), markerValue) {
			return fmt.Errorf("expected restored KMS marker %q in %s, got %q (err=%v)", markerValue, restoredNS, string(dataOut), err)
		}
		return nil
	}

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
	excNS := fmt.Sprintf("%s-lbl-exc", prefix)
	const (
		v1Marker = "v1-before-delete"
		v2Marker = "v2-after-restore"
	)

	nsManifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
  labels:
    backup-tier: gold
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: lbl-data
  namespace: %[1]s
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: ibmc-vpc-block-5iops-tier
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
          image: registry.access.redhat.com/ubi9/ubi-minimal:latest
          command:
            - /bin/sh
            - -c
            - "if [ ! -f /data/marker.txt ]; then echo '%[3]s' > /data/marker.txt; fi && sleep infinity"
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
    backup-skip: "true"
`, incNS, excNS, v1Marker)

	applyCmd := exec.Command("kubectl", "--kubeconfig", kubeconfig, "apply", "-f", "-") // #nosec G204
	applyCmd.Stdin = strings.NewReader(nsManifest)
	out, err := applyCmd.CombinedOutput()
	require.NoError(t, err, "Failed to seed labeled namespaces and workload: %s", string(out))
	defer func() {
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", incNS, "--ignore-not-found").Run() // #nosec G204
		_ = exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", excNS, "--ignore-not-found").Run() // #nosec G204
	}()

	out, err = exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", incNS, "rollout", "status", "deployment/lbl-app", "--timeout=300s").CombinedOutput() // #nosec G204
	require.NoError(t, err, "Source lbl-app deployment did not become ready in %s: %s", incNS, string(out))

	origUIDOut, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "get", "namespace", incNS, "-o", "jsonpath={.metadata.uid}").CombinedOutput() // #nosec G204
	require.NoError(t, err, "Failed to read original UID of %s: %s", incNS, string(origUIDOut))
	origUID := strings.TrimSpace(string(origUIDOut))
	require.NotEmpty(t, origUID, "Expected non-empty original namespace UID")

	tempRepoDir, err := files.CopyTerraformFolderToTemp("..", prefix)
	require.NoError(t, err, "Failed to copy repository to temp folder")
	daDir := filepath.Join(tempRepoDir, fullyConfigurableTerraformDir)
	scriptsDir := filepath.Join(tempRepoDir, "scripts")

	policyName := fmt.Sprintf("%s-lbl-policy", prefix)
	pgName := fmt.Sprintf("%s-lbl-pg", prefix)

	tfOpts := terraform.WithDefaultRetryableErrors(t, &terraform.Options{
		TerraformDir: daDir,
		Vars: map[string]interface{}{
			"ibmcloud_api_key":                    apiKey, // pragma: allowlist secret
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
			"source_cluster_config_endpoint_type": "private",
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
					},
					"exclude_label_names": [][]string{
						{"backup-skip:true"},
					},
				},
			},
		},
	})
	defer terraform.DestroyContext(t, context.Background(), tfOpts)

	terraform.InitAndApplyContext(t, context.Background(), tfOpts)

	brsGUID := terraform.OutputContext(t, context.Background(), tfOpts, "brs_instance_guid")
	brsTenant := terraform.OutputContext(t, context.Background(), tfOpts, "brs_tenant_id")
	brsCRN := terraform.OutputContext(t, context.Background(), tfOpts, "brs_instance_crn")
	pgIDs := terraform.OutputMapContext(t, context.Background(), tfOpts, "protection_group_ids")
	pgID := pgIDs[pgName]
	require.NotEmpty(t, pgID, "Expected protection_group_ids[%s]", pgName)

	pgParts := strings.Split(pgID, "::")
	apiPgID := pgParts[len(pgParts)-1]

	crnParts := strings.Split(brsCRN, ":")
	require.GreaterOrEqual(t, len(crnParts), 6, "Unexpected BRS CRN format: %s", brsCRN)
	brsURL := fmt.Sprintf("https://%s.%s.backup-recovery.cloud.ibm.com", brsGUID, crnParts[5])

	runBackupAndVerify := func(phase string) string {
		trigCmd := exec.Command(filepath.Join(scriptsDir, "trigger_backup_run.sh"), brsURL, brsTenant, "public", brsGUID, apiPgID) // #nosec G204
		trigCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                             // pragma: allowlist secret
		trigOut, trigErr := trigCmd.CombinedOutput()
		require.NoError(t, trigErr, "[%s] trigger_backup_run.sh failed: %s", phase, string(trigOut))

		waitCmd := exec.Command(filepath.Join(scriptsDir, "wait_for_backup_run.sh"), brsURL, brsTenant, "public", brsGUID, apiPgID, "45", "30") // #nosec G204
		waitCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                                          // pragma: allowlist secret
		waitOut, waitErr := waitCmd.Output()
		require.NoError(t, waitErr, "[%s] wait_for_backup_run.sh failed: %s", phase, string(waitOut))

		var res struct {
			SnapshotID string `json:"snapshot_id"`
		}
		require.NoError(t, json.Unmarshal(waitOut, &res), "[%s] Failed to parse wait_for_backup_run.sh JSON: %s", phase, string(waitOut))
		require.NotEmpty(t, res.SnapshotID, "[%s] Expected non-empty snapshot_id", phase)

		// Inspect latest run object details to verify incNS (not excNS) was backed up
		// with non-zero bytes (catches silent 0-byte [1-10-8] failures after restore).
		inspectScript := fmt.Sprintf(`
set -euo pipefail
source "%s/common_utils.sh"
TOKEN=$(get_iam_token "$IBMCLOUD_API_KEY" "public")
curl -sS -H "Authorization: Bearer ${TOKEN}" -H "X-IBM-Tenant-Id: %s" \
  "%s/v2/data-protect/protection-groups/%s/runs?includeObjectDetails=true&numRuns=1"
`, scriptsDir, brsTenant, brsURL, apiPgID)
		inspCmd := exec.Command("/bin/bash", "-c", inspectScript)                      // #nosec G204
		inspCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey)) // pragma: allowlist secret
		inspOut, inspErr := inspCmd.Output()
		require.NoError(t, inspErr, "[%s] Failed to inspect latest backup run: %s", phase, string(inspOut))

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
				} `json:"objects"`
			} `json:"runs"`
		}
		require.NoError(t, json.Unmarshal(inspOut, &runsResp), "[%s] Failed to parse BRS runs response: %s", phase, string(inspOut))
		require.NotEmpty(t, runsResp.Runs, "[%s] Expected at least 1 backup run", phase)

		foundInc := false
		foundExc := false
		var incBytes int64
		for _, obj := range runsResp.Runs[0].Objects {
			if obj.Object.Name == incNS {
				foundInc = true
				if obj.LocalSnapshotInfo != nil && obj.LocalSnapshotInfo.SnapshotInfo != nil && obj.LocalSnapshotInfo.SnapshotInfo.Stats != nil {
					s := obj.LocalSnapshotInfo.SnapshotInfo.Stats
					incBytes = s.BytesRead + s.BytesWritten + s.LogicalSizeBytes
				}
			}
			if obj.Object.Name == excNS {
				foundExc = true
			}
		}
		assert.True(t, foundInc, "[%s] Expected included namespace %s in backup run objects", phase, incNS)
		assert.False(t, foundExc, "[%s] Expected excluded namespace %s NOT to be in backup run objects", phase, excNS)
		assert.Greater(t, incBytes, int64(0), "[%s] Expected non-zero backup stats for %s (guards against silent 0-byte [1-10-8] failure)", phase, incNS)

		return res.SnapshotID
	}

	// Phase 1 — Initial Backup #1 via kubernetes.io/metadata.name:<incNS>
	snapshotID1 := runBackupAndVerify("backup-1-initial")

	// Phase 2 — Delete incNS completely, then restore it in-place (same name, brand-new UID)
	delOut, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "delete", "namespace", incNS, "--wait=true", "--timeout=300s").CombinedOutput() // #nosec G204
	require.NoError(t, err, "Failed to delete namespace %s before restore: %s", incNS, string(delOut))

	recCmd := exec.Command(filepath.Join(scriptsDir, "trigger_recovery.sh"), brsURL, brsTenant, "public", brsGUID, apiPgID, snapshotID1, fmt.Sprintf("lbl-inplace-%s", prefix), "", "") // #nosec G204
	recCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                                                                                       // pragma: allowlist secret
	recOut, err := recCmd.Output()
	require.NoError(t, err, "trigger_recovery.sh (in-place restore of %s) failed: %s", incNS, string(recOut))
	recLines := strings.Split(strings.TrimSpace(string(recOut)), "\n")
	recoveryID := strings.TrimSpace(recLines[len(recLines)-1])
	require.NotEmpty(t, recoveryID, "Expected non-empty recovery_id from trigger_recovery.sh")

	waitRecCmd := exec.Command(filepath.Join(scriptsDir, "wait_for_recovery_completion.sh"), brsURL, brsTenant, "public", brsGUID, recoveryID, "30", "30") // #nosec G204
	waitRecCmd.Env = append(os.Environ(), fmt.Sprintf("IBMCLOUD_API_KEY=%s", apiKey))                                                                      // pragma: allowlist secret
	waitRecOut, err := waitRecCmd.CombinedOutput()
	require.NoError(t, err, "wait_for_recovery_completion.sh failed: %s", string(waitRecOut))

	// Verify restored namespace has a NEW Kubernetes UID and preserves v1 data
	out, err = exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", incNS, "rollout", "status", "deployment/lbl-app", "--timeout=300s").CombinedOutput() // #nosec G204
	require.NoError(t, err, "Restored lbl-app deployment did not become ready in %s: %s", incNS, string(out))

	restoredUIDOut, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "get", "namespace", incNS, "-o", "jsonpath={.metadata.uid}").CombinedOutput() // #nosec G204
	require.NoError(t, err, "Failed to read restored UID of %s: %s", incNS, string(restoredUIDOut))
	restoredUID := strings.TrimSpace(string(restoredUIDOut))
	assert.NotEqual(t, origUID, restoredUID, "Expected restored namespace %s to have a new Kubernetes UID", incNS)

	restoredData, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", incNS, "exec", "deployment/lbl-app", "--", "cat", "/data/marker.txt").CombinedOutput() // #nosec G204
	require.NoError(t, err, "Failed to read /data/marker.txt from restored pod: %s", string(restoredData))
	assert.Equal(t, v1Marker, strings.TrimSpace(string(restoredData)), "Expected restored PVC to preserve v1-before-delete marker")

	// Mutate data post-restore before running Backup #2
	mutOut, err := exec.Command("kubectl", "--kubeconfig", kubeconfig, "-n", incNS, "exec", "deployment/lbl-app", "--", "sh", "-c", fmt.Sprintf("echo '%s' > /data/marker.txt", v2Marker)).CombinedOutput() // #nosec G204
	require.NoError(t, err, "Failed to mutate data after restore: %s", string(mutOut))

	// Phase 3 — Re-backup on the SAME unchanged label-based PG (no manual repoint!)
	snapshotID2 := runBackupAndVerify("backup-2-post-restore")
	assert.NotEqual(t, snapshotID1, snapshotID2, "Expected post-restore Backup #2 to produce a distinct snapshot ID")
}
