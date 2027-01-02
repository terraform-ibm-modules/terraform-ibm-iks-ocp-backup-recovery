##############################################################################
# Execution Stage & Phase Control Variables
##############################################################################

variable "execution_stage" {
  description = "Execution stage profile for the module: 'all' (runs everything end-to-end), 'cluster_prep' (runs only cluster discovery, worker pools, SG rules, and Helm DSC deployment), 'brs_management' (runs BRS source registration, protection groups, and backups/recoveries), or 'custom' (uses granular enable_* flags)."
  type        = string
  default     = "all"
  nullable    = false

  validation {
    condition     = contains(["all", "cluster_prep", "brs_management", "custom"], var.execution_stage)
    error_message = "Valid values for execution_stage are 'all', 'cluster_prep', 'brs_management', or 'custom'."
  }
}

variable "enable_cluster_infra_prep" {
  description = "When true, fetches cluster data sources, creates DSC worker pools, and sets DSC security group rules. In 'custom' stage, this flag is evaluated directly."
  type        = bool
  default     = true
  nullable    = false
}

variable "enable_dsc_helm_deployment" {
  description = "When true, creates the DSC namespace, Kubernetes RBAC/secrets, and deploys the Data Source Connector Helm chart. In 'custom' stage, this flag is evaluated directly."
  type        = bool
  default     = true
  nullable    = false
}

variable "enable_brs_registration" {
  description = "When true, registers the cluster as a protection source in the BRS instance and waits for discovery. In 'custom' stage, this flag is evaluated directly."
  type        = bool
  default     = true
  nullable    = false
}

variable "enable_protection_groups" {
  description = "When true, creates BRS protection groups, applies cluster BRS tags, and configures backup policies. In 'custom' stage, this flag is evaluated directly."
  type        = bool
  default     = true
  nullable    = false
}

variable "enable_backup_and_recovery" {
  description = "When true, triggers on-demand backup runs, polls for completion, and executes recovery snapshots. In 'custom' stage, this flag is evaluated directly."
  type        = bool
  default     = true
  nullable    = false
}


##############################################################################
# Cluster variables
##############################################################################

variable "cluster_id" {
  description = "The ID of the cluster designated for backup and recovery."
  type        = string
}

variable "cluster_endpoint" {
  description = "The cluster API endpoint URL (e.g. `https://…:port`). When provided, the `ibm_container_vpc_cluster` / `ibm_container_cluster` data source is not queried for the endpoint. Required when running `execution_stage = \"brs_management\"` with a provider that cannot access the source cluster (e.g. cross-account deployments)."
  type        = string
  default     = null
}

variable "kubectl_cluster_endpoint" {
  description = "Optional cluster API endpoint URL used by Terraform runner `kubectl` provisioners (`patch_datamover_tolerations`, `wait_before_helm_destroy`) when `KUBECONFIG` is unavailable (e.g. `execution_stage = \"brs_management\"`). Allows registering the cluster with BRS via its private endpoint (`cluster_endpoint`) while the external Terraform runner reaches the cluster via its public endpoint. When null (default), falls back to the endpoint resolved from `cluster_config_endpoint_type` (or `cluster_endpoint` if supplied)."
  type        = string
  default     = null
}

variable "cluster_crn" {
  description = "The CRN of the cluster. When provided, the `ibm_container_vpc_cluster` / `ibm_container_cluster` data source is not queried for the CRN. Required alongside `cluster_endpoint` when running `execution_stage = \"brs_management\"` with a provider that cannot access the source cluster (e.g. cross-account deployments)."
  type        = string
  default     = null

  validation {
    condition     = var.cluster_crn == null || can(regex("^crn:v1:", var.cluster_crn))
    error_message = "'cluster_crn' must be null or a valid CRN beginning with 'crn:v1:'."
  }
}

variable "add_cluster_tags" {
  description = "Whether to add BRS tags to the cluster. Set to false if you manage cluster tags externally to avoid drift. When false, you should manually add the tags 'brs-region:<region>' and 'brs-guid:<guid>' to your cluster."
  type        = bool
  default     = true
}

variable "cluster_resource_group_id" {
  description = "Resource group ID the cluster is deployed in."
  type        = string
}

variable "cluster_config_endpoint_type" {
  description = "The type of endpoint to use for the cluster config access: `default`, `private`, `vpe`, or `link`. The `default` value uses the default endpoint of the cluster."
  type        = string
  default     = "default"

  validation {
    condition     = contains(["default", "private", "vpe", "link"], var.cluster_config_endpoint_type)
    error_message = "Invalid endpoint type. Valid values are `default`, `private`, `vpe`, or `link`."
  }

  nullable = false
}

variable "use_private_cluster_endpoint" {
  description = "When true, register the cluster with BRS using its private service endpoint URL (when available) even if `cluster_config_endpoint_type` is not `private`. Useful for private-only VPC clusters with outbound traffic protection enabled where Terraform runs over a public endpoint while the in-cluster DSC must reach the cluster over its private endpoint."
  type        = bool
  default     = false
  nullable    = false
}

variable "kube_type" {
  description = "Specify the type of target cluster for the backup and recovery. Accepted values are `openshift` or `kubernetes`."
  type        = string
  default     = "openshift"

  validation {
    condition = contains([
      "openshift",
      "kubernetes",
    ], var.kube_type)
    error_message = "Accepted values are: `openshift` or `kubernetes`."
  }
}

