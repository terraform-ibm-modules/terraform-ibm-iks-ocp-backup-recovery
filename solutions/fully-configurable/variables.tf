########################################################################################################################
# Input variables
########################################################################################################################

variable "ibmcloud_api_key" {
  type        = string
  description = "The IBM Cloud API key for the target (BRS) account. In same-account deployments this key is used for all resources."
  sensitive   = true
}

variable "source_ibmcloud_api_key" {
  type        = string
  description = "IBM Cloud API key for the source (cluster/VPC) account. Required only for cross-account deployments where the BRS instance lives in a different account from the cluster. When null (default), the default `ibmcloud_api_key` is used for both accounts."
  sensitive   = true
  default     = null
}

variable "target_ibmcloud_api_key" {
  type        = string
  description = "IBM Cloud API key for the target cluster account. When null, falls back to `source_ibmcloud_api_key`, then `ibmcloud_api_key`. Set only when the target cluster lives in a third IBM account — different from both the BRS account and the source-cluster account."
  sensitive   = true
  default     = null
}

variable "iaas_classic_username" {
  type        = string
  description = "IBM Cloud Classic Infrastructure username. Required only when `source_connection_env_type` is `kIksClassic` or `kRoksClassic`. Find it under Manage > Access (IAM) > Users > your user > VPN password > Username."
  sensitive   = true
  default     = null
}

variable "iaas_classic_api_key" {
  type        = string
  description = "IBM Cloud Classic Infrastructure API key. Required only when `source_connection_env_type` is `kIksClassic` or `kRoksClassic`. Generate it under Manage > Access (IAM) > Users > your user > API keys > Classic infrastructure API key."
  sensitive   = true
  default     = null
}

variable "provider_visibility" {
  description = "Set the visibility value for the IBM terraform provider. Supported values are `public`, `private`, `public-and-private`. [Learn more](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/guides/custom-service-endpoints)."
  type        = string
  default     = "private"

  validation {
    condition     = contains(["public", "private", "public-and-private"], var.provider_visibility)
    error_message = "Invalid visibility option. Allowed values are 'public', 'private', or 'public-and-private'."
  }
}
##############################################################################
# Cluster variables
##############################################################################

variable "source_cluster_id" {
  type        = string
  description = "The ID of the cluster to deploy the agents in."
}

variable "source_cluster_resource_group_id" {
  type        = string
  description = "The resource group ID of the cluster."
}

variable "brs_resource_group_id" {
  description = "Resource group ID in which to create the BRS instance. Defaults to `source_cluster_resource_group_id` when null (same-account deployments). Set this to a resource group in the target account when the BRS instance lives in a different IBM Cloud account from the cluster."
  type        = string
  default     = null
}

variable "vpc_block_csi_driver_version" {
  description = "Target version for the `vpc-block-csi-driver` addon on the source cluster. With `manage_all_addons = false`, the DA installs or upgrades only `vpc-block-csi-driver` to this version without modifying or removing other cluster addons. Only applies to VPC clusters — ignored for Classic."
  type        = string
  default     = "5.2"
  nullable    = false
}

variable "manage_vpc_block_csi_addon" {
  description = "Whether the DA manages the `vpc-block-csi-driver` addon on the source VPC cluster. When true (default), the DA installs or upgrades it to `vpc_block_csi_driver_version`. Set to false if addons are managed outside this DA (for example GitOps or cluster automation). The CSI driver must already be installed when this is false, because the DSC needs it for PVC provisioning. Only applies to VPC clusters."
  type        = bool
  default     = true
  nullable    = false
}

variable "add_cluster_tags" {
  description = "Whether to add BRS tags to the cluster. Set to false if you manage cluster tags externally to avoid drift. When false, you should manually add the tags 'brs-region:<region>' and 'brs-guid:<guid>' to your cluster."
  type        = bool
  default     = true
}

variable "source_cluster_config_endpoint_type" {
  description = "The type of endpoint to use for the cluster config access: `default`, `private`, `vpe`, or `link`. The `default` value uses whichever endpoint is available on the cluster (public if enabled, otherwise private). Override to `private`, `vpe`, or `link` when running from within the same or peered VPC / private Schematics agent."
  type        = string
  default     = "default"
  nullable    = false # use default if null is passed in
  validation {
    error_message = "Invalid endpoint type. Valid values are `default`, `private`, `vpe`, or `link`."
    condition     = contains(["default", "private", "vpe", "link"], var.source_cluster_config_endpoint_type)
  }
}

