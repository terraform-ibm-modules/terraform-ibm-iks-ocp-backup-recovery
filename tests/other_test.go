// Tests in this file are run in the PR pipeline and the continuous testing pipeline
package test

import (
	"context"
	"fmt"
	"os"
	"strings"
	"sync"
	"testing"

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
		testschematic.TestSchematicTerraformVar{Name: "auto_protect_policy_name", Value: "Basic", DataType: "string"},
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