# rollback_on_failure intentionally removed — DSC docs §8 explicitly forbid
# helm rollbacks; atomic mode is hard-coded to false in the helm_release resource.

variable "wait_till" {
  description = "To avoid long wait times when you run your Terraform code, you can specify the stage when you want Terraform to mark the cluster resource creation as completed. Depending on what stage you choose, the cluster creation might not be fully completed and continues to run in the background. However, your Terraform code can continue to run without waiting for the cluster to be fully created. Supported args are `MasterNodeReady`, `OneWorkerNodeReady`, `IngressReady` and `Normal`"
  type        = string
  default     = "Normal"
  nullable    = true

  validation {
    condition = var.wait_till == null || contains([
      "MasterNodeReady",
      "OneWorkerNodeReady",
      "IngressReady",
      "Normal"
    ], var.wait_till)
    error_message = "`wait_till` value must be one of `MasterNodeReady`, `OneWorkerNodeReady`, `IngressReady` or `Normal`."
  }
}

variable "wait_till_timeout" {
  description = "Timeout for wait_till in minutes."
  type        = number
  default     = 90
}

variable "install_required_binaries" {
  type        = bool
  default     = true
  description = "When set to true, a script will run to check if `kubectl` and `jq`, `IBM Cloud CLI (ibmcloud)`, and the `backup-recovery plugin` exist on the runtime and if not attempt to download them from the public internet and install them to /tmp. Set to false to skip running this script."
  nullable    = false
}

##############################################################################
# Data Source Connector (DSC)
##############################################################################

variable "dsc_chart_uri" {
  description = "The full OCI registry URI for the Data Source Connector Helm chart, including the digest. If not specified, the chart URI is dynamically discovered from `brs_connector_metadata` or the Backup & Recovery Service connectors metadata."
  type        = string
  default     = null
}

variable "brs_connector_metadata" {
  description = "Optional list of Kubernetes connector metadata entries from `data.ibm_backup_recovery_connectors_metadata` (e.g. `module.brs_instance.brs_connector_metadata`). When provided, avoids re-querying `connectors_metadata` inside this module so chart version discovery is resolved alongside the BRS instance."
  type = list(object({
    k8s_platform_type = string
    helm_chart_oci_ref = optional(list(object({
      digest        = optional(string)
      namespace     = optional(string)
      registry_host = optional(string)
      repository    = optional(string)
      tag           = optional(string)
    })))
    helm_install_cmd = optional(string)
  }))
  default = null
}

variable "dsc_name" {
  description = "Release name for the Data Source Connector Helm deployment."
  type        = string
  default     = "dsc"
  nullable    = false
}

variable "dsc_replicas" {
  description = <<-EOT
  Number of Data Source Connector pods to run.
  Recommended values:
    • 3 – for high availability across multiple nodes/zones (strongly recommended in production)
    • 1 – only for dev/test or single-node clusters
  EOT
  type        = number
  default     = 1

  validation {
    condition     = var.dsc_replicas >= 1
    error_message = "Replicas must be at least 1."
  }

  nullable = false
}

variable "dsc_helm_timeout" {
  description = "Timeout in seconds for the Data Source Connector Helm deployment."
  type        = number
  default     = 7200
  nullable    = false
}

variable "dsc_namespace" {
  description = "The cluster namespace where the Data Source Connector will be installed. Will be created if it does not exist."
  type        = string
  default     = "ibm-brs-data-source-connector"
  nullable    = false
}

variable "dsc_storage_class" {
  description = "Storage class to use for the Data Source Connector persistent volume. By default, it uses 'ibmc-vpc-block-metro-5iops-tier' for VPC clusters and 'ibmc-block-silver' for Classic clusters."
  type        = string
  default     = null
}

variable "create_dsc_worker_pool" {
  description = "Set to `true` to create a dedicated worker pool for the Data Source Connector. For VPC clusters, one pool per zone is created using `ibm_container_vpc_worker_pool`, distributing `dsc_replicas` nodes across zones. For Classic clusters, a single pool (`ibm_container_worker_pool`) is created with one node per zone; zones are attached via `ibm_container_worker_pool_zone_attachment` using the VLANs of the default pool, up to `dsc_worker_pool_zones` zones. If set to `false`, the connector is deployed on existing worker nodes."
  type        = bool
  default     = true
}

variable "dsc_worker_pool_zones" {
  description = "Number of zones to create worker pools in. Defaults to 1 for single-zone deployments. Set to 2 or 3 for multi-zone high availability. Must be between 1 and 3."
  type        = number
  default     = 1

  validation {
    condition     = var.dsc_worker_pool_zones >= 1 && var.dsc_worker_pool_zones <= 3
    error_message = "dsc_worker_pool_zones must be between 1 and 3."
  }

  validation {
    condition     = !var.create_dsc_worker_pool || var.dsc_replicas >= var.dsc_worker_pool_zones
    error_message = "`dsc_replicas` must be greater than or equal to `dsc_worker_pool_zones` when `create_dsc_worker_pool` is true so each zone worker pool has at least 1 worker node."
  }

  validation {
    condition = !(
      length(regexall("Classic$", var.connection_env_type)) > 0 &&
      var.create_dsc_worker_pool &&
      var.dsc_storage_class == null &&
      var.dsc_replicas > 1 &&
      var.dsc_worker_pool_zones > 1
    )
    error_message = "On Classic clusters with `create_dsc_worker_pool = true` and default `dsc_storage_class = null`, all DSC PVCs are pinned to zone-0 (`ibmc-block-silver-<zone-0>`), which deadlocks scheduling when `dsc_replicas > 1` is spread across `dsc_worker_pool_zones > 1`. Set `dsc_worker_pool_zones = 1` or set `dsc_storage_class` explicitly to a cross-zone/file StorageClass."
  }
}