variable "wait_till" {
  description = "To avoid long wait times when you run your Terraform code, you can specify the stage when you want Terraform to mark the cluster resource creation as completed. Depending on what stage you choose, the cluster creation might not be fully completed and continues to run in the background. However, your Terraform code can continue to run without waiting for the cluster to be fully created. Supported args are `MasterNodeReady`, `OneWorkerNodeReady`, `IngressReady` and `Normal`."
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

##############################################################
# Deployment Mode Control
##############################################################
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

##############################################################
# Backup Related
##############################################################
variable "auto_protect_policy_name" {
  description = "Name of the protection policy (must match an entry in `policies`) to use for auto-protect. Defaults to 'Basic', which is the out-of-the-box policy shipped with every BRS instance. Only relevant when `enable_auto_protect` is true and `deployment_mode` is 'backup_only' or 'full_backup_recovery'."
  type        = string
  default     = "Basic"
  nullable    = false

  validation {
    condition     = var.deployment_mode == "connected_component" || !var.enable_auto_protect || contains([for p in coalesce(var.policies, []) : p.name], var.auto_protect_policy_name)
    error_message = "When `enable_auto_protect` is true (outside `connected_component` mode), `auto_protect_policy_name` must match an entry in `policies` (for example, `{ name = \"Basic\", create_new_policy = false }`)."
  }
}

variable "dsc_chart_uri" {
  description = "The full OCI registry URI for the Data Source Connector Helm chart, including the digest. If not specified, the chart URI is dynamically discovered from the Backup & Recovery Service connectors metadata."
  type        = string
  default     = null
}

variable "enable_auto_protect" {
  description = "Enable auto-protect during the initial cluster registration. This must be set to `true` on the first run; toggling it from `false` to `true` later is not supported by the underlying API and will not retroactively create the protection group."
  type        = bool
  default     = true
  nullable    = false
}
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
    source_id           = optional(number)
    label_ids           = optional(list(list(number)))
    exclude_label_ids   = optional(list(list(number)))
    label_names         = optional(list(list(string)))
    exclude_label_names = optional(list(list(string)))

    # Cluster-scoped resource inclusion policy (IBM BaaS 7.3.13 / ibm >= 2.12.0)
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
  default  = null
  nullable = true

  validation {
    condition = var.protection_groups == null || alltrue([
      for pg in coalesce(var.protection_groups, []) :
      pg.cluster_scoped_resource_inclusion_policy == null ||
      contains(["kIncludeAll", "kExcludeAll", "kDependentOnly", "kGranularSelection"], pg.cluster_scoped_resource_inclusion_policy)
    ])
    error_message = "`cluster_scoped_resource_inclusion_policy` must be null or one of 'kIncludeAll', 'kExcludeAll', 'kDependentOnly', or 'kGranularSelection'."
  }

  validation {
    condition = var.protection_groups == null || alltrue([
      for pg in coalesce(var.protection_groups, []) :
      !(length(coalesce(pg.label_names, [])) > 0 && length(coalesce(pg.label_ids, [])) > 0) &&
      !(length(coalesce(pg.exclude_label_names, [])) > 0 && length(coalesce(pg.exclude_label_ids, [])) > 0)
    ])
    error_message = "`label_names` conflicts with `label_ids`, and `exclude_label_names` conflicts with `exclude_label_ids`."
  }

  validation {
    condition = var.protection_groups == null || alltrue([
      for pg in coalesce(var.protection_groups, []) :
      pg.cluster_scoped_resource_inclusion_policy != "kGranularSelection" || (
        (length(coalesce(try(pg.include_params.selected_resources, null), [])) > 0) !=
        (length(coalesce(try(pg.exclude_params.selected_resources, null), [])) > 0)
      )
    ])
    error_message = "When `cluster_scoped_resource_inclusion_policy` is 'kGranularSelection', exactly one of `include_params.selected_resources` or `exclude_params.selected_resources` must be non-empty (mutually exclusive)."
  }

  validation {
    condition = var.protection_groups == null || alltrue(flatten([
      for pg in coalesce(var.protection_groups, []) : [
        for o in coalesce(pg.objects, []) : length(coalesce(o.exclude_pvcs, [])) == 0
      ]
    ]))
    error_message = "`protection_groups[*].objects[*].exclude_pvcs` is not supported with IBM provider v2.12.0 because `exclude_pvcs.id` and `exclude_pvcs.name` are computed-only in the provider schema (IBM-Cloud/terraform-provider-ibm#7163). Use `include_pvcs` or `exclude_params` instead."
  }
}


variable "dsc_namespace" {
  description = "The namespace in the cluster where the Data Source Connector will be deployed."
  type        = string
  default     = "ibm-brs-data-source-connector"
  nullable    = false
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
  default     = 3
  nullable    = false
}

variable "dsc_helm_timeout" {
  description = "Timeout in seconds for the Data Source Connector Helm deployment."
  type        = number
  default     = 7200
  nullable    = false
}

variable "source_dsc_storage_class" {
  type        = string
  description = "Storage class to use for the Data Source Connector persistent volume. By default, it uses 'ibmc-vpc-block-metro-5iops-tier' for VPC clusters and 'ibmc-block-silver' for Classic clusters."
  default     = null
}

variable "source_create_dsc_worker_pool" {
  description = "Set to `true` to create a dedicated worker pool for the Data Source Connector. For VPC clusters, one pool per zone is created, distributing `dsc_replicas` nodes across zones. For Classic clusters, a single pool is created with one node per zone; zones are attached using the VLANs of the default pool, up to `dsc_worker_pool_zones` zones. If set to `false`, the connector is deployed on existing worker nodes."
  type        = bool
  default     = true
}

variable "source_dsc_worker_pool_flavor" {
  description = "The machine flavor for the source cluster Data Source Connector worker pool. Defaults to `bxf.4x16` for VPC clusters and `b3c.4x16` for classic clusters when left at the default. Override with any compatible flavor for the cluster type (e.g. `bxf.8x32` for VPC, `b3c.8x32` for classic)."
  type        = string
  default     = "bxf.4x16"
  nullable    = false
}

