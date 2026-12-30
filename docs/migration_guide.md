# Migration Guide

This guide covers upgrading to the new major version of `terraform-ibm-iks-ocp-backup-recovery` and the `solutions/fully-configurable` Deployable Architecture (DA).


## Summary of breaking changes

1. **The root module no longer creates the BRS instance.** Create the BRS instance first with `terraform-ibm-modules/backup-recovery/ibm`, then pass its outputs to this module.
2. **Root module inputs removed.** Several inputs were removed. See [Root module variables](#root-module-variables).
3. **Deployable Architecture inputs renamed.** Source and target cluster inputs now use a `source_` or `target_` prefix. See [Deployable Architecture variables](#deployable-architecture-variables).
4. **Root module outputs removed.** `brs_vpe_ips` and `s2s_auth_policies` are no longer output by the root module.
5. **Provider alias removed.** `configuration_aliases = [ibm.cluster]` was removed from the root module's `version.tf`.
6. **Execution stages.** The new `execution_stage` input (`cluster_prep`, `brs_management`, `all`, `custom`) splits the work into stages.
7. **IBM Cloud Provider minimum version.** The minimum required IBM Cloud provider version is now `>= 2.12.0, < 3.0.0` (exact pin `2.12.0` in `solutions/fully-configurable`) to support IBM BaaS 7.3.13 features (`label_names`, `cluster_scoped_resource_inclusion_policy`, `upgrade_mode`, `restore_hooks`, `ibm_backup_recovery_kubernetes_component_upgrade_action`, and `ibm_backup_recovery_connectors_metadata`).
8. **Breaking type change on `label_ids` and `exclude_label_ids` (Root & DA).** In `protection_groups[*]`, `label_ids` and `exclude_label_ids` changed from `list(number)` to 2D `list(list(number))` (inner list = AND, outer list = OR) to match `ibm` provider `v2.12.0`. Update existing callers from `[123, 456]` to `[[123, 456]]`, or migrate to `label_names` / `exclude_label_names`.
9. **New validation on `auto_protect_policy_name` (DA).** When `enable_auto_protect = true` (outside `connected_component` mode), `auto_protect_policy_name` must match an entry in `policies` (for example, `{ name = "Basic", create_new_policy = false }`).
10. **Output `protection_sources` marked `sensitive = true` (Root).** Because BRS protection-source payloads can carry cluster/tenant metadata, `output "protection_sources"` is now marked `sensitive = true`. Consumers reading it in non-sensitive contexts must wrap references in `nonsensitive(...)` or mark downstream outputs sensitive.

## Step 1: Create the BRS instance

Create the BRS instance and connection with `terraform-ibm-modules/backup-recovery/ibm`, then pass its outputs to this module.

```hcl
module "brs_instance" {
  source  = "terraform-ibm-modules/backup-recovery/ibm"
  version = "2.0.1"

  # See the module's README for the full list of inputs.
}
```

| Input to this module | Value from the BRS instance module |
|---|---|
| `brs_instance_crn` | `module.brs_instance.brs_instance_crn` |
| `brs_instance_guid` | `module.brs_instance.brs_instance_guid` |
| `brs_tenant_id` | `module.brs_instance.tenant_id` |
| `brs_connection_id` | `module.brs_instance.connection_id` |
| `brs_registration_token` | `module.brs_instance.registration_token` |
| `brs_instance_public_url` | `module.brs_instance.brs_instance.extensions["endpoints.public"]` |
| `brs_instance_private_url` | `module.brs_instance.brs_instance.extensions["endpoints.private"]` |
| `resolved_policy_ids` | `module.brs_instance.resolved_policy_ids` |
| `brs_connector_metadata` | `module.brs_instance.brs_connector_metadata` |

Set `brs_endpoint_type` to `"public"` or `"private"` to choose which URL is used.

### Upgrade impact of `terraform-ibm-modules/backup-recovery/ibm` v2.0.1

Upgrading the BRS instance module from `1.x` to `2.0.1` introduces two changes to be aware of:

- **Registration token rotation is disabled by default (`v2.0.0` breaking change):** `token_rotation_hours` now defaults to `null`. On the first apply after upgrading from `1.x`, Terraform will destroy `time_rotating.token_rotation`, replace `terraform_data.token_rotation_trigger`, and replace `ibm_backup_recovery_connection_registration_token.registration_token` once (which causes a one-time in-place update of `helm_release.data_source_connector` and a no-op replace of `terraform_data.purge_stale_dsc_pvc` while the live DSC pod remains intact). To retain the previous automatic rotation behavior, explicitly set `token_rotation_hours` to a value between `1` and `23` on `module.brs_instance`.
- **Plan-time DSC chart discovery via `brs_connector_metadata` (`v2.0.1`):** Pass `brs_connector_metadata = module.brs_instance.brs_connector_metadata` into this module so DSC Helm chart version discovery resolves alongside the BRS instance at plan time (avoiding a duplicate `connectors_metadata` lookup inside this module). If upgrading from `v1.13.0` or `v2.0.0`, note that the output was renamed from `k8s_connector_info_list` to `brs_connector_metadata` in `v2.0.1`.

## Root module variables

### Removed

| Removed variable | What to do |
|---|---|
| `create_new_brs_instance`, `existing_brs_instance_crn`, `brs_instance_name` | Create the instance with the module in Step 1. |
| `brs_resource_group_id`, `region` | Set these on the BRS instance module in Step 1. |
| `brs_connection_name`, `brs_create_new_connection` | Set these on the BRS instance module in Step 1. |
| `create_brs_vpe`, `brs_vpe_name`, `vpc_id`, `vpc_subnets` | VPE creation is handled by the Deployable Architecture. See `create_source_cluster_brs_vpe_gateway`. |
| `add_dsc_rules_to_cluster_sg` | Removed. Manage security group rules outside this module. |
| `policies`, `resource_tags`, `access_tags` | Create policies and tags outside this module, and pass the resolved policy IDs through `resolved_policy_ids`. |

### Added

| New variable | Purpose |
|---|---|
| `execution_stage` | Selects the stages to run: `cluster_prep`, `brs_management`, `all` or `custom`. |
| `brs_tenant_id`, `brs_connection_id`, `brs_registration_token`, `brs_instance_guid`, `brs_instance_crn` | Values from the BRS instance. See Step 1. |
| `brs_instance_public_url`, `brs_instance_private_url`, `brs_endpoint_type` | BRS endpoint selection. |
| `brsagent_token` | Service account token from the `cluster_prep` stage, used by `brs_management`. |
| `resolved_policy_ids` | Protection policy IDs resolved outside this module. |
| `enable_cluster_infra_prep`, `enable_dsc_helm_deployment`, `enable_brs_registration`, `enable_protection_groups`, `enable_backup_and_recovery` | Per-stage feature flags. |
| `datamover_tolerations` | Custom tolerations to patch onto the `cohesity-dm` Data Mover DaemonSet. Defaults to `[{ operator = "Exists" }]` to tolerate all taints across worker nodes. Set to `[]` to disable patching. |
| `datamover_service_type` | Service type used for datamover communication during source registration (`kHostPort` (default), `kNodePort`, `kLoadBalancer`, `kClusterIp`). |
| `datamover_hostport_number` | Host port the datamover DaemonSet listens on when `datamover_service_type = "kHostPort"` (default `33769`). |
| `dsc_chart_uri` | Now optional (`default = null`). When null, the chart URI is dynamically discovered from `brs_connector_metadata` or the Backup & Recovery Service connectors metadata API, with static plan-time resolution fallback. Explicit URI overrides remain supported. |
| `brs_connector_metadata` | Optional (`default = null`) strongly-typed list of Kubernetes connector metadata entries from `module.brs_instance.brs_connector_metadata`. When provided, skips querying `connectors_metadata` inside this module so chart version discovery resolves at plan time alongside the BRS instance. |
| `use_private_cluster_endpoint` | Optional (`default = false`). When `true`, registers the cluster with BRS using its private service endpoint URL even if `cluster_config_endpoint_type` is not `private` (for private-only VPC clusters with outbound traffic protection enabled). |
| `registration_images` | Now an optional input (`default = null`) that defaults to the BRS server-side defaults, while allowing custom overrides. Must be `null` when `upgrade_mode` is `'kAlwaysAsk'` or `'kAlwaysAllow'`. Note: `velero_kubevirt_plugin_image_location` is computed-only in `ibm` provider `v2.12.0` and is not configurable here. |
| `upgrade_mode` | Optional (`default = null`). Controls how BRS manages upgrades of source-side Kubernetes components: `'kManual'`, `'kAlwaysAsk'`, `'kAlwaysAllow'`, or `null` (API default `'kManual'`). When set to `'kAlwaysAsk'` or `'kAlwaysAllow'`, `registration_images` must be `null`. |
| `approve_kubernetes_component_upgrade` | Optional (`bool`, `default = false`). One-shot action that triggers `ibm_backup_recovery_kubernetes_component_upgrade_action` to approve a pending component upgrade (toggle or taint to approve subsequent upgrades). |

### Changed (BaaS 7.3.13 / `ibm` `v2.12.0`)

- **`protection_groups[*]`**
  - **Breaking:** `label_ids` and `exclude_label_ids` changed from `list(number)` to `list(list(number))` (inner list = AND, outer list = OR). Example:
    ```hcl
    # Before (v2.10.x)
    label_ids = [123, 456]

    # After (v2.12.0)
    label_ids = [[123, 456]]
    ```
  - **Added:** `label_names` and `exclude_label_names` (`list(list(string))`) for name-based label selection (e.g. `[["kubernetes.io/metadata.name:my-app-ns"]]`).
  - **Added:** `cluster_scoped_resource_inclusion_policy` (`kIncludeAll`, `kExcludeAll`, `kDependentOnly`, or `kGranularSelection`).
  - **Added:** `source_id` (`optional(number)`) for registering protection groups when `enable_brs_registration = false` in `execution_stage = "custom"`. Plain name-only `objects` entries (no `id` or per-object overrides) are automatically translated to `label_names` (`kubernetes.io/metadata.name:<name>`) whenever a `source_id` is available (managed `source_registration` or explicit `pg.source_id`); in split-stage `custom` mode with `enable_brs_registration = false` and `source_id = null`, plain `objects` remain in `objects` and resolve by name.
  - **Validation guard:** `objects[*].exclude_pvcs` is now rejected at plan time with a clear validation error because `ibm` provider `v2.12.0` marks `exclude_pvcs.id` and `exclude_pvcs.name` as computed-only (`IBM-Cloud/terraform-provider-ibm#7163`). Use `include_pvcs` or `exclude_params` instead.
  - **Day-2 updates enabled:** `ibm_backup_recovery_protection_group.protection_group` now narrows `lifecycle.ignore_changes` to specific API-computed/server-normalized fields (`objects`, `include_params`, `exclude_params`, `perform_source_side_deduplication`, `snapshot_timeout_seconds`, `source_id`) instead of ignoring the entire `kubernetes_params` block, so day-2 changes to `label_names`, `exclude_label_names`, `cluster_scoped_resource_inclusion_policy`, and snapshot/CSI flags apply cleanly.
- **Classic HA multi-zone DSC validation:** When `create_dsc_worker_pool = true` with `dsc_worker_pool_zones > 1` on Classic clusters (`kIksClassic` / `kRoksClassic`), `dsc_replicas` must be `>= dsc_worker_pool_zones` and an explicit non-regional-incompatible `dsc_storage_class` must be set (default `ibmc-block-gold` is zonal and incompatible with multi-zone Classic HA DSC).
- **`recoveries[*].kubernetes_params.recover_namespace_params`**
  - **Added:** `kubernetes_target_params.objects[*].restore_hooks` (pre/post recovery hooks with `post_hook_error_policy` in `kFail`/`kContinue`, non-empty `label_selector`, `pre_recovery_hook_timeout_secs` in `31..10800`, and `wait_timeout_secs` disallowed when `wait_for_ready = false`).
  - **Added:** `kubernetes_target_params.rename_recovered_namespaces_params` (`prefix`, `suffix`) and `kubernetes_target_params.recover_cluster_scoped_resources`.
  - **Added:** `kubernetes_target_params.new_source_id` — required whenever `recover_to_new_source = true`.

## Deployable Architecture variables

| Previous name | New name |
|---|---|
| `cluster_id` | `source_cluster_id` |
| `cluster_resource_group_id` | `source_cluster_resource_group_id` |
| `cluster_region` | `source_cluster_region` |
| `kube_type` | `source_kube_type` |
| `connection_env_type` | `source_connection_env_type` |
| `cluster_config_endpoint_type` | `source_cluster_config_endpoint_type` |
| `brs_connection_name` | `source_brs_connection_name` |
| `brs_create_new_connection` | `source_brs_create_new_connection` |
| `brs_vpe_name` | `source_brs_vpe_name` |
| `create_brs_vpe` | `create_source_cluster_brs_vpe_gateway` |
| `vpc_id` | `source_vpc_id` |
| `vpc_subnets` | `source_vpc_subnets` |
| `dsc_storage_class` | `source_dsc_storage_class` |
| `create_dsc_worker_pool` | `source_create_dsc_worker_pool` |
| `dsc_worker_pool_flavor` | `source_dsc_worker_pool_flavor` |
| `target_create_brs_vpe` | `create_target_cluster_brs_vpe_gateway` |
| `recovery_storage_class_aliases` | `recovery_storage_class_mapping` |

New target-cluster inputs: `target_cluster_region`, `target_kube_type`, `target_dsc_worker_pool_flavor`, `target_ibmcloud_api_key`.

New in this release:

- `manage_vpc_block_csi_addon` (default `true`). Set to `false` if you manage the `vpc-block-csi-driver` addon outside this module. Note: `ibm_container_addons.source_vpc_block_csi_addon` replaces the legacy `ibm_container_addons.source_cluster_addons` resource (which is safely dropped from state via a `removed { lifecycle { destroy = false } }` block) and sets `manage_all_addons = false` so it only manages `vpc-block-csi-driver` without disturbing or uninstalling existing cluster addons such as `openshift-data-foundation` or `vpc-file-csi-driver`.
- `brs_service_endpoints` (default `"public-and-private"`). Controls which service endpoints (`"public"`, `"private"`, or `"public-and-private"`) are enabled when creating a new BRS instance.
- `vpc_block_csi_driver_version` (default `5.2`).
- `datamover_tolerations` (default `[{ operator = "Exists" }]`). Tolerations applied to the `cohesity-dm` DaemonSet so it can schedule on tainted worker nodes.
- `datamover_service_type` (default `kHostPort`) and `datamover_hostport_number` (default `33769`).
- `dsc_chart_uri` (default `null`). Allows dynamic discovery from BRS connectors metadata, or custom URI override.
- `registration_images` (default `null`). Allows custom image overrides for the BRS registration components (must be `null` when `upgrade_mode` is `'kAlwaysAsk'` or `'kAlwaysAllow'`; `velero_kubevirt_plugin_image_location` is computed-only in `ibm` `v2.12.0`).
- `upgrade_mode` (default `null`). Controls source-side Kubernetes component upgrades (`'kManual'`, `'kAlwaysAsk'`, `'kAlwaysAllow'`).
- `approve_kubernetes_component_upgrade` (default `false`). One-shot approval action for pending Kubernetes component upgrades.
- `protection_groups[*]` BaaS 7.3.13 updates: `label_ids` and `exclude_label_ids` changed from `list(number)` to `list(list(number))` (breaking); added `label_names`, `exclude_label_names`, `cluster_scoped_resource_inclusion_policy`, and `source_id`.
- `auto_protect_policy_name` validation: when `enable_auto_protect = true` (outside `connected_component` mode), the value must match an entry in `policies`.
- **`connected_component` mode behavior:** `connected_component` now suppresses `enable_auto_protect`, `auto_protect_policy_name`, and `protection_groups` on the source cluster (registering both clusters only, without creating protection groups), and requires `target_cluster_id` and `target_cluster_resource_group_id`.
- **Policy validations & schema alignment (`brs_instance` `v2.0.1`):**
  - When a policy's local `retention.data_lock_config` (WORM) is enabled, every `extended_retention` entry must also define `data_lock_config`.
  - `policies[*].cascaded_targets_config` (`cloud_spin_targets` and `replication_targets`) is aligned with `brs_instance` `v2.0.1` (`log_retention`, `run_timeouts`, `aws_target_config`, `azure_target_config`, `remote_target_config`; removed unsupported `target_id` and `extended_retention` sub-blocks).
- **Classic target validation & `recovery_storage_class_mapping`:** `target_connection_env_type` now rejects Classic values (`kIksClassic`, `kRoksClassic`) because Classic target clusters are not supported (when the source cluster is Classic and a target cluster is deployed, explicitly set `target_connection_env_type` to `'kIksVpc'` or `'kRoksVpc'`). `recovery_storage_class_mapping` is now applied only when `recovery_type = "cross-cluster"` so Classic same-cluster recoveries are not remapped to VPC storage classes.
- **Changed default:** `source_cluster_config_endpoint_type` and `target_cluster_config_endpoint_type` now default to `"default"` (previously `"private"`), automatically using whichever cluster endpoint is available (public if enabled, falling back to private on private-only clusters). Callers running from inside the same or peered VPC / private Schematics agent who want to force private endpoint access should explicitly set `"private"`, `"vpe"`, or `"link"`.

## Outputs

### Removed

| Removed output | Replacement |
|---|---|
| `brs_vpe_ips` (root module) | Use the `brs_vpe_ips` output of the Deployable Architecture. |
| `s2s_auth_policies` (root module) | Create the S2S IAM policy with `terraform-ibm-modules/s2s-auth/ibm`. See the examples. |

### Changed

| Output | Change |
|---|---|
| `protection_sources` (root module) | Marked `sensitive = true`. |

### Added

| New output | Description |
|---|---|
| `kubernetes_component_upgrade_message` (root module & DA) | Result message returned by `ibm_backup_recovery_kubernetes_component_upgrade_action` when `approve_kubernetes_component_upgrade = true`. |

## Validate

After applying, confirm:

- The source registration appears in BRS and points at your cluster.
- The DSC pods are running in the `ibm-brs-data-source-connector` namespace.
- The datamover DaemonSet pods (`cohesity-dm`) are running across worker nodes including any tainted pools.
- A test protection group runs a backup.