variable "dsc_worker_pool_flavor" {
  description = "The machine flavor for the Data Source Connector worker pool. Defaults to `bxf.4x16` for VPC clusters and `b3c.4x16` for classic clusters when left at the default. Override with any compatible flavor for the cluster type (e.g. `bxf.8x32` for VPC, `b3c.8x32` for classic)."
  type        = string
  default     = "bxf.4x16"
  nullable    = false
}

variable "dsc_pod_cpu_limits" {
  description = "CPU limit for each Data Source Connector pod (e.g., '4', '8'). Should match or exceed the worker node's available CPU."
  type        = string
  default     = "4"
  nullable    = false
}

variable "dsc_pod_memory_limits" {
  description = "Memory limit for each Data Source Connector pod (e.g., '8Gi', '16Gi'). Should match or exceed the worker node's available memory."
  type        = string
  default     = "8Gi"
  nullable    = false
}

variable "dsc_pod_cpu_requests" {
  description = "CPU request for each Data Source Connector pod (e.g., '2', '4'). This is the guaranteed CPU allocation."
  type        = string
  default     = "2"
  nullable    = false
}

variable "dsc_pod_memory_requests" {
  description = "Memory request for each Data Source Connector pod (e.g., '5Gi', '10Gi'). This is the guaranteed memory allocation."
  type        = string
  default     = "5Gi"
  nullable    = false
}

##############################################################################
# BRS prerequisite inputs — required, provided by the caller (DA or example)
##############################################################################

variable "brs_tenant_id" {
  description = "Tenant ID of the BRS instance. Provided by the DA or example that owns the BRS instance."
  type        = string
  sensitive   = true
  default     = null
}

variable "brs_connection_id" {
  description = "Connection ID of the BRS data-source connection. Provided by the DA or example that owns the BRS instance."
  type        = string
  sensitive   = true
  default     = null
}

variable "brs_registration_token" {
  description = "Registration token used to register the DSC with the BRS instance. Provided by the DA or example that owns the BRS instance."
  type        = string
  sensitive   = true
  default     = null
}

variable "brs_instance_guid" {
  description = "GUID of the BRS service instance. Provided by the DA or example that owns the BRS instance."
  type        = string
  default     = null
}

variable "brs_instance_crn" {
  description = "CRN of the BRS service instance. Provided by the DA or example that owns the BRS instance."
  type        = string
  default     = null
  validation {
    condition     = var.brs_instance_crn == null || can(regex("^crn:v1:", var.brs_instance_crn))
    error_message = "'brs_instance_crn' must be null or a valid CRN beginning with 'crn:v1:'."
  }
}

variable "brs_instance_public_url" {
  description = "Public endpoint URL of the BRS instance (without scheme). Provided by the DA or example that owns the BRS instance."
  type        = string
  default     = null
}

variable "brs_instance_private_url" {
  description = "Private endpoint URL of the BRS instance (without scheme). Provided by the DA or example that owns the BRS instance."
  type        = string
  default     = null
}

variable "resolved_policy_ids" {
  description = "Map of policy name → policy ID resolved by the caller's BRS instance module."
  type        = map(string)
  default     = null
}

variable "brsagent_token" {
  description = "brsagent service account token. Required when execution_stage = 'brs_management' and the DSC was deployed in a separate module invocation (e.g. cross-account split). Pass the value of the cluster_prep module's brsagent_token output here. When null, the token is read from the kubernetes_secret_v1.brsagent_token resource created within this module invocation."
  type        = string
  sensitive   = true
  default     = null
}

##############################################################################
# IBM Cloud API key (still used by scripts in the root module)
##############################################################################

variable "ibmcloud_api_key" {
  description = "The IBM Cloud API key used to generate IAM tokens for scripts (cancel_pg_runs, wait-for-deregistration, etc.)."
  type        = string
  sensitive   = true
}

variable "brs_endpoint_type" {
  description = "The endpoint type to use when connecting to the Backup and Recovery service for Terraform provider operations and script calls. Allowed values are 'public' or 'private'. When a BRS VPE Gateway is active and this is set to 'private', the DSC pods reach BRS over the Virtual Private Endpoint Gateway (VPE) instead of the IBM Cloud Service Endpoint (CSE) — the BRS endpoint URL is automatically overridden to the VPE DNS hostname inside the cluster VPC."
  type        = string
  default     = "private"

  validation {
    condition     = contains(["public", "private"], var.brs_endpoint_type)
    error_message = "`brs_endpoint_type` must be 'public' or 'private'."
  }
}

variable "brs_service_type" {
  description = "The IBM Cloud service name for the Backup and Recovery instance. Use the default `backup-recovery` for production. Set to `backup-recovery-tests` to provision or connect against the test-environment service."
  type        = string
  default     = "backup-recovery"
  nullable    = false

  validation {
    condition     = contains(["backup-recovery", "backup-recovery-tests"], var.brs_service_type)
    error_message = "`brs_service_type` must be 'backup-recovery' or 'backup-recovery-tests'."
  }
}

