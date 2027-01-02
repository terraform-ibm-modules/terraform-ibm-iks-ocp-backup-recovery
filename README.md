# IBM Backup & Recovery for IKS/ROKS with Data Source Connector

[![Stable (With quality checks)](<https://img.shields.io/badge/Status-Stable%20(With%20quality%20checks)-green>)](https://terraform-ibm-modules.github.io/documentation/#/badge-status)
[![latest release](https://img.shields.io/github/v/release/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery?logo=GitHub&sort=semver)](https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/releases/latest)
[![pre-commit](https://img.shields.io/badge/pre--commit-enabled-brightgreen?logo=pre-commit&logoColor=white)](https://github.com/pre-commit/pre-commit)
[![Renovate enabled](https://img.shields.io/badge/renovate-enabled-brightgreen.svg)](https://renovatebot.com/)
[![semantic-release](https://img.shields.io/badge/%20%20%F0%9F%93%A6%F0%9F%9A%80-semantic--release-e10079.svg)](https://github.com/semantic-release/semantic-release)
[![Terraform Registry](https://img.shields.io/badge/terraform-registry-623CE4?logo=terraform)](https://registry.terraform.io/modules/terraform-ibm-modules/iks-ocp-backup-recovery/ibm/latest)

This module deploys the **Data Source Connector (DSC)** via Helm into an **IBM Kubernetes Service (IKS) or Red Hat OpenShift on IBM Cloud** cluster, registers the cluster with **[IBM Backup & Recovery Service](https://cloud.ibm.com/docs/backup-recovery?topic=backup-recovery-data-source-connector-iks-roks)**, and configures **Kubernetes protection groups and recovery operations** (against a BRS instance and policies provisioned via `terraform-ibm-modules/backup-recovery/ibm`).

It automates:

- Dedicated (or shared) DSC worker pool provisioning and zone-aware StorageClass setup
- Helm v3 deployment of the DSC chart (with dynamic BRS connector metadata discovery)
- `brsagent` ServiceAccount, RBAC, and token generation
- Cluster registration with IBM Backup & Recovery Service (including BaaS 7.3.13 `upgrade_mode`, `datamover_service_type`, and DataMover tolerations)
- Protection groups (namespace `label_names` / `label_ids`, `cluster_scoped_resource_inclusion_policy`, quiesce hooks) and optional automated recovery (`restore_hooks`, cross-cluster restore)

## 📖 Protection Group Configuration Guide

For detailed guidance on configuring Kubernetes Protection Groups, including limitations, best practices, and working examples, see:

**[Protection Group Configuration Guide](./docs/PROTECTION_GROUP.md)**

<!-- BEGIN OVERVIEW HOOK -->
## Overview
<ul>
  <li><a href="#terraform-ibm-iks-ocp-backup-recovery">terraform-ibm-iks-ocp-backup-recovery</a></li>
  <li><a href="https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/examples">Examples</a>
    <ul>
      <li>
        <a href="https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/examples/backup-recovery-cross-cluster">Cross-Cluster Backup and Recovery example</a>
        <a href="https://cloud.ibm.com/schematics/workspaces/create?workspace_name=iks-ocp-backup-recovery-backup-recovery-cross-cluster-example&repository=https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/examples/backup-recovery-cross-cluster"><img src="https://img.shields.io/badge/Deploy%20with%20IBM%20Cloud%20Schematics-0f62fe?style=flat&logo=ibm&logoColor=white&labelColor=0f62fe" alt="Deploy with IBM Cloud Schematics" style="height: 16px; vertical-align: text-bottom; margin-left: 5px;"></a>
      </li>
      <li>
        <a href="https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/examples/backup-recovery-with-vpe">Backup and Recovery with VPE (Same-Account) Example</a>
        <a href="https://cloud.ibm.com/schematics/workspaces/create?workspace_name=iks-ocp-backup-recovery-backup-recovery-with-vpe-example&repository=https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/examples/backup-recovery-with-vpe"><img src="https://img.shields.io/badge/Deploy%20with%20IBM%20Cloud%20Schematics-0f62fe?style=flat&logo=ibm&logoColor=white&labelColor=0f62fe" alt="Deploy with IBM Cloud Schematics" style="height: 16px; vertical-align: text-bottom; margin-left: 5px;"></a>
      </li>
      <li>
        <a href="https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/examples/backup-recovery-with-vpe-cross-account">Backup and Recovery with VPE (Cross-Account) Example</a>
        <a href="https://cloud.ibm.com/schematics/workspaces/create?workspace_name=iks-ocp-backup-recovery-backup-recovery-with-vpe-cross-account-example&repository=https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/examples/backup-recovery-with-vpe-cross-account"><img src="https://img.shields.io/badge/Deploy%20with%20IBM%20Cloud%20Schematics-0f62fe?style=flat&logo=ibm&logoColor=white&labelColor=0f62fe" alt="Deploy with IBM Cloud Schematics" style="height: 16px; vertical-align: text-bottom; margin-left: 5px;"></a>
      </li>
      <li>
        <a href="https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/examples/kubernetes">Kubernetes example</a>
        <a href="https://cloud.ibm.com/schematics/workspaces/create?workspace_name=iks-ocp-backup-recovery-kubernetes-example&repository=https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/examples/kubernetes"><img src="https://img.shields.io/badge/Deploy%20with%20IBM%20Cloud%20Schematics-0f62fe?style=flat&logo=ibm&logoColor=white&labelColor=0f62fe" alt="Deploy with IBM Cloud Schematics" style="height: 16px; vertical-align: text-bottom; margin-left: 5px;"></a>
      </li>
      <li>
        <a href="https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/examples/openshift">Openshift example</a>
        <a href="https://cloud.ibm.com/schematics/workspaces/create?workspace_name=iks-ocp-backup-recovery-openshift-example&repository=https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/examples/openshift"><img src="https://img.shields.io/badge/Deploy%20with%20IBM%20Cloud%20Schematics-0f62fe?style=flat&logo=ibm&logoColor=white&labelColor=0f62fe" alt="Deploy with IBM Cloud Schematics" style="height: 16px; vertical-align: text-bottom; margin-left: 5px;"></a>
      </li>
    </ul>
    ℹ️ Ctrl/Cmd+Click or right-click on the Schematics deploy button to open in a new tab.
  </li>
  <li><a href="https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/solutions">Deployable Architectures</a>
    <ul>
      <li><a href="https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/solutions/fully-configurable">Cloud automation for OpenShift workloads Backup Recovery (Fully configurable)</a></li>
    </ul>
  </li>
  <li><a href="#contributing">Contributing</a></li>
</ul>
<!-- END OVERVIEW HOOK -->

## terraform-ibm-iks-ocp-backup-recovery

### Usage

```hcl
# ############################################################################
# Init cluster config for helm and kubernetes providers
# ############################################################################

data "ibm_container_cluster_config" "cluster_config" {
  cluster_name_id = "xxxxxxxxx" # replace with cluster ID or name
  admin           = true
}

# ############################################################################
# Configure providers (Helm v3 syntax)
# ############################################################################

provider "ibm" {
  ibmcloud_api_key = var.ibmcloud_api_key # pragma: allowlist secret
  region           = var.region
}

provider "helm" {
  kubernetes = {
    host                   = data.ibm_container_cluster_config.cluster_config.host
    client_certificate     = base64decode(data.ibm_container_cluster_config.cluster_config.admin_certificate)
    client_key             = base64decode(data.ibm_container_cluster_config.cluster_config.admin_key)
    cluster_ca_certificate = base64decode(data.ibm_container_cluster_config.cluster_config.ca_certificate)
  }
}

provider "kubernetes" {
  host                   = data.ibm_container_cluster_config.cluster_config.host
  client_certificate     = base64decode(data.ibm_container_cluster_config.cluster_config.admin_certificate)
  client_key             = base64decode(data.ibm_container_cluster_config.cluster_config.admin_key)
  cluster_ca_certificate = base64decode(data.ibm_container_cluster_config.cluster_config.ca_certificate)
}

# ############################################################################
# Create or reference BRS instance, connection, and policies
# ############################################################################

module "brs_instance" {
  source  = "terraform-ibm-modules/backup-recovery/ibm"
  version = "2.0.1"

  region                    = var.region
  resource_group_id         = var.resource_group_id
  ibmcloud_api_key          = var.ibmcloud_api_key # pragma: allowlist secret
  existing_brs_instance_crn = var.existing_brs_instance_crn
  create_new_instance       = false
  connection_name           = "my-cluster-connection"
  connection_env_type       = "kRoksVpc"
  endpoint_type             = "public"
  policies = [{
    name              = "daily-with-monthly-retention"
    create_new_policy = true
    schedule = {
      unit          = "Hours"
      hour_schedule = { frequency = 24 }
    }
    retention = {
      duration = 4
      unit     = "Weeks"
    }
  }]
}

# ############################################################################
# Deploy DSC, register cluster, and protect workloads
# ############################################################################

module "backup_recovery" {
  source  = "terraform-ibm-modules/iks-ocp-backup-recovery/ibm"
  version = "X.Y.Z" # Replace "X.Y.Z" with a release version to lock into a specific release

  ibmcloud_api_key          = var.ibmcloud_api_key # pragma: allowlist secret
  cluster_id                = "xxxxxxx" # replace with ID of the cluster
  cluster_resource_group_id = var.resource_group_id
  kube_type                 = "openshift" # or "kubernetes" for IKS
  connection_env_type       = "kRoksVpc"  # or "kIksVpc" / "kRoksClassic" / "kIksClassic"

  # --- BRS Prerequisite Inputs (from module.brs_instance) ---
  brs_endpoint_type        = "public" # or "private"
  brs_instance_guid        = module.brs_instance.brs_instance_guid
  brs_instance_crn         = module.brs_instance.brs_instance_crn
  brs_tenant_id            = module.brs_instance.tenant_id
  brs_connection_id        = module.brs_instance.connection_id
  brs_registration_token   = module.brs_instance.registration_token
  brs_instance_public_url  = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.public"])
  brs_instance_private_url = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.private"])
  resolved_policy_ids      = module.brs_instance.resolved_policy_ids
  brs_connector_metadata   = module.brs_instance.brs_connector_metadata

  # --- Protection Groups ---
  enable_auto_protect = false
  protection_groups = [{
    name        = "production-backup"
    policy_name = "daily-with-monthly-retention"
    objects     = [{ name = "production-namespace" }]
  }]
}
```

#### Single-Shot Backup and Recovery Example

This module supports **automatic recovery** (`deployment_mode = "full_backup_recovery"`) that triggers a backup, polls for completion, and runs configured `recoveries` in the same `terraform apply`:

```hcl
module "backup_recovery" {
  source  = "terraform-ibm-modules/iks-ocp-backup-recovery/ibm"
  version = "X.Y.Z"

  # ... cluster and BRS prerequisite inputs (see Usage above) ...

  # Protection groups define what to back up
  enable_auto_protect = false
  protection_groups = [{
    name        = "production-backup"
    policy_name = "daily-with-monthly-retention"
    objects     = [{ name = "production-namespace" }]
  }]

  # Enable automatic backup + recovery
  deployment_mode                 = "full_backup_recovery"
  recovery_mode                   = "same-cluster" # or "cross-cluster"
  backup_run_poll_timeout_minutes = 30             # minutes to wait for initial backup

  # Recovery operations (triggered automatically after backup completes)
  recoveries = [{
    name                 = "restore-production-namespace"
    snapshot_environment = "kKubernetes"
    kubernetes_params = {
      recovery_action = "RecoverNamespaces"
      objects = [{
        snapshot_id           = "latest" # Uses latest snapshot automatically
        protection_group_name = "production-backup"
      }]
    }
  }]
}
```

#### Cross-Cluster Recovery

To restore backups from a source cluster to a different pre-registered target cluster, set `recovery_mode = "cross-cluster"` along with `target_cluster_id`, `target_cluster_resource_group_id`, and `recover_to_new_source = true` (or use `solutions/fully-configurable` / `examples/backup-recovery-cross-cluster` for full end-to-end two-cluster orchestration):

```hcl
module "backup_recovery" {
  source  = "terraform-ibm-modules/iks-ocp-backup-recovery/ibm"
  version = "X.Y.Z"

  # ... source cluster and BRS prerequisite inputs ...

  deployment_mode                  = "full_backup_recovery"
  recovery_mode                    = "cross-cluster"
  target_cluster_id                = "target-cluster-id"
  target_cluster_resource_group_id = "target-rg-id"
  backup_run_poll_timeout_minutes  = 45

  enable_auto_protect = false
  protection_groups = [{
    name        = "production-backup"
    policy_name = "daily-with-monthly-retention"
    objects     = [{ name = "production-namespace" }]
  }]

  recoveries = [{
    name                 = "restore-to-target-cluster"
    snapshot_environment = "kKubernetes"
    kubernetes_params = {
      recovery_action = "RecoverNamespaces"
      objects = [{
        protection_group_name = "production-backup"
        snapshot_id           = "latest"
      }]
      recover_namespace_params = {
        kubernetes_target_params = {
          recover_to_new_source = true
          new_source_id         = 123456 # numeric BRS source ID of the target cluster
        }
      }
    }
  }]
}
```

**Important Notes for Cross-Cluster Recovery:**

- Target cluster must be pre-registered with the same BRS instance
- Target cluster must have the Data Source Connector installed
- Ensure target cluster has sufficient resources and compatible StorageClasses for the restored workloads

#### Backup-Only Mode (Default)

By default, `deployment_mode = "backup_only"` deploys the DSC, registers the cluster, and creates protection groups without triggering automatic recovery. To run recovery later, switch `deployment_mode = "full_backup_recovery"` and provide `recoveries`.

### Required IAM Access Policies

You need the following permissions to run this module:

- **Backup & Recovery** service
  - `Editor` / `Administrator` platform access (and `Manager` service access for BRS data-plane operations)
- **Kubernetes Service**
  - `Editor` / `Administrator` platform access and `Manager` service access on the target cluster(s)
- **Kubernetes Service**
  - `Editor` platform access

<!-- BEGINNING OF PRE-COMMIT-TERRAFORM DOCS HOOK -->
### Requirements

| Name | Version |
| ---- | ------- |
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | >= 1.9.0 |
| <a name="requirement_helm"></a> [helm](#requirement\_helm) | >=3.1.0, <4.0.0 |
| <a name="requirement_ibm"></a> [ibm](#requirement\_ibm) | >= 2.12.0, < 3.0.0 |
| <a name="requirement_kubernetes"></a> [kubernetes](#requirement\_kubernetes) | >=3.0.1, <4.0.0 |
| <a name="requirement_time"></a> [time](#requirement\_time) | >=0.12.1, <1.0.0 |

### Modules

No modules.

### Resources

| Name | Type |
| ---- | ---- |
| [helm_release.data_source_connector](https://registry.terraform.io/providers/hashicorp/helm/latest/docs/resources/release) | resource |
| [ibm_backup_recovery.recover_snapshot](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/backup_recovery) | resource |
| [ibm_backup_recovery_kubernetes_component_upgrade_action.component_upgrade](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/backup_recovery_kubernetes_component_upgrade_action) | resource |
| [ibm_backup_recovery_protection_group.protection_group](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/backup_recovery_protection_group) | resource |
| [ibm_backup_recovery_source_registration.source_registration](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/backup_recovery_source_registration) | resource |
| [ibm_container_vpc_worker_pool.data_source_connector](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/container_vpc_worker_pool) | resource |
| [ibm_container_worker_pool.data_source_connector](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/container_worker_pool) | resource |
| [ibm_container_worker_pool_zone_attachment.data_source_connector](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/container_worker_pool_zone_attachment) | resource |
| [ibm_resource_tag.cluster_brs_tag](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/resource_tag) | resource |
| [kubernetes_cluster_role_binding_v1.brsagent_admin](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/cluster_role_binding_v1) | resource |
| [kubernetes_manifest.dsc_block_sc](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/manifest) | resource |
| [kubernetes_namespace_v1.dsc_namespace](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/namespace_v1) | resource |
| [kubernetes_secret_v1.brsagent_token](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/secret_v1) | resource |
| [kubernetes_service_account_v1.brsagent](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/service_account_v1) | resource |
| [terraform_data.brs_source_deregistration_wait](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.cancel_pg_runs](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.check_existing_registration](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.delete_auto_protect_pg](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.dsc_immutable_values](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.install_dependencies](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.install_destroy_dependencies](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.patch_datamover_tolerations](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.purge_dsc_pvc_on_destroy](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.purge_stale_dsc_pvc](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.trigger_backup_run](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.wait_before_helm_destroy](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.wait_for_backup_run](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.wait_for_dsc_node_ready](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [terraform_data.wait_for_source_discovery](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [time_sleep.wait_for_dsc_stabilization](https://registry.terraform.io/providers/hashicorp/time/latest/docs/resources/sleep) | resource |
| [time_sleep.wait_for_pg_registration](https://registry.terraform.io/providers/hashicorp/time/latest/docs/resources/sleep) | resource |
| [ibm_backup_recovery_connectors_metadata.connectors_metadata](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/backup_recovery_connectors_metadata) | data source |
| [ibm_backup_recovery_protection_group_runs.backup_runs](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/backup_recovery_protection_group_runs) | data source |
| [ibm_backup_recovery_protection_sources.sources](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/backup_recovery_protection_sources) | data source |
| [ibm_container_cluster.classic_cluster](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/container_cluster) | data source |
| [ibm_container_cluster_config.cluster_config](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/container_cluster_config) | data source |
| [ibm_container_vpc_cluster.vpc_cluster](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/container_vpc_cluster) | data source |
| [ibm_container_vpc_worker_pool.pool](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/container_vpc_worker_pool) | data source |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| <a name="input_add_cluster_tags"></a> [add\_cluster\_tags](#input\_add\_cluster\_tags) | Whether to add BRS tags to the cluster. Set to false if you manage cluster tags externally to avoid drift. When false, you should manually add the tags 'brs-region:<region>' and 'brs-guid:<guid>' to your cluster. | `bool` | `true` | no |
| <a name="input_approve_kubernetes_component_upgrade"></a> [approve\_kubernetes\_component\_upgrade](#input\_approve\_kubernetes\_component\_upgrade) | When true, creates an `ibm_backup_recovery_kubernetes_component_upgrade_action` resource with `action = "Approve"` to approve pending Kubernetes component upgrades for sources registered with `upgrade_mode = "kAlwaysAsk"`. Note: this is a one-shot action resource in Terraform state; to approve subsequent upgrades later, toggle this flag or taint/replace the resource. | `bool` | `false` | no |
| <a name="input_auto_protect_policy_name"></a> [auto\_protect\_policy\_name](#input\_auto\_protect\_policy\_name) | Name of an existing protection policy to use for auto-protect. Defaults to 'Basic', which is the out-of-the-box policy shipped with every BRS instance. The policy must already exist in the BRS instance. Only relevant when `enable_auto_protect` is `true` and `deployment_mode` is 'backup\_only' or 'full\_backup\_recovery'. | `string` | `"Basic"` | no |
| <a name="input_backup_run_poll_interval_seconds"></a> [backup\_run\_poll\_interval\_seconds](#input\_backup\_run\_poll\_interval\_seconds) | Polling interval in seconds when waiting for the first restorable backup run. | `number` | `30` | no |
| <a name="input_backup_run_poll_timeout_minutes"></a> [backup\_run\_poll\_timeout\_minutes](#input\_backup\_run\_poll\_timeout\_minutes) | Maximum time in minutes to poll for the first restorable backup run when recovery is enabled in a single apply. | `number` | `45` | no |
| <a name="input_brs_connection_id"></a> [brs\_connection\_id](#input\_brs\_connection\_id) | Connection ID of the BRS data-source connection. Provided by the DA or example that owns the BRS instance. | `string` | `null` | no |
| <a name="input_brs_connector_metadata"></a> [brs\_connector\_metadata](#input\_brs\_connector\_metadata) | Optional list of Kubernetes connector metadata entries from `data.ibm_backup_recovery_connectors_metadata` (e.g. `module.brs_instance.brs_connector_metadata`). When provided, avoids re-querying `connectors_metadata` inside this module so chart version discovery is resolved alongside the BRS instance. | <pre>list(object({<br/>    k8s_platform_type = string<br/>    helm_chart_oci_ref = optional(list(object({<br/>      digest        = optional(string)<br/>      namespace     = optional(string)<br/>      registry_host = optional(string)<br/>      repository    = optional(string)<br/>      tag           = optional(string)<br/>    })))<br/>    helm_install_cmd = optional(string)<br/>  }))</pre> | `null` | no |
| <a name="input_brs_endpoint_type"></a> [brs\_endpoint\_type](#input\_brs\_endpoint\_type) | The endpoint type to use when connecting to the Backup and Recovery service for Terraform provider operations and script calls. Allowed values are 'public' or 'private'. When a BRS VPE Gateway is active and this is set to 'private', the DSC pods reach BRS over the Virtual Private Endpoint Gateway (VPE) instead of the IBM Cloud Service Endpoint (CSE) — the BRS endpoint URL is automatically overridden to the VPE DNS hostname inside the cluster VPC. | `string` | `"private"` | no |
| <a name="input_brs_instance_crn"></a> [brs\_instance\_crn](#input\_brs\_instance\_crn) | CRN of the BRS service instance. Provided by the DA or example that owns the BRS instance. | `string` | `null` | no |
| <a name="input_brs_instance_guid"></a> [brs\_instance\_guid](#input\_brs\_instance\_guid) | GUID of the BRS service instance. Provided by the DA or example that owns the BRS instance. | `string` | `null` | no |
| <a name="input_brs_instance_private_url"></a> [brs\_instance\_private\_url](#input\_brs\_instance\_private\_url) | Private endpoint URL of the BRS instance (without scheme). Provided by the DA or example that owns the BRS instance. | `string` | `null` | no |
| <a name="input_brs_instance_public_url"></a> [brs\_instance\_public\_url](#input\_brs\_instance\_public\_url) | Public endpoint URL of the BRS instance (without scheme). Provided by the DA or example that owns the BRS instance. | `string` | `null` | no |
| <a name="input_brs_registration_token"></a> [brs\_registration\_token](#input\_brs\_registration\_token) | Registration token used to register the DSC with the BRS instance. Provided by the DA or example that owns the BRS instance. | `string` | `null` | no |
| <a name="input_brs_service_type"></a> [brs\_service\_type](#input\_brs\_service\_type) | The IBM Cloud service name for the Backup and Recovery instance. Use the default `backup-recovery` for production. Set to `backup-recovery-tests` to provision or connect against the test-environment service. | `string` | `"backup-recovery"` | no |
| <a name="input_brs_tenant_id"></a> [brs\_tenant\_id](#input\_brs\_tenant\_id) | Tenant ID of the BRS instance. Provided by the DA or example that owns the BRS instance. | `string` | `null` | no |
| <a name="input_brsagent_token"></a> [brsagent\_token](#input\_brsagent\_token) | brsagent service account token. Required when execution\_stage = 'brs\_management' and the DSC was deployed in a separate module invocation (e.g. cross-account split). Pass the value of the cluster\_prep module's brsagent\_token output here. When null, the token is read from the kubernetes\_secret\_v1.brsagent\_token resource created within this module invocation. | `string` | `null` | no |
| <a name="input_cluster_config_endpoint_type"></a> [cluster\_config\_endpoint\_type](#input\_cluster\_config\_endpoint\_type) | The type of endpoint to use for the cluster config access: `default`, `private`, `vpe`, or `link`. The `default` value uses the default endpoint of the cluster. | `string` | `"default"` | no |
| <a name="input_cluster_crn"></a> [cluster\_crn](#input\_cluster\_crn) | The CRN of the cluster. When provided, the `ibm_container_vpc_cluster` / `ibm_container_cluster` data source is not queried for the CRN. Required alongside `cluster_endpoint` when running `execution_stage = "brs_management"` with a provider that cannot access the source cluster (e.g. cross-account deployments). | `string` | `null` | no |
| <a name="input_cluster_endpoint"></a> [cluster\_endpoint](#input\_cluster\_endpoint) | The cluster API endpoint URL (e.g. `https://…:port`). When provided, the `ibm_container_vpc_cluster` / `ibm_container_cluster` data source is not queried for the endpoint. Required when running `execution_stage = "brs_management"` with a provider that cannot access the source cluster (e.g. cross-account deployments). | `string` | `null` | no |
| <a name="input_cluster_id"></a> [cluster\_id](#input\_cluster\_id) | The ID of the cluster designated for backup and recovery. | `string` | n/a | yes |
| <a name="input_cluster_resource_group_id"></a> [cluster\_resource\_group\_id](#input\_cluster\_resource\_group\_id) | Resource group ID the cluster is deployed in. | `string` | n/a | yes |
| <a name="input_connection_env_type"></a> [connection\_env\_type](#input\_connection\_env\_type) | Connection environment type to determine the required parameters for creating a new connection. Must be consistent with `kube_type` (use `kIks*` for `kubernetes`, `kRoks*` for `openshift`). Allowed values are 'kIksVpc', 'kRoksVpc', 'kRoksClassic', and 'kIksClassic'. | `string` | n/a | yes |
| <a name="input_create_dsc_worker_pool"></a> [create\_dsc\_worker\_pool](#input\_create\_dsc\_worker\_pool) | Set to `true` to create a dedicated worker pool for the Data Source Connector. For VPC clusters, one pool per zone is created using `ibm_container_vpc_worker_pool`, distributing `dsc_replicas` nodes across zones. For Classic clusters, a single pool (`ibm_container_worker_pool`) is created with one node per zone; zones are attached via `ibm_container_worker_pool_zone_attachment` using the VLANs of the default pool, up to `dsc_worker_pool_zones` zones. If set to `false`, the connector is deployed on existing worker nodes. | `bool` | `true` | no |
| <a name="input_datamover_hostport_number"></a> [datamover\_hostport\_number](#input\_datamover\_hostport\_number) | Host port the datamover DaemonSet listens on. Defaults to `33769`. Only used when `datamover_service_type` is `kHostPort`; ignored for the other service types. If you change it, make sure network policies and security groups allow traffic from the Data Source Connector to this port on the worker nodes. | `number` | `33769` | no |
| <a name="input_datamover_service_type"></a> [datamover\_service\_type](#input\_datamover\_service\_type) | Service type used for datamover communication during source registration. Allowed values are `kHostPort` (default, recommended), `kNodePort`, `kLoadBalancer` and `kClusterIp`. | `string` | `"kHostPort"` | no |
| <a name="input_datamover_tolerations"></a> [datamover\_tolerations](#input\_datamover\_tolerations) | Custom tolerations to apply to the cohesity-dm Data Mover DaemonSet deployed by BRS. This allows the data mover to schedule onto tainted worker nodes (e.g., GPU pools, database pools, dedicated pools) so that workloads on those nodes can be backed up. Defaults to `[{ operator = "Exists" }]` to tolerate all taints across the cluster. Set to `[]` to disable patching. | <pre>list(object({<br/>    key      = optional(string)<br/>    operator = optional(string, "Equal")<br/>    value    = optional(string)<br/>    effect   = optional(string)<br/>  }))</pre> | <pre>[<br/>  {<br/>    "operator": "Exists"<br/>  }<br/>]</pre> | no |
| <a name="input_deployment_mode"></a> [deployment\_mode](#input\_deployment\_mode) | Deployment mode to control what components are deployed:<br/>- 'backup\_only' (default): Registers source cluster with BRS, configures protection groups. No target cluster, no recovery.<br/>- 'connected\_component': Registers both source + target clusters with BRS for cluster connection setup only. No backup or recovery triggered.<br/>- 'full\_backup\_recovery': End-to-end: registers clusters, triggers on-demand backup, waits for completion, executes recovery to validate. | `string` | `"backup_only"` | no |
| <a name="input_dsc_chart_uri"></a> [dsc\_chart\_uri](#input\_dsc\_chart\_uri) | The full OCI registry URI for the Data Source Connector Helm chart, including the digest. If not specified, the chart URI is dynamically discovered from `brs_connector_metadata` or the Backup & Recovery Service connectors metadata. | `string` | `null` | no |
| <a name="input_dsc_helm_timeout"></a> [dsc\_helm\_timeout](#input\_dsc\_helm\_timeout) | Timeout in seconds for the Data Source Connector Helm deployment. | `number` | `7200` | no |
| <a name="input_dsc_name"></a> [dsc\_name](#input\_dsc\_name) | Release name for the Data Source Connector Helm deployment. | `string` | `"dsc"` | no |
| <a name="input_dsc_namespace"></a> [dsc\_namespace](#input\_dsc\_namespace) | The cluster namespace where the Data Source Connector will be installed. Will be created if it does not exist. | `string` | `"ibm-brs-data-source-connector"` | no |
| <a name="input_dsc_pod_cpu_limits"></a> [dsc\_pod\_cpu\_limits](#input\_dsc\_pod\_cpu\_limits) | CPU limit for each Data Source Connector pod (e.g., '4', '8'). Should match or exceed the worker node's available CPU. | `string` | `"4"` | no |
| <a name="input_dsc_pod_cpu_requests"></a> [dsc\_pod\_cpu\_requests](#input\_dsc\_pod\_cpu\_requests) | CPU request for each Data Source Connector pod (e.g., '2', '4'). This is the guaranteed CPU allocation. | `string` | `"2"` | no |
| <a name="input_dsc_pod_memory_limits"></a> [dsc\_pod\_memory\_limits](#input\_dsc\_pod\_memory\_limits) | Memory limit for each Data Source Connector pod (e.g., '8Gi', '16Gi'). Should match or exceed the worker node's available memory. | `string` | `"8Gi"` | no |
| <a name="input_dsc_pod_memory_requests"></a> [dsc\_pod\_memory\_requests](#input\_dsc\_pod\_memory\_requests) | Memory request for each Data Source Connector pod (e.g., '5Gi', '10Gi'). This is the guaranteed memory allocation. | `string` | `"5Gi"` | no |
| <a name="input_dsc_replicas"></a> [dsc\_replicas](#input\_dsc\_replicas) | Number of Data Source Connector pods to run.<br/>Recommended values:<br/>  • 3 – for high availability across multiple nodes/zones (strongly recommended in production)<br/>  • 1 – only for dev/test or single-node clusters | `number` | `1` | no |
| <a name="input_dsc_storage_class"></a> [dsc\_storage\_class](#input\_dsc\_storage\_class) | Storage class to use for the Data Source Connector persistent volume. By default, it uses 'ibmc-vpc-block-metro-5iops-tier' for VPC clusters and 'ibmc-block-silver' for Classic clusters. | `string` | `null` | no |
| <a name="input_dsc_worker_pool_flavor"></a> [dsc\_worker\_pool\_flavor](#input\_dsc\_worker\_pool\_flavor) | The machine flavor for the Data Source Connector worker pool. Defaults to `bxf.4x16` for VPC clusters and `b3c.4x16` for classic clusters when left at the default. Override with any compatible flavor for the cluster type (e.g. `bxf.8x32` for VPC, `b3c.8x32` for classic). | `string` | `"bxf.4x16"` | no |
| <a name="input_dsc_worker_pool_zones"></a> [dsc\_worker\_pool\_zones](#input\_dsc\_worker\_pool\_zones) | Number of zones to create worker pools in. Defaults to 1 for single-zone deployments. Set to 2 or 3 for multi-zone high availability. Must be between 1 and 3. | `number` | `1` | no |
| <a name="input_enable_auto_protect"></a> [enable\_auto\_protect](#input\_enable\_auto\_protect) | Enable auto-protect during the initial cluster registration. This must be set to `true` on the first run; toggling it from `false` to `true` later is not supported by the underlying API and will not retroactively create the protection group. | `bool` | `true` | no |
| <a name="input_enable_backup_and_recovery"></a> [enable\_backup\_and\_recovery](#input\_enable\_backup\_and\_recovery) | When true, triggers on-demand backup runs, polls for completion, and executes recovery snapshots. In 'custom' stage, this flag is evaluated directly. | `bool` | `true` | no |
| <a name="input_enable_brs_registration"></a> [enable\_brs\_registration](#input\_enable\_brs\_registration) | When true, registers the cluster as a protection source in the BRS instance and waits for discovery. In 'custom' stage, this flag is evaluated directly. | `bool` | `true` | no |
| <a name="input_enable_cluster_infra_prep"></a> [enable\_cluster\_infra\_prep](#input\_enable\_cluster\_infra\_prep) | When true, fetches cluster data sources, creates DSC worker pools, and sets DSC security group rules. In 'custom' stage, this flag is evaluated directly. | `bool` | `true` | no |
| <a name="input_enable_dsc_helm_deployment"></a> [enable\_dsc\_helm\_deployment](#input\_enable\_dsc\_helm\_deployment) | When true, creates the DSC namespace, Kubernetes RBAC/secrets, and deploys the Data Source Connector Helm chart. In 'custom' stage, this flag is evaluated directly. | `bool` | `true` | no |
| <a name="input_enable_protection_groups"></a> [enable\_protection\_groups](#input\_enable\_protection\_groups) | When true, creates BRS protection groups, applies cluster BRS tags, and configures backup policies. In 'custom' stage, this flag is evaluated directly. | `bool` | `true` | no |
| <a name="input_execution_stage"></a> [execution\_stage](#input\_execution\_stage) | Execution stage profile for the module: 'all' (runs everything end-to-end), 'cluster\_prep' (runs only cluster discovery, worker pools, SG rules, and Helm DSC deployment), 'brs\_management' (runs BRS source registration, protection groups, and backups/recoveries), or 'custom' (uses granular enable\_* flags). | `string` | `"all"` | no |
| <a name="input_ibmcloud_api_key"></a> [ibmcloud\_api\_key](#input\_ibmcloud\_api\_key) | The IBM Cloud API key used to generate IAM tokens for scripts (cancel\_pg\_runs, wait-for-deregistration, etc.). | `string` | n/a | yes |
| <a name="input_install_required_binaries"></a> [install\_required\_binaries](#input\_install\_required\_binaries) | When set to true, a script will run to check if `kubectl` and `jq`, `IBM Cloud CLI (ibmcloud)`, and the `backup-recovery plugin` exist on the runtime and if not attempt to download them from the public internet and install them to /tmp. Set to false to skip running this script. | `bool` | `true` | no |
| <a name="input_kube_type"></a> [kube\_type](#input\_kube\_type) | Specify the type of target cluster for the backup and recovery. Accepted values are `openshift` or `kubernetes`. | `string` | `"openshift"` | no |
| <a name="input_kubectl_cluster_endpoint"></a> [kubectl\_cluster\_endpoint](#input\_kubectl\_cluster\_endpoint) | Optional cluster API endpoint URL used by Terraform runner `kubectl` provisioners (`patch_datamover_tolerations`, `wait_before_helm_destroy`) when `KUBECONFIG` is unavailable (e.g. `execution_stage = "brs_management"`). Allows registering the cluster with BRS via its private endpoint (`cluster_endpoint`) while the external Terraform runner reaches the cluster via its public endpoint. When null (default), falls back to the endpoint resolved from `cluster_config_endpoint_type` (or `cluster_endpoint` if supplied). | `string` | `null` | no |
| <a name="input_protection_groups"></a> [protection\_groups](#input\_protection\_groups) | List of protection groups for granular backup control. Each group selects specific namespaces/objects and applies a policy. Use this as an alternative to `enable_auto_protect` for fine-grained control over which workloads are backed up. | <pre>list(object({<br/>    name        = string<br/>    policy_name = string<br/>    description = optional(string)<br/><br/>    # --- Kubernetes-specific params ---<br/>    enable_indexing       = optional(bool, true)<br/>    leverage_csi_snapshot = optional(bool, false)<br/>    non_snapshot_backup   = optional(bool, false)<br/>    volume_backup_failure = optional(bool, false)<br/><br/>    # Objects (namespaces) to protect<br/>    objects = optional(list(object({<br/>      id                          = optional(number)<br/>      name                        = optional(string)<br/>      backup_only_pvc             = optional(bool, false)<br/>      fail_backup_on_hook_failure = optional(bool, false)<br/>      included_resources          = optional(list(string))<br/>      excluded_resources          = optional(list(string))<br/>      include_pvcs = optional(list(object({<br/>        id   = optional(number)<br/>        name = optional(string)<br/>      })))<br/>      exclude_pvcs = optional(list(object({<br/>        id   = optional(number)<br/>        name = optional(string)<br/>      })))<br/><br/>      # Per-object label-based PV/PVC inclusion<br/>      include_params = optional(object({<br/>        label_combination_method = optional(string, "AND") # AND, OR<br/>        label_vector = optional(list(object({<br/>          key   = string<br/>          value = string<br/>        })))<br/>        objects = optional(list(object({}))) # usually any or map but provider says array of objects<br/>        selected_resources = optional(list(object({<br/>          api_group         = optional(string)<br/>          is_cluster_scoped = optional(bool)<br/>          kind              = optional(string)<br/>          name              = optional(string)<br/>          version           = optional(string)<br/>          resource_list = optional(list(object({<br/>            entity_id = optional(number)<br/>            name      = optional(string)<br/>          })))<br/>        })))<br/>      }))<br/><br/>      # Per-object label-based PV/PVC exclusion<br/>      exclude_params = optional(object({<br/>        label_combination_method = optional(string, "AND")<br/>        label_vector = optional(list(object({<br/>          key   = string<br/>          value = string<br/>        })))<br/>        objects = optional(list(object({})))<br/>        selected_resources = optional(list(object({<br/>          api_group         = optional(string)<br/>          is_cluster_scoped = optional(bool)<br/>          kind              = optional(string)<br/>          name              = optional(string)<br/>          version           = optional(string)<br/>          resource_list = optional(list(object({<br/>            entity_id = optional(number)<br/>            name      = optional(string)<br/>          })))<br/>        })))<br/>      }))<br/><br/>      # Quiescing rules for app-consistent backups<br/>      quiesce_groups = optional(list(object({<br/>        quiesce_mode = string # kQuiesceTogether, kQuiesceIndependently<br/>        quiesce_rules = list(object({<br/>          pod_selector_labels = optional(list(object({<br/>            key   = string<br/>            value = string<br/>          })))<br/>          pre_snapshot_hooks = list(object({<br/>            commands      = list(string)<br/>            container     = optional(string)<br/>            fail_on_error = optional(bool, false)<br/>            timeout       = optional(number)<br/>          }))<br/>          post_snapshot_hooks = list(object({<br/>            commands      = list(string)<br/>            container     = optional(string)<br/>            fail_on_error = optional(bool, false)<br/>            timeout       = optional(number)<br/>          }))<br/>        }))<br/>      })))<br/>    })))<br/><br/>    # Object IDs to exclude<br/>    exclude_object_ids = optional(list(number))<br/><br/>    # Label-based namespace selection (2D arrays: inner list = AND, outer list = OR)<br/>    # Optional source_id fallback for split-stage ("custom") deployments where source_registration is not managed in the same run.<br/>    source_id           = optional(number)<br/>    label_ids           = optional(list(list(number)))<br/>    exclude_label_ids   = optional(list(list(number)))<br/>    label_names         = optional(list(list(string)))<br/>    exclude_label_names = optional(list(list(string)))<br/><br/>    # Cluster-scoped resource inclusion policy (IBM BaaS 7.3.13 / ibm provider >= 2.12.0)<br/>    # Allowed values: kIncludeAll, kExcludeAll, kDependentOnly, kGranularSelection<br/>    cluster_scoped_resource_inclusion_policy = optional(string)<br/><br/>    # Global label-based inclusion filter<br/>    include_params = optional(object({<br/>      label_combination_method = optional(string, "AND") # AND, OR<br/>      label_vector = optional(list(object({<br/>        key   = string<br/>        value = string<br/>      })))<br/>      objects = optional(list(object({})))<br/>      selected_resources = optional(list(object({<br/>        api_group         = optional(string)<br/>        is_cluster_scoped = optional(bool)<br/>        kind              = optional(string)<br/>        name              = optional(string)<br/>        version           = optional(string)<br/>        resource_list = optional(list(object({<br/>          entity_id = optional(number)<br/>          name      = optional(string)<br/>        })))<br/>      })))<br/>    }))<br/><br/>    # Global label-based exclusion filter<br/>    exclude_params = optional(object({<br/>      label_combination_method = optional(string, "AND")<br/>      label_vector = optional(list(object({<br/>        key   = string<br/>        value = string<br/>      })))<br/>      objects = optional(list(object({})))<br/>      selected_resources = optional(list(object({<br/>        api_group         = optional(string)<br/>        is_cluster_scoped = optional(bool)<br/>        kind              = optional(string)<br/>        name              = optional(string)<br/>        version           = optional(string)<br/>        resource_list = optional(list(object({<br/>          entity_id = optional(number)<br/>          name      = optional(string)<br/>        })))<br/>      })))<br/>    }))<br/><br/>    # --- Alert policy ---<br/>    alert_policy = optional(object({<br/>      backup_run_status = list(string) # kFailure, kSuccess, kSlaViolation, kWarning<br/>      alert_targets = optional(list(object({<br/>        email_address  = string<br/>        language       = optional(string, "en-us")<br/>        recipient_type = optional(string, "kTo")<br/>      })))<br/>      raise_object_level_failure_alert                    = optional(bool)<br/>      raise_object_level_failure_alert_after_each_attempt = optional(bool)<br/>      raise_object_level_failure_alert_after_last_attempt = optional(bool)<br/>    }))<br/><br/>    # --- SLA ---<br/>    sla = optional(list(object({<br/>      backup_run_type = optional(string, "kIncremental") # kIncremental, kFull, kLog<br/>      sla_minutes     = number<br/>    })))<br/><br/>    # --- Scheduling ---<br/>    start_time = optional(object({<br/>      hour      = number<br/>      minute    = number<br/>      time_zone = optional(string, "America/Los_Angeles")<br/>    }))<br/><br/>    # --- Advanced configs (key/value pairs) ---<br/>    advanced_configs = optional(list(object({<br/>      key   = string<br/>      value = string<br/>    })))<br/><br/>    priority           = optional(string, "kMedium") # kLow, kMedium, kHigh<br/>    qos_policy         = optional(string)            # kBackupHDD, kBackupSSD, etc.<br/>    is_paused          = optional(bool, false)<br/>    abort_in_blackouts = optional(bool, false)<br/>    pause_in_blackouts = optional(bool, false)<br/>    delete_snapshots   = optional(bool, false) # When true, all snapshots are deleted when the Protection Group is destroyed<br/>  }))</pre> | `[]` | no |
| <a name="input_recoveries"></a> [recoveries](#input\_recoveries) | List of recovery operations to restore backups. These operations are triggered automatically after a backup run completes when recovery is enabled by the calling module. Each entry's `kubernetes_params.objects[*].snapshot_id` controls which backup is restored: supply an explicit snapshot ID to recover from any specific backup (not necessarily the one taken in the current apply), or use the `latest_snapshots` output to reference the most recent run. Supports multiple environments: Kubernetes, VMware, Physical, AWS, Azure, GCP, SQL, Oracle, and more. This variable follows the official IBM Backup Recovery provider schema. For IKS/ROKS recovery use `kubernetes_params`. See the Usage section in the README for examples. | <pre>list(object({<br/>    name                 = string<br/>    snapshot_environment = string # kKubernetes, kVMware, kPhysical, kAWS, kAzure, kGCP, kSQL, kOracle, kView, etc.<br/><br/>    # Kubernetes-specific recovery parameters<br/>    kubernetes_params = optional(object({<br/>      recovery_action = string # RecoverNamespaces, RecoverPVs, RecoverApps<br/><br/>      objects = list(object({<br/>        snapshot_id           = string<br/>        point_in_time_usecs   = optional(number)<br/>        protection_group_id   = optional(string)<br/>        protection_group_name = optional(string)<br/>        recover_from_standby  = optional(bool, false)<br/>      }))<br/><br/>      # Optional namespace recovery parameters including 7.3.13 restore_hooks<br/>      recover_namespace_params = optional(object({<br/>        target_environment = optional(string, "kKubernetes")<br/>        kubernetes_target_params = optional(object({<br/>          recover_pvcs_only                = optional(bool)<br/>          skip_cluster_compatibility_check = optional(bool)<br/>          recover_to_new_source            = optional(bool, false)<br/>          new_source_id                    = optional(number)<br/>          rename_recovered_namespaces_params = optional(object({<br/>            prefix = optional(string)<br/>            suffix = optional(string)<br/>          }))<br/>          recover_cluster_scoped_resources = optional(object({<br/>            snapshot_id = optional(string)<br/>            included_cluster_scoped_resources = optional(object({<br/>              selected_resources = optional(list(object({<br/>                api_group         = optional(string)<br/>                is_cluster_scoped = optional(bool)<br/>                kind              = optional(string)<br/>                name              = optional(string)<br/>                version           = optional(string)<br/>              })))<br/>            }))<br/>            excluded_cluster_scoped_resources = optional(object({<br/>              selected_resources = optional(list(object({<br/>                api_group         = optional(string)<br/>                is_cluster_scoped = optional(bool)<br/>                kind              = optional(string)<br/>                name              = optional(string)<br/>                version           = optional(string)<br/>              })))<br/>            }))<br/>          }))<br/>          objects = optional(list(object({<br/>            snapshot_id          = string<br/>            point_in_time_usecs  = optional(number)<br/>            protection_group_id  = optional(string)<br/>            recover_pvcs_only    = optional(bool)<br/>            unbind_pvcs          = optional(bool)<br/>            use_instant_recovery = optional(bool)<br/>            restore_hooks = optional(list(object({<br/>              name                           = optional(string)<br/>              post_hook_error_policy         = string # kFail, kContinue<br/>              pre_recovery_hook_timeout_secs = optional(number)<br/>              label_selector = list(object({<br/>                key   = string<br/>                value = optional(string)<br/>              }))<br/>              pre_recovery_hooks = optional(list(object({<br/>                command         = string<br/>                container_image = string<br/>                container_name  = optional(string)<br/>                volume_mounts = optional(list(object({<br/>                  name       = string<br/>                  mount_path = string<br/>                })))<br/>              })))<br/>              post_recovery_hooks = optional(list(object({<br/>                command              = string<br/>                command_timeout_secs = optional(number)<br/>                container_name       = optional(string)<br/>                wait_for_ready       = optional(bool)<br/>                wait_timeout_secs    = optional(number)<br/>              })))<br/>            })))<br/>          })))<br/>        }))<br/>      }))<br/>    }))<br/><br/>    # VMware-specific recovery parameters (for future provider support)<br/>    vmware_params = optional(object({<br/>      recovery_action = optional(string)<br/>      objects = optional(list(object({<br/>        snapshot_id           = optional(string)<br/>        point_in_time_usecs   = optional(number)<br/>        protection_group_id   = optional(string)<br/>        protection_group_name = optional(string)<br/>        recover_from_standby  = optional(bool, false)<br/>      })))<br/>    }))<br/><br/>    # Physical server recovery parameters (for future provider support)<br/>    physical_params = optional(object({<br/>      recovery_action = optional(string)<br/>      objects = optional(list(object({<br/>        snapshot_id           = optional(string)<br/>        point_in_time_usecs   = optional(number)<br/>        protection_group_id   = optional(string)<br/>        protection_group_name = optional(string)<br/>      })))<br/>    }))<br/><br/>    # AWS-specific recovery parameters (for future provider support)<br/>    aws_params = optional(object({<br/>      recovery_action = optional(string)<br/>      objects = optional(list(object({<br/>        snapshot_id           = optional(string)<br/>        point_in_time_usecs   = optional(number)<br/>        protection_group_id   = optional(string)<br/>        protection_group_name = optional(string)<br/>      })))<br/>    }))<br/><br/>    # Azure-specific recovery parameters (for future provider support)<br/>    azure_params = optional(object({<br/>      recovery_action = optional(string)<br/>      objects = optional(list(object({<br/>        snapshot_id           = optional(string)<br/>        point_in_time_usecs   = optional(number)<br/>        protection_group_id   = optional(string)<br/>        protection_group_name = optional(string)<br/>      })))<br/>    }))<br/><br/>    # GCP-specific recovery parameters (for future provider support)<br/>    gcp_params = optional(object({<br/>      recovery_action = optional(string)<br/>      objects = optional(list(object({<br/>        snapshot_id           = optional(string)<br/>        point_in_time_usecs   = optional(number)<br/>        protection_group_id   = optional(string)<br/>        protection_group_name = optional(string)<br/>      })))<br/>    }))<br/><br/>    # SQL-specific recovery parameters (for future provider support)<br/>    sql_params = optional(object({<br/>      recovery_action = optional(string)<br/>      objects = optional(list(object({<br/>        snapshot_id           = optional(string)<br/>        point_in_time_usecs   = optional(number)<br/>        protection_group_id   = optional(string)<br/>        protection_group_name = optional(string)<br/>      })))<br/>    }))<br/><br/>    # Oracle-specific recovery parameters (for future provider support)<br/>    oracle_params = optional(object({<br/>      recovery_action = optional(string)<br/>      objects = optional(list(object({<br/>        snapshot_id           = optional(string)<br/>        point_in_time_usecs   = optional(number)<br/>        protection_group_id   = optional(string)<br/>        protection_group_name = optional(string)<br/>      })))<br/>    }))<br/>  }))</pre> | `[]` | no |
| <a name="input_recovery_mode"></a> [recovery\_mode](#input\_recovery\_mode) | Recovery mode: 'same-cluster' to restore within the same cluster, or 'cross-cluster' to restore to a different target cluster. Requires `deployment_mode = 'full_backup_recovery'` to take effect. | `string` | `"same-cluster"` | no |
| <a name="input_registration_images"></a> [registration\_images](#input\_registration\_images) | Optional container image overrides for backup and recovery registration. If null (default), BRS uses its native default container images. For private or air-gapped registries, specify custom image locations. Must not be specified when `upgrade_mode` is `'kAlwaysAsk'` or `'kAlwaysAllow'`. Note: `velero_kubevirt_plugin_image_location` is computed-only in `ibm` provider v2.12.0 and is therefore not configurable here. | <pre>object({<br/>    data_mover                  = optional(string)<br/>    velero                      = optional(string)<br/>    velero_aws_plugin           = optional(string)<br/>    velero_openshift_plugin     = optional(string)<br/>    cohesity_dataprotect_plugin = optional(string)<br/>    init_container              = optional(string)<br/>  })</pre> | `null` | no |
| <a name="input_resolved_policy_ids"></a> [resolved\_policy\_ids](#input\_resolved\_policy\_ids) | Map of policy name → policy ID resolved by the caller's BRS instance module. | `map(string)` | `null` | no |
| <a name="input_target_cluster_id"></a> [target\_cluster\_id](#input\_target\_cluster\_id) | Target cluster ID for cross-cluster recovery or connected component setup. Required when `var.recovery_mode` is 'cross-cluster' or when `deployment_mode` is 'connected\_component'. Must be a cluster already registered with the BRS instance. | `string` | `null` | no |
| <a name="input_target_cluster_resource_group_id"></a> [target\_cluster\_resource\_group\_id](#input\_target\_cluster\_resource\_group\_id) | Resource group ID of the target cluster for cross-cluster recovery or connected component setup. Required when recovery\_mode is 'cross-cluster' or when `deployment_mode` is 'connected\_component'. | `string` | `null` | no |
| <a name="input_upgrade_mode"></a> [upgrade\_mode](#input\_upgrade\_mode) | Controls how BRS manages upgrades of source-side Kubernetes components (Velero, DataMover, Dataprotect plugin). Allowed values: 'kManual', 'kAlwaysAsk', 'kAlwaysAllow', or null (API default 'kManual'). When set to 'kAlwaysAsk' or 'kAlwaysAllow', `registration_images` must be null. | `string` | `null` | no |
| <a name="input_use_private_cluster_endpoint"></a> [use\_private\_cluster\_endpoint](#input\_use\_private\_cluster\_endpoint) | When true, register the cluster with BRS using its private service endpoint URL (when available) even if `cluster_config_endpoint_type` is not `private`. Useful for private-only VPC clusters with outbound traffic protection enabled where Terraform runs over a public endpoint while the in-cluster DSC must reach the cluster over its private endpoint. | `bool` | `false` | no |
| <a name="input_wait_till"></a> [wait\_till](#input\_wait\_till) | To avoid long wait times when you run your Terraform code, you can specify the stage when you want Terraform to mark the cluster resource creation as completed. Depending on what stage you choose, the cluster creation might not be fully completed and continues to run in the background. However, your Terraform code can continue to run without waiting for the cluster to be fully created. Supported args are `MasterNodeReady`, `OneWorkerNodeReady`, `IngressReady` and `Normal` | `string` | `"Normal"` | no |
| <a name="input_wait_till_timeout"></a> [wait\_till\_timeout](#input\_wait\_till\_timeout) | Timeout for wait\_till in minutes. | `number` | `90` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| <a name="output_auto_protect_pg_id"></a> [auto\_protect\_pg\_id](#output\_auto\_protect\_pg\_id) | ID of the auto-protect protection group created by BRS when enable\_auto\_protect=true. Null when auto-protect is not enabled or the registration has not yet propagated. |
| <a name="output_backup_runs_summary"></a> [backup\_runs\_summary](#output\_backup\_runs\_summary) | Summary of backup runs per protection group. Shows run count and latest run status. Empty if recovery is not enabled by the calling module. |
| <a name="output_brs_instance_crn"></a> [brs\_instance\_crn](#output\_brs\_instance\_crn) | CRN of the Backup & Recovery Service instance |
| <a name="output_brs_instance_guid"></a> [brs\_instance\_guid](#output\_brs\_instance\_guid) | GUID of the Backup & Recovery Service instance |
| <a name="output_brs_instance_url"></a> [brs\_instance\_url](#output\_brs\_instance\_url) | Endpoint URL for the BRS instance, derived from the IBM Cloud resource extensions. Correct for both staging and production environments. |
| <a name="output_brs_tags"></a> [brs\_tags](#output\_brs\_tags) | BRS tags that should be added to the cluster to prevent tag drift. Include these in your cluster's tags input. |
| <a name="output_brs_tenant_id"></a> [brs\_tenant\_id](#output\_brs\_tenant\_id) | Tenant ID of the Backup & Recovery Service instance |
| <a name="output_brsagent_token"></a> [brsagent\_token](#output\_brsagent\_token) | The brsagent service account token. Pass this to a second module invocation with execution\_stage='brs\_management' as var.brsagent\_token so the source registration can authenticate with the cluster using the correct SA token. |
| <a name="output_connection_id"></a> [connection\_id](#output\_connection\_id) | ID of the data source connection to the Backup & Recovery Service instance |
| <a name="output_dsc_storage_class"></a> [dsc\_storage\_class](#output\_dsc\_storage\_class) | Resolved StorageClass used for Data Source Connector PVCs. |
| <a name="output_kubernetes_component_upgrade_message"></a> [kubernetes\_component\_upgrade\_message](#output\_kubernetes\_component\_upgrade\_message) | Result message from the Kubernetes component upgrade approval action, if `approve_kubernetes_component_upgrade` is enabled. |
| <a name="output_latest_snapshots"></a> [latest\_snapshots](#output\_latest\_snapshots) | Map of protection group names to the most recent successful snapshot ID per protection group. Populated only when recovery is enabled by the calling module, because snapshot discovery relies on the backup-polling infrastructure (`terraform_data.wait_for_backup_run` and `data.ibm_backup_recovery_protection_group_runs`) that is activated when recovery is enabled. Use the snapshot IDs from this output as explicit `snapshot_id` values in a recovery's `kubernetes_params.objects` to target a specific backup rather than always recovering the latest. |
| <a name="output_protection_group_ids"></a> [protection\_group\_ids](#output\_protection\_group\_ids) | Map of protection group names to their IDs. Empty if protection groups are not deployed. |
| <a name="output_protection_sources"></a> [protection\_sources](#output\_protection\_sources) | List of protection sources. |
| <a name="output_recovery_ids"></a> [recovery\_ids](#output\_recovery\_ids) | Map of recovery operation names to their IDs. Empty if recovery is not enabled. |
| <a name="output_recovery_status"></a> [recovery\_status](#output\_recovery\_status) | Map of recovery operation names to their status information. Empty if recovery is not enabled by the calling module. |
| <a name="output_source_registration_id"></a> [source\_registration\_id](#output\_source\_registration\_id) | ID of the registered Kubernetes source. |
| <a name="output_target_cluster_id"></a> [target\_cluster\_id](#output\_target\_cluster\_id) | Target cluster ID for recovery operations. Same as source cluster for `same-cluster` recovery mode. |
<!-- END OF PRE-COMMIT-TERRAFORM DOCS HOOK -->

## Contributing

You can report issues and request features for this module in GitHub issues in the module repo. See [Report an issue or request a feature](https://github.com/terraform-ibm-modules/.github/blob/main/.github/SUPPORT.md).

To set up your local development environment, see [Local development setup](https://terraform-ibm-modules.github.io/documentation/#/local-dev-setup) in the project documentation.