variable "target_dsc_worker_pool_flavor" {
  description = "The machine flavor for the target VPC cluster Data Source Connector worker pool. Defaults to `bxf.4x16`. Override with any compatible VPC flavor (e.g. `bxf.8x32`)."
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

variable "source_brs_connection_name" {
  type        = string
  description = "Name of the connection from the Backup & Recovery Service instance to be used for protecting the cluster. If `source_brs_create_new_connection` is set to `true` (default), this will be the name of the new connection created. If set to `false`, this must be the name of an existing connection."
  nullable    = false
}

variable "existing_brs_instance_crn" {
  type        = string
  description = "CRN of the Backup & Recovery Service instance."
  default     = null
}

variable "brs_endpoint_type" {
  type        = string
  description = "The endpoint type to use when connecting to the Backup and Recovery service for Terraform provider operations and script calls. Allowed values are 'public' or 'private'."
  default     = "private"

  validation {
    condition     = contains(["public", "private"], var.brs_endpoint_type)
    error_message = "`brs_endpoint_type` must be 'public' or 'private'."
  }
}

variable "install_required_binaries" {
  type        = bool
  description = "When true (default), downloads missing CLI tools (`jq`, `kubectl`, `ibmcloud`, and the `br`/`ks` plugins) to `/tmp` if they are not already present on PATH. Set to `false` on air-gapped or pre-baked runners where all required binaries are already installed."
  default     = true
  nullable    = false
}

variable "datamover_service_type" {
  type        = string
  description = "Service type used for datamover communication during source registration. Allowed values are `kHostPort` (default, recommended), `kNodePort`, `kLoadBalancer` and `kClusterIp`."
  default     = "kHostPort"
  nullable    = false
}

variable "datamover_hostport_number" {
  type        = number
  description = "Host port the datamover DaemonSet listens on. Defaults to `33769`. Only used when `datamover_service_type` is `kHostPort`; ignored for the other service types. If you change it, make sure network policies and security groups allow traffic from the Data Source Connector to this port on the worker nodes."
  default     = 33769
  nullable    = false
}

variable "datamover_tolerations" {
  type = list(object({
    key      = optional(string)
    operator = optional(string, "Equal")
    value    = optional(string)
    effect   = optional(string)
  }))
  description = "Custom tolerations to apply to the cohesity-dm Data Mover DaemonSet deployed by BRS. This allows the data mover to schedule onto tainted worker nodes (e.g., GPU pools, database pools, dedicated pools) so that workloads on those nodes can be backed up. Defaults to `[{ operator = \"Exists\" }]` to tolerate all taints across the cluster. Set to `[]` to disable patching."
  default     = [{ operator = "Exists" }]
  nullable    = false
}

variable "registration_images" {
  type = object({
    data_mover                  = optional(string)
    velero                      = optional(string)
    velero_aws_plugin           = optional(string)
    velero_openshift_plugin     = optional(string)
    cohesity_dataprotect_plugin = optional(string)
    init_container              = optional(string)
  })
  default     = null
  description = "Optional container image overrides for backup and recovery registration. If null (default), BRS uses its native default container images. For private or air-gapped registries, specify custom image locations. Must not be specified when `upgrade_mode` is `'kAlwaysAsk'` or `'kAlwaysAllow'`. Note: `velero_kubevirt_plugin_image_location` is computed-only in `ibm` provider v2.12.0 and is therefore not configurable here."
}

variable "upgrade_mode" {
  type        = string
  default     = null
  description = "Controls how BRS manages upgrades of source-side Kubernetes components (Velero, DataMover, Dataprotect plugin). Allowed values: 'kManual', 'kAlwaysAsk', 'kAlwaysAllow', or null (API default 'kManual'). When set to 'kAlwaysAsk' or 'kAlwaysAllow', `registration_images` must be null."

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
  type        = bool
  default     = false
  nullable    = false
  description = "When true, creates an `ibm_backup_recovery_kubernetes_component_upgrade_action` resource with `action = \"Approve\"` to approve pending Kubernetes component upgrades for sources registered with `upgrade_mode = \"kAlwaysAsk\"`. Note: this is a one-shot action resource in Terraform state; to approve subsequent upgrades later, toggle this flag or taint/replace the resource."
}

variable "source_kube_type" {
  type        = string
  description = "Type of Kubernetes cluster. Allowed values are 'kubernetes' or 'openshift'."
  default     = "kubernetes"

  validation {
    condition     = contains(["kubernetes", "openshift"], var.source_kube_type)
    error_message = "`source_kube_type` must be 'kubernetes' or 'openshift'."
  }
}

variable "brs_service_type" {
  type        = string
  description = "The IBM Cloud service name for the Backup and Recovery instance. Use the default `backup-recovery` for production. Set to `backup-recovery-tests` to provision or connect against the test-environment service."
  default     = "backup-recovery"
  nullable    = false

  validation {
    condition     = contains(["backup-recovery", "backup-recovery-tests"], var.brs_service_type)
    error_message = "`brs_service_type` must be 'backup-recovery' or 'backup-recovery-tests'."
  }
}

variable "brs_instance_name" {
  type        = string
  description = "Name of the Backup & Recovery Service instance. Required only when `existing_brs_instance_crn` is not provided."
  default     = null

  validation {
    condition     = (var.existing_brs_instance_crn != null && var.existing_brs_instance_crn != "") || var.brs_instance_name != null
    error_message = "`brs_instance_name` is required when `existing_brs_instance_crn` is not provided."
  }
}

variable "create_new_brs_instance" {
  description = "Whether to provision a new Backup & Recovery Service instance. Leave as `null` (default) to infer the behaviour from `existing_brs_instance_crn` — a new instance is created when the CRN is not provided. Set to `false` to reuse an existing instance whose CRN is only known after apply."
  type        = bool
  default     = null
}

variable "source_brs_create_new_connection" {
  type        = bool
  description = "Flag to create a new connection from the Backup & Recovery Service instance to the cluster. When set to `true` (default), a new connection is created with the name specified in `source_brs_connection_name`. When `false`, it uses an existing connection matching `source_brs_connection_name`."
  default     = true
  nullable    = false
}

variable "create_source_cluster_brs_vpe_gateway" {
  description = "Set to true to create a Virtual Private Endpoint Gateway (VPEG) that routes traffic from the cluster VPC to the BRS instance over the IBM private backbone. For existing clusters, source_vpc_id and source_vpc_subnets are auto-discovered from the cluster's worker pools. When creating a new cluster in the same apply, supply source_vpc_id and source_vpc_subnets explicitly. Set to false only if you are managing the VPEG externally or do not require private connectivity."
  type        = bool
  default     = true
  nullable    = false
}

variable "source_vpc_id" {
  description = "ID of the VPC where the BRS Virtual Private Endpoint Gateway will be created. Optional when create_source_cluster_brs_vpe_gateway is true — when omitted the VPC ID is auto-discovered from the cluster's worker-pool subnets. Supply this explicitly only when the auto-discovery would pick the wrong VPC."
  type        = string
  default     = null
}

variable "source_vpc_subnets" {
  description = "List of subnets in which to bind reserved IPs for the BRS VPE Gateway. Each entry must have 'name', 'id', and 'zone'. Optional when create_source_cluster_brs_vpe_gateway is true — when omitted all subnets in the cluster VPC are discovered automatically."
  type = list(object({
    name = string
    id   = string
    zone = string
  }))
  default  = []
  nullable = false
}

variable "source_brs_vpe_name" {
  description = "Override the name of the BRS Virtual Private Endpoint Gateway. If null, the name is auto-generated as '<source_brs_connection_name>-vpe'."
  type        = string
  default     = null
}

variable "dsc_worker_pool_zones" {
  description = "Number of zones to create worker pools in. Defaults to 1 for single-zone deployments. Set to 2 or 3 for multi-zone high availability. Must be between 1 and 3."
  type        = number
  default     = 1

  validation {
    condition     = var.dsc_worker_pool_zones >= 1 && var.dsc_worker_pool_zones <= 3
    error_message = "dsc_worker_pool_zones must be between 1 and 3."
  }
}

variable "region" {
  type        = string
  description = "Region of the Backup & Recovery Service instance. Required only when `existing_brs_instance_crn` is not provided."
  default     = null

  validation {
    condition     = (var.existing_brs_instance_crn != null && var.existing_brs_instance_crn != "") || var.region != null
    error_message = "`region` is required when `existing_brs_instance_crn` is not provided."
  }
}

variable "source_cluster_region" {
  type        = string
  description = "IBM Cloud region for the source cluster provider (`ibm.source_cluster`). Only region-scoped VPC (`is`) calls depend on it: subnet lookups, the `kube-vpegw-*` security group, and the source VPE gateway. Cluster lookups use the global containers API and are unaffected. When null, falls back to `region` (the BRS instance region), which is correct when the source cluster and BRS instance share a region."
  default     = null
}

variable "target_cluster_region" {
  type        = string
  description = "IBM Cloud region of the target cluster's VPC. Used as the `region` for the `ibm.target_cluster` provider so all target VPC API calls (subnet lookups, security group, VPE gateway) use the correct region. When null, falls back to `source_cluster_region`, then `region`. Set this explicitly only when the target cluster is in a different region from the source cluster."
  default     = null
}

variable "resource_tags" {
  type        = list(string)
  description = "Add user resource tags to the Backup Recovery instance to organize, track, and manage costs."
  default     = []
}

variable "access_tags" {
  type        = list(string)
  description = "Add existing access management tags to the Backup Recovery instance to manage access."
  default     = []
}

variable "source_connection_env_type" {
  type        = string
  description = "Type of environment for the connection. Must be consistent with `source_kube_type` (use `kIks*` for `kubernetes`, `kRoks*` for `openshift`). Allowed values are 'kIksVpc', 'kIksClassic', 'kRoksVpc', 'kRoksClassic'."

  validation {
    condition     = contains(["kIksVpc", "kIksClassic", "kRoksVpc", "kRoksClassic"], var.source_connection_env_type)
    error_message = "`source_connection_env_type` must be 'kIksVpc', 'kIksClassic', 'kRoksVpc', or 'kRoksClassic'."
  }
}

variable "policies" {
  description = "A list of protection policies to create or look up. Set `create_new_policy` to `true` to create a new policy with the specified `schedule` and `retention`. Set `create_new_policy` to `false` (default) to reference an existing policy by `name`."
  type = list(object({
    name                      = string
    create_new_policy         = optional(bool, false)
    use_default_backup_target = optional(bool, true)

    # --- primary_backup_target advanced details ---
    primary_backup_target_details = optional(object({
      target_id = number
      tier_settings = optional(list(object({
        cloud_platform = string # AWS, Azure, Google, Oracle
        aws_tiering = optional(object({
          tiers = list(object({ tier_type = string, move_after = number, move_after_unit = string }))
        }))
        azure_tiering = optional(object({
          tiers = list(object({ tier_type = string, move_after = number, move_after_unit = string }))
        }))
        google_tiering = optional(object({
          tiers = list(object({ tier_type = string, move_after = number, move_after_unit = string }))
        }))
        oracle_tiering = optional(object({
          tiers = list(object({ tier_type = string, move_after = number, move_after_unit = string }))
        }))
      })))
    }))

    # --- Standard backup schedule and retention ---
    schedule = optional(object({
      unit            = string
      minute_schedule = optional(object({ frequency = number }))
      hour_schedule   = optional(object({ frequency = number }))
      day_schedule    = optional(object({ frequency = number }))
      week_schedule   = optional(object({ day_of_week = list(string) }))
      month_schedule  = optional(object({ day_of_month = optional(number), day_of_week = optional(list(string)), week_of_month = optional(string) }))
      year_schedule   = optional(object({ day_of_year = string }))
    }))
    retention = optional(object({
      duration         = number
      unit             = string
      data_lock_config = optional(object({ mode = string, unit = string, duration = number, enable_worm_on_external_target = optional(bool, false) }))
    }))

    # --- Bare Metal Recovery (BMR) ---
    bmr = optional(object({
      schedule = optional(object({
        unit            = string
        minute_schedule = optional(object({ frequency = number }))
        hour_schedule   = optional(object({ frequency = number }))
        day_schedule    = optional(object({ frequency = number }))
        week_schedule   = optional(object({ day_of_week = list(string) }))
        month_schedule  = optional(object({ day_of_month = optional(number), day_of_week = optional(list(string)), week_of_month = optional(string) }))
        year_schedule   = optional(object({ day_of_year = string }))
      }))
      retention = object({
        duration         = number
        unit             = string
        data_lock_config = optional(object({ mode = string, unit = string, duration = number, enable_worm_on_external_target = optional(bool, false) }))
      })
    }))

    # --- Continuous Data Protection (CDP) ---
    cdp = optional(object({
      retention = object({
        duration         = number
        unit             = string
        data_lock_config = optional(object({ mode = string, unit = string, duration = number, enable_worm_on_external_target = optional(bool, false) }))
      })
    }))

    # --- Database Log Backup ---
    log = optional(object({
      schedule = object({
        unit            = string
        minute_schedule = optional(object({ frequency = number }))
        hour_schedule   = optional(object({ frequency = number }))
        day_schedule    = optional(object({ frequency = number }))
        week_schedule   = optional(object({ day_of_week = list(string) }))
        month_schedule  = optional(object({ day_of_month = optional(number), day_of_week = optional(list(string)), week_of_month = optional(string) }))
        year_schedule   = optional(object({ day_of_year = string }))
      })
      retention = object({
        duration         = number
        unit             = string
        data_lock_config = optional(object({ mode = string, unit = string, duration = number, enable_worm_on_external_target = optional(bool, false) }))
      })
    }))

    # --- Storage Array Snapshot ---
    storage_array_snapshot = optional(object({
      schedule = object({
        unit            = string
        minute_schedule = optional(object({ frequency = number }))
        hour_schedule   = optional(object({ frequency = number }))
        day_schedule    = optional(object({ frequency = number }))
        week_schedule   = optional(object({ day_of_week = list(string) }))
        month_schedule  = optional(object({ day_of_month = optional(number), day_of_week = optional(list(string)), week_of_month = optional(string) }))
        year_schedule   = optional(object({ day_of_year = string }))
      })
      retention = object({
        duration         = number
        unit             = string
        data_lock_config = optional(object({ mode = string, unit = string, duration = number, enable_worm_on_external_target = optional(bool, false) }))
      })
    }))

    # --- Blackout windows ---
    blackout_window = optional(list(object({
      day = string
      start_time = object({
        hour      = number
        minute    = number
        time_zone = optional(string, "America/New_York")
      })
      end_time = object({
        hour      = number
        minute    = number
        time_zone = optional(string, "America/New_York")
      })
    })))

    # --- Run timeouts (prevent hung backup jobs) ---
    run_timeouts = optional(list(object({
      timeout_mins = number
      backup_type  = optional(string, "kRegular")
    })))

    # --- Extended retention (keep certain snapshots longer) ---
    extended_retention = optional(list(object({
      schedule = object({
        unit      = string
        frequency = number
      })
      retention = object({
        duration = number
        unit     = string
        data_lock_config = optional(object({
          mode                           = string
          unit                           = string
          duration                       = number
          enable_worm_on_external_target = optional(bool, false)
        }))
      })
      run_type  = optional(string, "Regular")
      config_id = optional(string)
    })))

    # --- Cascaded Targets Config ---
    cascaded_targets_config = optional(object({
      source_cluster_id = number
      remote_targets = list(object({
        archival_targets = optional(list(object({
          target_id           = number
          backup_run_type     = optional(string)
          config_id           = optional(string)
          copy_on_run_success = optional(bool)
          schedule = object({
            unit      = string
            frequency = optional(number)
          })
          retention = object({
            duration         = number
            unit             = string
            data_lock_config = optional(object({ mode = string, unit = string, duration = number, enable_worm_on_external_target = optional(bool, false) }))
          })
          extended_retention = optional(list(object({
            schedule = object({
              unit      = string
              frequency = number
            })
            retention = object({
              duration         = number
              unit             = string
              data_lock_config = optional(object({ mode = string, unit = string, duration = number, enable_worm_on_external_target = optional(bool, false) }))
            })
            run_type  = optional(string, "Regular")
            config_id = optional(string)
          })))
        })))
        cloud_spin_targets = optional(list(object({
          target = object({
            id = optional(number)
          })
          backup_run_type     = optional(string)
          config_id           = optional(string)
          copy_on_run_success = optional(bool)
          schedule = object({
            unit      = string
            frequency = optional(number)
          })
          retention = object({
            duration         = number
            unit             = string
            data_lock_config = optional(object({ mode = string, unit = string, duration = number, enable_worm_on_external_target = optional(bool, false) }))
          })
          log_retention = optional(object({
            duration         = number
            unit             = string
            data_lock_config = optional(object({ mode = string, unit = string, duration = number, enable_worm_on_external_target = optional(bool, false) }))
          }))
          run_timeouts = optional(list(object({
            timeout_mins = optional(number)
            backup_type  = optional(string)
          })))
        })))
        replication_targets = optional(list(object({
          target_type         = string
          backup_run_type     = optional(string)
          config_id           = optional(string)
          copy_on_run_success = optional(bool)
          schedule = object({
            unit      = string
            frequency = optional(number)
          })
          retention = object({
            duration         = number
            unit             = string
            data_lock_config = optional(object({ mode = string, unit = string, duration = number, enable_worm_on_external_target = optional(bool, false) }))
          })
          log_retention = optional(object({
            duration         = number
            unit             = string
            data_lock_config = optional(object({ mode = string, unit = string, duration = number, enable_worm_on_external_target = optional(bool, false) }))
          }))
          run_timeouts = optional(list(object({
            timeout_mins = optional(number)
            backup_type  = optional(string)
          })))
          aws_target_config = optional(object({
            region    = number
            source_id = number
          }))
          azure_target_config = optional(object({
            resource_group = optional(number)
            source_id      = number
          }))
          remote_target_config = optional(object({
            cluster_id = number
          }))
        })))
      }))
    }))
  }))
  default = [{
    name              = "Basic"
    create_new_policy = false
    schedule = {
      unit         = "Days"
      day_schedule = { frequency = 1 }
    }
    retention = {
      duration = 2
      unit     = "Days"
    }
  }]
  nullable = false

  # 1. Structural Validation
  validation {
    condition = alltrue([
      for p in var.policies : (
        p.create_new_policy == false ||
        (p.schedule != null && p.retention != null)
      )
    ])
    error_message = "When create_new_policy is true, both schedule and retention are required."
  }

  # 2. Unit Enumerations (Registry Constraint: "Allowable values: Days, Weeks, Months, Years")
  validation {
    condition = alltrue([
      for p in var.policies : p.retention == null ? true :
      contains(["Days", "Weeks", "Months", "Years"], p.retention.unit)
    ])
    error_message = "Retention unit must be one of: Days, Weeks, Months, Years."
  }

  # 3. Frequency Minimums (Registry/Cohesity Constraint: Minutes >= 7, Others >= 1)
  validation {
    condition = alltrue([
      for p in var.policies : p.schedule == null ? true : (
        (p.schedule.minute_schedule == null ? true : p.schedule.minute_schedule.frequency >= 7) &&
        (p.schedule.hour_schedule == null ? true : p.schedule.hour_schedule.frequency >= 1) &&
        (p.schedule.day_schedule == null ? true : p.schedule.day_schedule.frequency >= 1)
      )
    ])
    error_message = "Invalid frequency: Minutes must be >= 7. Hours and Days must be >= 1."
  }

  # 4. Data Lock (WORM) Modes (Registry Constraint: "Compliance" or "Administrative")
  validation {
    condition = alltrue([
      for p in var.policies : (
        p.retention == null ? true : (
          p.retention.data_lock_config == null ? true :
          contains(["Compliance", "Administrative"], p.retention.data_lock_config.mode)
        )
      )
    ])
    error_message = "Data lock mode must be 'Compliance' or 'Administrative'."
  }

  # 4b. WORM consistency: if local retention enables data_lock_config, every extended_retention entry must also enable it
  validation {
    condition = alltrue([
      for p in var.policies : (
        try(p.retention.data_lock_config, null) == null ? true : alltrue([
          for ext in coalesce(p.extended_retention, []) :
          try(ext.retention.data_lock_config, null) != null
        ])
      )
    ])
    error_message = "When local retention has `data_lock_config` (WORM), every `extended_retention` entry must also define `data_lock_config`."
  }

  # 5. Blackout Window Weekdays (Registry Constraint: Proper case day names)
  validation {
    condition = alltrue([
      for p in var.policies : p.blackout_window == null ? true : alltrue([
        for bw in p.blackout_window :
        contains(["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"], bw.day)
      ])
    ])
    error_message = "Blackout window 'day' must be the full weekday name (e.g., 'Monday')."
  }

  # 6. Run Timeouts Backup Types (Registry Constraint: kRegular, kFull, kLog, kSystem)
  validation {
    condition = alltrue([
      for p in var.policies : p.run_timeouts == null ? true : alltrue([
        for rt in p.run_timeouts :
        contains(["kRegular", "kFull", "kLog", "kSystem", "kHydrateCDP", "kStorageArraySnapshot"], rt.backup_type)
      ])
    ])
    error_message = "Invalid backup_type in run_timeouts. Allowed: kRegular, kFull, kLog, kSystem, kHydrateCDP, kStorageArraySnapshot."
  }

  # 7. Tiering Platform Cross-Check
  # Ensures user doesn't provide azure_tiering when cloud_platform is "AWS"
  validation {
    condition = alltrue([
      for p in var.policies : (
        p.primary_backup_target_details == null ? true : (
          p.primary_backup_target_details.tier_settings == null ? true : alltrue([
            for ts in p.primary_backup_target_details.tier_settings : (
              (ts.cloud_platform == "AWS" ? ts.aws_tiering != null : true) &&
              (ts.cloud_platform == "Azure" ? ts.azure_tiering != null : true) &&
              (ts.cloud_platform == "Oracle" ? ts.oracle_tiering != null : true) &&
              (ts.cloud_platform == "Google" ? ts.google_tiering != null : true)
            )
          ])
        )
      )
    ])
    error_message = "The tiering configuration block must match the selected cloud_platform (e.g., provide 'aws_tiering' for 'AWS')."
  }
}


##############################################################################
# Recovery Configuration
##############################################################################

variable "recovery_type" {
  description = "Type of recovery to perform. 'same-cluster' restores to the original cluster with a namespace prefix. 'cross-cluster' restores to a different target cluster."
  type        = string
  default     = "same-cluster"
  nullable    = false

  validation {
    condition     = contains(["same-cluster", "cross-cluster"], var.recovery_type)
    error_message = "`recovery_type` must be 'same-cluster' or 'cross-cluster'."
  }
}

variable "recovery_namespace_prefix" {
  description = "Prefix to add to namespace names during recovery. For example, 'restored-' will create 'restored-myapp' from 'myapp'."
  type        = string
  default     = "restored-"
  nullable    = false
}

variable "recovery_protection_group_name" {
  description = "Name of the Terraform-managed protection group to recover from when `deployment_mode` is `full_backup_recovery` and `protection_groups` contains more than one entry. When null and only one protection group is defined, that group is used automatically. When null and `enable_auto_protect` is true, the BRS auto-protect group is used. **Required** when `protection_groups` has more than one entry — omitting it will silently recover from the first group."
  type        = string
  default     = null

  validation {
    condition = !(
      var.recovery_protection_group_name == null &&
      var.deployment_mode == "full_backup_recovery" &&
      try(length(var.protection_groups), 0) > 1
    )
    error_message = "When deployment_mode is 'full_backup_recovery' and more than one protection_group is defined, you must set recovery_protection_group_name to specify which group to recover from."
  }
}

variable "recovery_wait_timeout_minutes" {
  description = "Maximum time in minutes to wait for a backup to complete before triggering recovery."
  type        = number
  default     = 45
  nullable    = false

  validation {
    condition     = var.recovery_wait_timeout_minutes >= 1 && var.recovery_wait_timeout_minutes <= 120
    error_message = "`recovery_wait_timeout_minutes` must be between 1 and 120 minutes."
  }
}

variable "recovery_poll_interval_seconds" {
  description = "Interval in seconds between backup status checks while waiting for backup completion."
  type        = number
  default     = 30
  nullable    = false

  validation {
    condition     = var.recovery_poll_interval_seconds >= 10 && var.recovery_poll_interval_seconds <= 300
    error_message = "`recovery_poll_interval_seconds` must be between 10 and 300 seconds."
  }
}

##############################################################################
# Cross-Cluster Recovery Configuration
##############################################################################

variable "target_cluster_id" {
  description = "Target cluster ID for cross-cluster recovery or connected-component setup. Required when `deployment_mode` is 'connected_component' or when `deployment_mode` is 'full_backup_recovery' and `recovery_type` is 'cross-cluster'."
  type        = string
  default     = null

  validation {
    condition     = !((var.deployment_mode == "full_backup_recovery" && var.recovery_type == "cross-cluster") || var.deployment_mode == "connected_component") || var.target_cluster_id != null
    error_message = "`target_cluster_id` is required when `deployment_mode` is 'connected_component' or when `deployment_mode` is 'full_backup_recovery' and `recovery_type` is 'cross-cluster'."
  }
}

variable "target_cluster_resource_group_id" {
  description = "Target cluster resource group ID for cross-cluster recovery or connected-component setup. Required when `deployment_mode` is 'connected_component' or when `deployment_mode` is 'full_backup_recovery' and `recovery_type` is 'cross-cluster'."
  type        = string
  default     = null

  validation {
    condition     = !((var.deployment_mode == "full_backup_recovery" && var.recovery_type == "cross-cluster") || var.deployment_mode == "connected_component") || var.target_cluster_resource_group_id != null
    error_message = "`target_cluster_resource_group_id` is required when `deployment_mode` is 'connected_component' or when `deployment_mode` is 'full_backup_recovery' and `recovery_type` is 'cross-cluster'."
  }
}

variable "target_cluster_config_endpoint_type" {
  description = "Endpoint type for target cluster config access in cross-cluster recovery. Valid values: 'default', 'private', 'vpe', 'link'. The 'default' value uses whichever endpoint is available on the target cluster (public if enabled, otherwise private). Override to 'private', 'vpe', or 'link' when running from within the same or peered VPC / private Schematics agent."
  type        = string
  default     = "default"
  nullable    = false

  validation {
    condition     = contains(["default", "private", "vpe", "link"], var.target_cluster_config_endpoint_type)
    error_message = "`target_cluster_config_endpoint_type` must be 'default', 'private', 'vpe', or 'link'."
  }
}

variable "target_connection_env_type" {
  type        = string
  description = "Connection environment type for the target VPC cluster. Allowed values are 'kIksVpc' and 'kRoksVpc' (Classic target clusters are not supported). When null (default), falls back to `source_connection_env_type` (must be set explicitly when `source_connection_env_type` is Classic)."
  default     = null

  validation {
    condition     = var.target_connection_env_type == null || contains(["kIksVpc", "kRoksVpc"], var.target_connection_env_type)
    error_message = "`target_connection_env_type` must be null, 'kIksVpc', or 'kRoksVpc'. Classic target clusters are not supported."
  }

  validation {
    condition = !(
      (var.deployment_mode == "connected_component" || (var.deployment_mode == "full_backup_recovery" && var.recovery_type == "cross-cluster")) &&
      var.target_connection_env_type == null &&
      contains(["kIksClassic", "kRoksClassic"], var.source_connection_env_type)
    )
    error_message = "Classic target clusters are not supported. When `source_connection_env_type` is Classic and a target cluster is deployed (`connected_component` or `cross-cluster` recovery), explicitly set `target_connection_env_type` to 'kIksVpc' or 'kRoksVpc'."
  }
}

variable "target_kube_type" {
  type        = string
  description = "Type of the target Kubernetes cluster. Allowed values are 'kubernetes' (IKS) or 'openshift' (ROKS). When null (default), falls back to `source_kube_type`. Set this explicitly when the source and target clusters are of different types — for example, when backing up from an IKS cluster and recovering to a ROKS cluster, or vice-versa."
  default     = null

  validation {
    condition     = var.target_kube_type == null || contains(["kubernetes", "openshift"], var.target_kube_type)
    error_message = "`target_kube_type` must be 'kubernetes' or 'openshift'."
  }
}

variable "target_brs_connection_name" {
  description = "Name for the BRS connection to the target cluster in cross-cluster recovery or connected component setup. If null, defaults to '{target_cluster_id}-target-connection'."
  type        = string
  default     = null
}

variable "target_brs_create_new_connection" {
  description = "Whether to create a new BRS connection for the target cluster. Set to `false` to reuse an existing connection matching `target_brs_connection_name`. Defaults to `true`."
  type        = bool
  default     = true
  nullable    = false
}

variable "target_dsc_storage_class" {
  description = "Storage class for the Data Source Connector persistent volume on the target VPC cluster. When null (default), it automatically uses 'ibmc-vpc-block-metro-5iops-tier'."
  type        = string
  default     = null
}

variable "target_create_dsc_worker_pool" {
  description = "Create dedicated worker pool for Data Source Connector on target cluster in cross-cluster recovery."
  type        = bool
  default     = true
  nullable    = false
}

variable "create_target_cluster_brs_vpe_gateway" {
  description = "Set to true to create a Virtual Private Endpoint Gateway (VPEG) in the target cluster's VPC, routing its DSC traffic to the BRS instance over the IBM private backbone. Required when the target cluster is in a different VPC from the source cluster and private connectivity is needed. Mirrors create_source_cluster_brs_vpe_gateway but applies to the target cluster registration."
  type        = bool
  default     = false
  nullable    = false
}

variable "target_vpc_id" {
  description = "ID of the VPC where the target cluster's BRS Virtual Private Endpoint Gateway will be created. Optional when create_target_cluster_brs_vpe_gateway is true — when omitted the VPC ID is auto-discovered from the target cluster's worker-pool subnets. Supply explicitly only when auto-discovery would pick the wrong VPC."
  type        = string
  default     = null
}

variable "target_vpc_subnets" {
  description = "List of subnets in which to bind reserved IPs for the target cluster's BRS VPE Gateway. Each entry must have 'name', 'id', and 'zone'. Optional when create_target_cluster_brs_vpe_gateway is true — when omitted all subnets in the target cluster VPC are discovered automatically."
  type = list(object({
    name = string
    id   = string
    zone = string
  }))
  default  = []
  nullable = false
}

variable "target_brs_vpe_name" {
  description = "Override the name of the BRS Virtual Private Endpoint Gateway for the target cluster. If null, the name is auto-generated as '<target_brs_connection_name>-vpe'."
  type        = string
  default     = null
}


variable "recovery_storage_class_mapping" {
  description = "Maps source storage class names to target storage class names during cross-cluster recovery. Required when recovering from a Classic IKS/ROKS cluster to a VPC IKS/ROKS cluster, because Classic storage classes (e.g. ibmc-block-silver) do not exist on VPC clusters. Both key and value must be exact storage class names as they appear in Kubernetes. The default covers every Classic IKS/ROKS block storage class mapped to its nearest VPC block equivalent using metro classes (WaitForFirstConsumer binding, correct for multi-zone VPC clusters). Override or extend this map if your source PVCs use different storage classes, or if your target cluster requires non-metro classes (Immediate binding). File storage classes (ibmc-file-*) cannot be mapped to VPC block — omit them and reconfigure those PVCs manually after recovery. Leave empty only when the source and target clusters share identical storage class names."
  type        = map(string)
  nullable    = false
  default = {
    "ibmc-block-bronze"        = "ibmc-vpc-block-metro-general-purpose"
    "ibmc-block-silver"        = "ibmc-vpc-block-metro-5iops-tier"
    "ibmc-block-gold"          = "ibmc-vpc-block-metro-10iops-tier"
    "ibmc-block-custom"        = "ibmc-vpc-block-metro-custom"
    "ibmc-block-retain-bronze" = "ibmc-vpc-block-metro-retain-general-purpose"
    "ibmc-block-retain-silver" = "ibmc-vpc-block-metro-retain-5iops-tier"
    "ibmc-block-retain-gold"   = "ibmc-vpc-block-metro-retain-10iops-tier"
    "ibmc-block-retain-custom" = "ibmc-vpc-block-metro-retain-custom"
  }
}