variable "connection_env_type" {
  description = "Connection environment type to determine the required parameters for creating a new connection. Must be consistent with `kube_type` (use `kIks*` for `kubernetes`, `kRoks*` for `openshift`). Allowed values are 'kIksVpc', 'kRoksVpc', 'kRoksClassic', and 'kIksClassic'."
  type        = string

  validation {
    condition     = contains(["kIksVpc", "kRoksVpc", "kRoksClassic", "kIksClassic"], var.connection_env_type)
    error_message = "`connection_env_type` must be one of 'kIksVpc', 'kRoksVpc', 'kRoksClassic', or 'kIksClassic'."
  }
}

##############################################################################
# Use Case Control Flags
##############################################################################

variable "deployment_mode" {
  description = <<-DESC
    Deployment mode to control what components are deployed:
    - 'backup_only' (default): Registers source cluster with BRS, configures protection groups. No target cluster, no recovery.
    - 'connected_component': Registers both source + target clusters with BRS for cluster connection setup only. No backup or recovery triggered.
    - 'full_backup_recovery': End-to-end: registers clusters, triggers on-demand backup, waits for completion, executes recovery to validate.
  DESC
  type        = string
  default     = "backup_only"

  validation {
    condition     = contains(["backup_only", "connected_component", "full_backup_recovery"], var.deployment_mode)
    error_message = "`deployment_mode` must be one of 'backup_only', 'connected_component', or 'full_backup_recovery'."
  }
}

##############################################################################
# Protection Policy
##############################################################################

variable "auto_protect_policy_name" {
  description = "Name of an existing protection policy to use for auto-protect. Defaults to 'Basic', which is the out-of-the-box policy shipped with every BRS instance. The policy must already exist in the BRS instance. Only relevant when `enable_auto_protect` is `true` and `deployment_mode` is 'backup_only' or 'full_backup_recovery'."
  type        = string
  default     = "Basic"
  nullable    = false
}

variable "enable_auto_protect" {
  description = "Enable auto-protect during the initial cluster registration. This must be set to `true` on the first run; toggling it from `false` to `true` later is not supported by the underlying API and will not retroactively create the protection group."
  type        = bool
  default     = true
}
variable "backup_run_poll_timeout_minutes" {
  description = "Maximum time in minutes to poll for the first restorable backup run when recovery is enabled in a single apply."
  type        = number
  default     = 45

  validation {
    condition     = var.backup_run_poll_timeout_minutes >= 1
    error_message = "backup_run_poll_timeout_minutes must be at least 1."
  }
}

variable "backup_run_poll_interval_seconds" {
  description = "Polling interval in seconds when waiting for the first restorable backup run."
  type        = number
  default     = 30

  validation {
    condition     = var.backup_run_poll_interval_seconds >= 5
    error_message = "backup_run_poll_interval_seconds must be at least 5."
  }
}

##############################################################################
# Protection Groups (granular backup control)
##############################################################################

variable "protection_groups" {
  description = "List of protection groups for granular backup control. Each group selects specific namespaces/objects and applies a policy. Use this as an alternative to `enable_auto_protect` for fine-grained control over which workloads are backed up."
  type = list(object({
    name        = string
    policy_name = string
    description = optional(string)

    # --- Kubernetes-specific params ---
    enable_indexing       = optional(bool, true)
    leverage_csi_snapshot = optional(bool, false)
    non_snapshot_backup   = optional(bool, false)
    volume_backup_failure = optional(bool, false)

    # Objects (namespaces) to protect
    objects = optional(list(object({
      id                          = optional(number)
      name                        = optional(string)
      backup_only_pvc             = optional(bool, false)
      fail_backup_on_hook_failure = optional(bool, false)
      included_resources          = optional(list(string))
      excluded_resources          = optional(list(string))
      include_pvcs = optional(list(object({
        id   = optional(number)
        name = optional(string)
      })))
      exclude_pvcs = optional(list(object({
        id   = optional(number)
        name = optional(string)
      })))

      # Per-object label-based PV/PVC inclusion
      include_params = optional(object({
        label_combination_method = optional(string, "AND") # AND, OR
        label_vector = optional(list(object({
          key   = string
          value = string
        })))
        objects = optional(list(object({}))) # usually any or map but provider says array of objects
        selected_resources = optional(list(object({
          api_group         = optional(string)
          is_cluster_scoped = optional(bool)
          kind              = optional(string)
          name              = optional(string)
          version           = optional(string)
          resource_list = optional(list(object({
            entity_id = optional(number)
            name      = optional(string)
          })))
        })))
      }))

      # Per-object label-based PV/PVC exclusion
      exclude_params = optional(object({
        label_combination_method = optional(string, "AND")
        label_vector = optional(list(object({
          key   = string
          value = string
        })))
        objects = optional(list(object({})))
        selected_resources = optional(list(object({
          api_group         = optional(string)
          is_cluster_scoped = optional(bool)
          kind              = optional(string)
          name              = optional(string)
          version           = optional(string)
          resource_list = optional(list(object({
            entity_id = optional(number)
            name      = optional(string)
          })))
        })))
      }))

      # Quiescing rules for app-consistent backups
      quiesce_groups = optional(list(object({
        quiesce_mode = string # kQuiesceTogether, kQuiesceIndependently
        quiesce_rules = list(object({
          pod_selector_labels = optional(list(object({
            key   = string
            value = string
          })))
          pre_snapshot_hooks = list(object({
            commands      = list(string)
            container     = optional(string)
            fail_on_error = optional(bool, false)
            timeout       = optional(number)
          }))
          post_snapshot_hooks = list(object({
            commands      = list(string)
            container     = optional(string)
            fail_on_error = optional(bool, false)
            timeout       = optional(number)
          }))
        }))
      })))
    })))

    # Object IDs to exclude
    exclude_object_ids = optional(list(number))

    # Label-based namespace selection (2D arrays: inner list = AND, outer list = OR)
    # Optional source_id fallback for split-stage ("custom") deployments where source_registration is not managed in the same run.
    source_id           = optional(number)
    label_ids           = optional(list(list(number)))
    exclude_label_ids   = optional(list(list(number)))
    label_names         = optional(list(list(string)))
    exclude_label_names = optional(list(list(string)))

    # Cluster-scoped resource inclusion policy (IBM BaaS 7.3.13 / ibm provider >= 2.12.0)
    # Allowed values: kIncludeAll, kExcludeAll, kDependentOnly, kGranularSelection
    cluster_scoped_resource_inclusion_policy = optional(string)

    # Global label-based inclusion filter
    include_params = optional(object({
      label_combination_method = optional(string, "AND") # AND, OR
      label_vector = optional(list(object({
        key   = string
        value = string
      })))
      objects = optional(list(object({})))
      selected_resources = optional(list(object({
        api_group         = optional(string)
        is_cluster_scoped = optional(bool)
        kind              = optional(string)
        name              = optional(string)
        version           = optional(string)
        resource_list = optional(list(object({
          entity_id = optional(number)
          name      = optional(string)
        })))
      })))
    }))

    # Global label-based exclusion filter
    exclude_params = optional(object({
      label_combination_method = optional(string, "AND")
      label_vector = optional(list(object({
        key   = string
        value = string
      })))
      objects = optional(list(object({})))
      selected_resources = optional(list(object({
        api_group         = optional(string)
        is_cluster_scoped = optional(bool)
        kind              = optional(string)
        name              = optional(string)
        version           = optional(string)
        resource_list = optional(list(object({
          entity_id = optional(number)
          name      = optional(string)
        })))
      })))
    }))

    # --- Alert policy ---
    alert_policy = optional(object({
      backup_run_status = list(string) # kFailure, kSuccess, kSlaViolation, kWarning
      alert_targets = optional(list(object({
        email_address  = string
        language       = optional(string, "en-us")
        recipient_type = optional(string, "kTo")
      })))
      raise_object_level_failure_alert                    = optional(bool)
      raise_object_level_failure_alert_after_each_attempt = optional(bool)
      raise_object_level_failure_alert_after_last_attempt = optional(bool)
    }))

    # --- SLA ---
    sla = optional(list(object({
      backup_run_type = optional(string, "kIncremental") # kIncremental, kFull, kLog
      sla_minutes     = number
    })))

    # --- Scheduling ---
    start_time = optional(object({
      hour      = number
      minute    = number
      time_zone = optional(string, "America/Los_Angeles")
    }))

    # --- Advanced configs (key/value pairs) ---
    advanced_configs = optional(list(object({
      key   = string
      value = string
    })))

    priority           = optional(string, "kMedium") # kLow, kMedium, kHigh
    qos_policy         = optional(string)            # kBackupHDD, kBackupSSD, etc.
    is_paused          = optional(bool, false)
    abort_in_blackouts = optional(bool, false)
    pause_in_blackouts = optional(bool, false)
    delete_snapshots   = optional(bool, false) # When true, all snapshots are deleted when the Protection Group is destroyed
  }))
  default  = []
  nullable = false

  validation {
    condition = alltrue([
      for pg in var.protection_groups :
      pg.cluster_scoped_resource_inclusion_policy == null ||
      contains(["kIncludeAll", "kExcludeAll", "kDependentOnly", "kGranularSelection"], pg.cluster_scoped_resource_inclusion_policy)
    ])
    error_message = "`cluster_scoped_resource_inclusion_policy` must be null or one of 'kIncludeAll', 'kExcludeAll', 'kDependentOnly', or 'kGranularSelection'."
  }

  validation {
    condition = alltrue([
      for pg in var.protection_groups :
      !(length(coalesce(pg.label_names, [])) > 0 && length(coalesce(pg.label_ids, [])) > 0) &&
      !(length(coalesce(pg.exclude_label_names, [])) > 0 && length(coalesce(pg.exclude_label_ids, [])) > 0)
    ])
    error_message = "`label_names` conflicts with `label_ids`, and `exclude_label_names` conflicts with `exclude_label_ids`."
  }

  validation {
    condition = alltrue([
      for pg in var.protection_groups :
      pg.cluster_scoped_resource_inclusion_policy != "kGranularSelection" || (
        (length(coalesce(try(pg.include_params.selected_resources, null), [])) > 0) !=
        (length(coalesce(try(pg.exclude_params.selected_resources, null), [])) > 0)
      )
    ])
    error_message = "When `cluster_scoped_resource_inclusion_policy` is 'kGranularSelection', exactly one of `include_params.selected_resources` or `exclude_params.selected_resources` must be non-empty (mutually exclusive)."
  }

  validation {
    condition = alltrue(flatten([
      for pg in var.protection_groups : [
        for o in coalesce(pg.objects, []) : length(coalesce(o.exclude_pvcs, [])) == 0
      ]
    ]))
    error_message = "`protection_groups[*].objects[*].exclude_pvcs` is not supported with IBM provider v2.12.0 because `exclude_pvcs.id` and `exclude_pvcs.name` are computed-only in the provider schema (IBM-Cloud/terraform-provider-ibm#7163). Use `include_pvcs` or `exclude_params` instead."
  }
}

##############################################################################
# Datamover Configuration
##############################################################################

variable "datamover_service_type" {
  description = "Service type used for datamover communication during source registration. Allowed values are `kHostPort` (default, recommended), `kNodePort`, `kLoadBalancer` and `kClusterIp`."
  type        = string
  default     = "kHostPort"
  nullable    = false

  validation {
    condition     = contains(["kHostPort", "kNodePort", "kLoadBalancer", "kClusterIp"], var.datamover_service_type)
    error_message = "`datamover_service_type` must be one of 'kHostPort', 'kNodePort', 'kLoadBalancer' or 'kClusterIp'."
  }
}

variable "datamover_hostport_number" {
  description = "Host port the datamover DaemonSet listens on. Defaults to `33769`. Only used when `datamover_service_type` is `kHostPort`; ignored for the other service types. If you change it, make sure network policies and security groups allow traffic from the Data Source Connector to this port on the worker nodes."
  type        = number
  default     = 33769
  nullable    = false

  validation {
    condition     = var.datamover_hostport_number >= 1 && var.datamover_hostport_number <= 65535 && floor(var.datamover_hostport_number) == var.datamover_hostport_number
    error_message = "`datamover_hostport_number` must be an integer between 1 and 65535."
  }
}

variable "datamover_tolerations" {
  description = "Custom tolerations to apply to the cohesity-dm Data Mover DaemonSet deployed by BRS. This allows the data mover to schedule onto tainted worker nodes (e.g., GPU pools, database pools, dedicated pools) so that workloads on those nodes can be backed up. Defaults to `[{ operator = \"Exists\" }]` to tolerate all taints across the cluster. Set to `[]` to disable patching."
  type = list(object({
    key      = optional(string)
    operator = optional(string, "Equal")
    value    = optional(string)
    effect   = optional(string)
  }))
  default  = [{ operator = "Exists" }]
  nullable = false
}

variable "registration_images" {
  description = "Optional container image overrides for backup and recovery registration. If null (default), BRS uses its native default container images. For private or air-gapped registries, specify custom image locations. Must not be specified when `upgrade_mode` is `'kAlwaysAsk'` or `'kAlwaysAllow'`. Note: `velero_kubevirt_plugin_image_location` is computed-only in `ibm` provider v2.12.0 and is therefore not configurable here."
  type = object({
    data_mover                  = optional(string)
    velero                      = optional(string)
    velero_aws_plugin           = optional(string)
    velero_openshift_plugin     = optional(string)
    cohesity_dataprotect_plugin = optional(string)
    init_container              = optional(string)
  })
  default = null
}

variable "upgrade_mode" {
  description = "Controls how BRS manages upgrades of source-side Kubernetes components (Velero, DataMover, Dataprotect plugin). Allowed values: 'kManual', 'kAlwaysAsk', 'kAlwaysAllow', or null (API default 'kManual'). When set to 'kAlwaysAsk' or 'kAlwaysAllow', `registration_images` must be null."
  type        = string
  default     = null

  validation {
    condition     = var.upgrade_mode == null || contains(["kManual", "kAlwaysAsk", "kAlwaysAllow"], var.upgrade_mode)
    error_message = "`upgrade_mode` must be null or one of 'kManual', 'kAlwaysAsk', or 'kAlwaysAllow'."
  }

  validation {
    condition     = var.upgrade_mode == null || var.upgrade_mode == "kManual" || var.registration_images == null
    error_message = "`registration_images` must be null when `upgrade_mode` is 'kAlwaysAsk' or 'kAlwaysAllow'."
  }
}

variable "approve_kubernetes_component_upgrade" {
  description = "When true, creates an `ibm_backup_recovery_kubernetes_component_upgrade_action` resource with `action = \"Approve\"` to approve pending Kubernetes component upgrades for sources registered with `upgrade_mode = \"kAlwaysAsk\"`. Note: this is a one-shot action resource in Terraform state; to approve subsequent upgrades later, toggle this flag or taint/replace the resource."
  type        = bool
  default     = false
  nullable    = false
}

##############################################################################
# Recovery Variables
##############################################################################

variable "recovery_mode" {
  description = "Recovery mode: 'same-cluster' to restore within the same cluster, or 'cross-cluster' to restore to a different target cluster. Requires `deployment_mode = 'full_backup_recovery'` to take effect."
  type        = string
  default     = "same-cluster"

  validation {
    condition     = contains(["same-cluster", "cross-cluster"], var.recovery_mode)
    error_message = "recovery_mode must be either 'same-cluster' or 'cross-cluster'."
  }
}

variable "target_cluster_id" {
  description = "Target cluster ID for cross-cluster recovery or connected component setup. Required when `var.recovery_mode` is 'cross-cluster' or when `deployment_mode` is 'connected_component'. Must be a cluster already registered with the BRS instance."
  type        = string
  default     = null

  validation {
    condition = (
      var.deployment_mode == "backup_only" ||
      (var.deployment_mode == "connected_component" && var.target_cluster_id != null) ||
      (var.deployment_mode == "full_backup_recovery" && var.recovery_mode == "same-cluster") ||
      (var.deployment_mode == "full_backup_recovery" && var.recovery_mode == "cross-cluster" && var.target_cluster_id != null)
    )
    error_message = "target_cluster_id is required when deployment_mode is 'connected_component' or when recovery_mode is 'cross-cluster' in 'full_backup_recovery' mode."
  }
}

variable "target_cluster_resource_group_id" {
  description = "Resource group ID of the target cluster for cross-cluster recovery or connected component setup. Required when recovery_mode is 'cross-cluster' or when `deployment_mode` is 'connected_component'."
  type        = string
  default     = null

  validation {
    condition = (
      var.deployment_mode == "backup_only" ||
      (var.deployment_mode == "connected_component" && var.target_cluster_resource_group_id != null) ||
      (var.deployment_mode == "full_backup_recovery" && var.recovery_mode == "same-cluster") ||
      (var.deployment_mode == "full_backup_recovery" && var.recovery_mode == "cross-cluster" && var.target_cluster_resource_group_id != null)
    )
    error_message = "target_cluster_resource_group_id is required when deployment_mode is 'connected_component' or when recovery_mode is 'cross-cluster' in 'full_backup_recovery' mode."
  }
}


variable "recoveries" {
  description = "List of recovery operations to restore backups. These operations are triggered automatically after a backup run completes when recovery is enabled by the calling module. Each entry's `kubernetes_params.objects[*].snapshot_id` controls which backup is restored: supply an explicit snapshot ID to recover from any specific backup (not necessarily the one taken in the current apply), or use the `latest_snapshots` output to reference the most recent run. Supports multiple environments: Kubernetes, VMware, Physical, AWS, Azure, GCP, SQL, Oracle, and more. This variable follows the official IBM Backup Recovery provider schema. For IKS/ROKS recovery use `kubernetes_params`. See the Usage section in the README for examples."
  type = list(object({
    name                 = string
    snapshot_environment = string # kKubernetes, kVMware, kPhysical, kAWS, kAzure, kGCP, kSQL, kOracle, kView, etc.

    # Kubernetes-specific recovery parameters
    kubernetes_params = optional(object({
      recovery_action = string # RecoverNamespaces, RecoverPVs, RecoverApps

      objects = list(object({
        snapshot_id           = string
        point_in_time_usecs   = optional(number)
        protection_group_id   = optional(string)
        protection_group_name = optional(string)
        recover_from_standby  = optional(bool, false)
      }))

      # Optional namespace recovery parameters including 7.3.13 restore_hooks
      recover_namespace_params = optional(object({
        target_environment = optional(string, "kKubernetes")
        kubernetes_target_params = optional(object({
          recover_pvcs_only                = optional(bool)
          skip_cluster_compatibility_check = optional(bool)
          recover_to_new_source            = optional(bool, false)
          new_source_id                    = optional(number)
          rename_recovered_namespaces_params = optional(object({
            prefix = optional(string)
            suffix = optional(string)
          }))
          recover_cluster_scoped_resources = optional(object({
            snapshot_id = optional(string)
            included_cluster_scoped_resources = optional(object({
              selected_resources = optional(list(object({
                api_group         = optional(string)
                is_cluster_scoped = optional(bool)
                kind              = optional(string)
                name              = optional(string)
                version           = optional(string)
              })))
            }))
            excluded_cluster_scoped_resources = optional(object({
              selected_resources = optional(list(object({
                api_group         = optional(string)
                is_cluster_scoped = optional(bool)
                kind              = optional(string)
                name              = optional(string)
                version           = optional(string)
              })))
            }))
          }))
          objects = optional(list(object({
            snapshot_id          = string
            point_in_time_usecs  = optional(number)
            protection_group_id  = optional(string)
            recover_pvcs_only    = optional(bool)
            unbind_pvcs          = optional(bool)
            use_instant_recovery = optional(bool)
            restore_hooks = optional(list(object({
              name                           = optional(string)
              post_hook_error_policy         = string # kFail, kContinue
              pre_recovery_hook_timeout_secs = optional(number)
              label_selector = list(object({
                key   = string
                value = optional(string)
              }))
              pre_recovery_hooks = optional(list(object({
                command         = string
                container_image = string
                container_name  = optional(string)
                volume_mounts = optional(list(object({
                  name       = string
                  mount_path = string
                })))
              })))
              post_recovery_hooks = optional(list(object({
                command              = string
                command_timeout_secs = optional(number)
                container_name       = optional(string)
                wait_for_ready       = optional(bool)
                wait_timeout_secs    = optional(number)
              })))
            })))
          })))
        }))
      }))
    }))

    # VMware-specific recovery parameters (for future provider support)
    vmware_params = optional(object({
      recovery_action = optional(string)
      objects = optional(list(object({
        snapshot_id           = optional(string)
        point_in_time_usecs   = optional(number)
        protection_group_id   = optional(string)
        protection_group_name = optional(string)
        recover_from_standby  = optional(bool, false)
      })))
    }))

    # Physical server recovery parameters (for future provider support)
    physical_params = optional(object({
      recovery_action = optional(string)
      objects = optional(list(object({
        snapshot_id           = optional(string)
        point_in_time_usecs   = optional(number)
        protection_group_id   = optional(string)
        protection_group_name = optional(string)
      })))
    }))

    # AWS-specific recovery parameters (for future provider support)
    aws_params = optional(object({
      recovery_action = optional(string)
      objects = optional(list(object({
        snapshot_id           = optional(string)
        point_in_time_usecs   = optional(number)
        protection_group_id   = optional(string)
        protection_group_name = optional(string)
      })))
    }))

    # Azure-specific recovery parameters (for future provider support)
    azure_params = optional(object({
      recovery_action = optional(string)
      objects = optional(list(object({
        snapshot_id           = optional(string)
        point_in_time_usecs   = optional(number)
        protection_group_id   = optional(string)
        protection_group_name = optional(string)
      })))
    }))

    # GCP-specific recovery parameters (for future provider support)
    gcp_params = optional(object({
      recovery_action = optional(string)
      objects = optional(list(object({
        snapshot_id           = optional(string)
        point_in_time_usecs   = optional(number)
        protection_group_id   = optional(string)
        protection_group_name = optional(string)
      })))
    }))

    # SQL-specific recovery parameters (for future provider support)
    sql_params = optional(object({
      recovery_action = optional(string)
      objects = optional(list(object({
        snapshot_id           = optional(string)
        point_in_time_usecs   = optional(number)
        protection_group_id   = optional(string)
        protection_group_name = optional(string)
      })))
    }))

    # Oracle-specific recovery parameters (for future provider support)
    oracle_params = optional(object({
      recovery_action = optional(string)
      objects = optional(list(object({
        snapshot_id           = optional(string)
        point_in_time_usecs   = optional(number)
        protection_group_id   = optional(string)
        protection_group_name = optional(string)
      })))
    }))
  }))
  default  = []
  nullable = false

  validation {
    condition = alltrue([
      for r in var.recoveries : contains([
        "kKubernetes", "kVMware", "kPhysical", "kAWS", "kAzure",
        "kGCP", "kSQL", "kOracle", "kView", "kPuppeteer",
        "kPhysicalFiles", "kPure", "kNimble", "kAzureNative",
        "kAD", "kAWSNative", "kGCPNative", "kKVM", "kAcropolis",
        "kExchange", "kHyperV", "kHyperVVSS", "kO365", "kO365Outlook",
        "kO365PublicFolders", "kO365Teams", "kO365Group", "kO365Exchange",
        "kO365OneDrive", "kO365Sharepoint", "kCassandra", "kMongoDB",
        "kCouchbase", "kHdfs", "kHive", "kHBase", "kUDA", "kSfdc"
      ], r.snapshot_environment)
    ])
    error_message = "snapshot_environment must be a valid environment type as per IBM Backup Recovery provider documentation."
  }

  validation {
    condition = alltrue([
      for r in var.recoveries :
      try(r.kubernetes_params.recover_namespace_params.kubernetes_target_params, null) == null ? true : (
        !r.kubernetes_params.recover_namespace_params.kubernetes_target_params.recover_to_new_source ||
        r.kubernetes_params.recover_namespace_params.kubernetes_target_params.new_source_id != null
      )
    ])
    error_message = "`new_source_id` must be specified when `recover_to_new_source` is true."
  }

  validation {
    condition = alltrue(flatten([
      for r in var.recoveries : [
        for o in coalesce(try(r.kubernetes_params.recover_namespace_params.kubernetes_target_params.objects, null), []) : [
          for h in coalesce(o.restore_hooks, []) : (
            contains(["kFail", "kContinue"], h.post_hook_error_policy) &&
            length(h.label_selector) >= 1 &&
            (length(coalesce(h.pre_recovery_hooks, [])) + length(coalesce(h.post_recovery_hooks, []))) >= 1 &&
            (h.pre_recovery_hook_timeout_secs == null || (h.pre_recovery_hook_timeout_secs >= 31 && h.pre_recovery_hook_timeout_secs <= 10800)) &&
            alltrue([
              for ph in coalesce(h.post_recovery_hooks, []) : (
                !(ph.wait_for_ready == false && ph.wait_timeout_secs != null) &&
                (ph.command_timeout_secs == null || (ph.command_timeout_secs >= 1 && ph.command_timeout_secs <= 10800)) &&
                (ph.wait_timeout_secs == null || (ph.wait_timeout_secs >= 1 && ph.wait_timeout_secs <= 10800))
              )
            ])
          )
        ]
      ]
    ]))
    error_message = "Invalid `restore_hooks`: `post_hook_error_policy` must be 'kFail' or 'kContinue', `label_selector` must have at least 1 entry, at least one of `pre_recovery_hooks` or `post_recovery_hooks` must be specified, `pre_recovery_hook_timeout_secs` must be 31..10800, `command_timeout_secs` and `wait_timeout_secs` must be 1..10800, and `wait_timeout_secs` must not be set when `wait_for_ready` is false."
  }

  validation {
    condition = alltrue([
      for r in var.recoveries :
      try(r.kubernetes_params.recover_namespace_params.kubernetes_target_params.recover_cluster_scoped_resources, null) == null ? true : !(
        r.kubernetes_params.recover_namespace_params.kubernetes_target_params.recover_cluster_scoped_resources.included_cluster_scoped_resources != null &&
        r.kubernetes_params.recover_namespace_params.kubernetes_target_params.recover_cluster_scoped_resources.excluded_cluster_scoped_resources != null
      )
    ])
    error_message = "`recover_cluster_scoped_resources.included_cluster_scoped_resources` and `excluded_cluster_scoped_resources` are mutually exclusive."
  }
}
