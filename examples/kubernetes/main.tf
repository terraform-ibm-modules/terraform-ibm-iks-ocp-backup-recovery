locals {
  # When an existing BRS CRN is provided, derive its region from field [5] of the CRN
  # (e.g. "crn:v1:bluemix:public:backup-recovery:au-syd:...") so the registry module's
  # region/CRN validation always passes regardless of what var.region is set to.
  brs_region = var.existing_brs_instance_crn != null && var.existing_brs_instance_crn != "" ? element(split(":", var.existing_brs_instance_crn), 5) : var.region

  default_version = data.ibm_container_cluster_versions.cluster_versions.default_kube_version
  cluster_id      = var.cluster_name_id != null ? (var.classic_cluster ? data.ibm_container_cluster.classic_cluster_data[0].id : data.ibm_container_vpc_cluster.vpc_cluster_data[0].id) : (var.classic_cluster ? ibm_container_cluster.classic_cluster[0].id : module.iks_base[0].cluster_id)

  # VPC ID and subnet list for the BRS VPE Gateway.
  # Only relevant for VPC clusters (classic clusters cannot use VPE).
  # For new clusters these come from ibm_is_* resources created in this example.
  # For existing clusters they are auto-discovered from the cluster's worker pool subnets.
  cluster_subnet_ids = var.cluster_name_id != null && !var.classic_cluster ? distinct(flatten(
    data.ibm_container_vpc_cluster.vpc_cluster_data[0].worker_pools[*].zones[*].subnets[*].id
  )) : []

  vpc_id = !var.classic_cluster ? (var.cluster_name_id == null ? ibm_is_vpc.vpc[0].id : try(data.ibm_is_subnet.cluster_subnet[0].vpc, null)) : null
  vpc_subnets = !var.classic_cluster ? (var.cluster_name_id == null ? [
    {
      name = ibm_is_subnet.subnet_zone_1[0].name
      id   = ibm_is_subnet.subnet_zone_1[0].id
      zone = ibm_is_subnet.subnet_zone_1[0].zone
    }
    ] : [for s in data.ibm_is_subnet.cluster_subnet : {
      name = s.name
      id   = s.id
      zone = s.zone
  }]) : []

  brs_vpe_name    = var.brs_vpe_name != null ? var.brs_vpe_name : "${var.prefix}-brs-vpe"
  brs_vpe_active  = var.create_source_cluster_brs_vpe_gateway && !var.classic_cluster
  brs_vpe_subnets = { for s in local.vpc_subnets : s.zone => s... }
}
##############################################################################
# Resource Group
##############################################################################

module "resource_group" {
  source                       = "terraform-ibm-modules/resource-group/ibm"
  version                      = "1.6.1"
  resource_group_name          = var.resource_group == null ? "${var.prefix}-resource-group" : null
  existing_resource_group_name = var.resource_group
}

########################################################################################################################
# VPC + Subnet + Public Gateway
########################################################################################################################

resource "ibm_is_vpc" "vpc" {
  count                     = var.cluster_name_id == null && !var.classic_cluster ? 1 : 0
  name                      = "${var.prefix}-vpc"
  resource_group            = module.resource_group.resource_group_id
  address_prefix_management = "auto"
  tags                      = var.resource_tags
}

resource "ibm_is_public_gateway" "gateway" {
  count          = var.cluster_name_id == null && !var.classic_cluster && !var.private_only ? 1 : 0
  name           = "${var.prefix}-gateway-1"
  vpc            = ibm_is_vpc.vpc[0].id
  resource_group = module.resource_group.resource_group_id
  zone           = "${var.region}-1"
}

resource "ibm_is_subnet" "subnet_zone_1" {
  count                    = var.cluster_name_id == null && !var.classic_cluster ? 1 : 0
  name                     = "${var.prefix}-subnet-1"
  vpc                      = ibm_is_vpc.vpc[0].id
  resource_group           = module.resource_group.resource_group_id
  zone                     = "${var.region}-1"
  total_ipv4_address_count = 256
  public_gateway           = !var.private_only ? ibm_is_public_gateway.gateway[0].id : null
}

resource "time_sleep" "wait_for_subnet" {
  count           = var.cluster_name_id == null && !var.classic_cluster ? 1 : 0
  depends_on      = [ibm_is_subnet.subnet_zone_1]
  create_duration = "30s"
}

########################################################################################################################
# Classic Infrastructure: VLANs
########################################################################################################################

resource "ibm_network_vlan" "public_vlan" {
  count      = var.cluster_name_id == null && var.classic_cluster ? 1 : 0
  datacenter = var.datacenter
  type       = "PUBLIC"
}

resource "ibm_network_vlan" "private_vlan" {
  count           = var.cluster_name_id == null && var.classic_cluster ? 1 : 0
  datacenter      = var.datacenter
  type            = "PRIVATE"
  router_hostname = replace(ibm_network_vlan.public_vlan[0].router_hostname, "fcr", "bcr")
}

##############################################################################
# Create a Kubernetes cluster
##############################################################################

# Lookup the current default kube version for classic cluster
data "ibm_container_cluster_versions" "cluster_versions" {}

locals {
  cluster_vpc_subnets = var.cluster_name_id == null && !var.classic_cluster ? {
    default = [
      {
        id         = ibm_is_subnet.subnet_zone_1[0].id
        cidr_block = ibm_is_subnet.subnet_zone_1[0].ipv4_cidr_block
        zone       = ibm_is_subnet.subnet_zone_1[0].zone
      }
    ]
  } : {}

  worker_pools = [
    {
      subnet_prefix    = "default"
      pool_name        = "default"
      machine_type     = "bxf.4x16"
      operating_system = "UBUNTU_24_64"
      workers_per_zone = 2
    }
  ]
}

module "iks_base" {
  count                               = var.cluster_name_id == null && !var.classic_cluster ? 1 : 0
  source                              = "terraform-ibm-modules/base-iks-vpc/ibm"
  version                             = "1.3.11"
  resource_group_id                   = module.resource_group.resource_group_id
  region                              = var.region
  resource_tags                       = var.resource_tags
  cluster_name                        = "${var.prefix}-cluster"
  kube_version                        = var.kube_version
  vpc_id                              = ibm_is_vpc.vpc[0].id
  vpc_subnets                         = local.cluster_vpc_subnets
  worker_pools                        = local.worker_pools
  access_tags                         = var.access_tags
  force_delete_storage                = true
  disable_outbound_traffic_protection = !var.private_only
  cluster_config_endpoint_type        = var.cluster_config_endpoint_type
  addons = {
    vpc-block-csi-driver = {
      version = "5.2"
    }
  }
  depends_on = [time_sleep.wait_for_subnet]
}

resource "ibm_container_cluster" "classic_cluster" {
  #checkov:skip=CKV2_IBM_7:Public endpoint is required for testing purposes
  count                = var.cluster_name_id == null && var.classic_cluster ? 1 : 0
  name                 = "${var.prefix}-cluster"
  datacenter           = var.datacenter
  default_pool_size    = 3
  hardware             = "shared"
  kube_version         = local.default_version
  force_delete_storage = true
  machine_type         = "b3c.4x16"
  public_vlan_id       = ibm_network_vlan.public_vlan[0].id
  private_vlan_id      = ibm_network_vlan.private_vlan[0].id
  wait_till            = "Normal"
  resource_group_id    = module.resource_group.resource_group_id
  tags                 = var.resource_tags

  timeouts {
    delete = "2h"
    create = "3h"
  }
}

data "ibm_container_vpc_cluster" "vpc_cluster_data" {
  count             = var.cluster_name_id != null && !var.classic_cluster ? 1 : 0
  name              = var.cluster_name_id
  resource_group_id = module.resource_group.resource_group_id
}

data "ibm_is_subnet" "cluster_subnet" {
  count      = length(local.cluster_subnet_ids)
  identifier = local.cluster_subnet_ids[count.index]
}

data "ibm_container_cluster" "classic_cluster_data" {
  count             = var.cluster_name_id != null && var.classic_cluster ? 1 : 0
  name              = var.cluster_name_id
  resource_group_id = module.resource_group.resource_group_id
}

# Drop the legacy full-addon state entry on upgrade without disabling other addons.
removed {
  from = ibm_container_addons.existing_cluster_addons_upgrade

  lifecycle {
    destroy = false
  }
}

# For existing VPC clusters: manage only vpc-block-csi-driver with
# manage_all_addons = false so other addons (e.g. vpc-file-csi-driver, ODF) and
# their parameters_json are never modified, drifted, or stripped.
resource "ibm_container_addons" "existing_cluster_vpc_block_csi_addon" {
  count             = var.cluster_name_id != null && !var.classic_cluster ? 1 : 0
  cluster           = var.cluster_name_id
  manage_all_addons = false
  depends_on        = [data.ibm_container_vpc_cluster.vpc_cluster_data]

  addons {
    name    = "vpc-block-csi-driver"
    version = "5.2"
  }
}

data "ibm_container_cluster_config" "cluster_config" {
  cluster_name_id   = local.cluster_id
  resource_group_id = module.resource_group.resource_group_id
  admin             = true
  config_dir        = "${path.module}/kubeconfig"
  endpoint_type     = var.cluster_config_endpoint_type != "default" ? var.cluster_config_endpoint_type : null
}

# Sleep to allow RBAC sync on cluster and give the default vpc-block-csi-driver
# addon a brief settling buffer before the backup module starts.
# NOTE: Clusters enabling vpc-file-csi-driver should explicitly verify addon
# data-plane readiness (CSI controller, node DaemonSet, and ibmc-vpc-file-*
# StorageClasses) before applying the backup/recovery module.
resource "time_sleep" "wait_operators" {
  depends_on = [
    data.ibm_container_cluster_config.cluster_config,
    module.iks_base,
    ibm_container_addons.existing_cluster_vpc_block_csi_addon,
  ]
  create_duration = "60s"
}


########################################################################################################################
# BRS Instance (owned by this example)
########################################################################################################################

module "brs_instance" {
  source  = "terraform-ibm-modules/backup-recovery/ibm"
  version = "2.0.1"
  providers = {
    ibm = ibm
  }

  region                    = local.brs_region
  resource_group_id         = module.resource_group.resource_group_id
  ibmcloud_api_key          = var.ibmcloud_api_key
  instance_name             = "${var.prefix}-brs-instance"
  existing_brs_instance_crn = var.existing_brs_instance_crn != null && var.existing_brs_instance_crn != "" ? var.existing_brs_instance_crn : null
  create_new_instance       = var.existing_brs_instance_crn == null || var.existing_brs_instance_crn == ""
  connection_name           = "${var.prefix}-brs-connection-${var.classic_cluster ? "IksClassic" : "IksVpc"}"
  service_type              = var.service_type
  create_new_connection     = true
  resource_tags             = var.resource_tags
  access_tags               = var.access_tags
  endpoint_type             = var.brs_endpoint_type
  connection_env_type       = var.classic_cluster ? "kIksClassic" : "kIksVpc"
  policies = [
    {
      name              = "${var.prefix}-retention"
      create_new_policy = true
      schedule = {
        unit = "Days"
        day_schedule = {
          frequency = 1
        }
      }
      retention = {
        unit     = "Days"
        duration = 30
      }
    }
  ]
}

########################################################################################################################
# Backup & Recovery for IKS/ROKS with Data Source Connector
########################################################################################################################

module "backup_recover_protect_iks" {
  source = "../.."
  providers = {
    ibm = ibm
  }

  # ---- Cluster ----
  cluster_id                   = local.cluster_id
  cluster_resource_group_id    = module.resource_group.resource_group_id
  cluster_config_endpoint_type = var.cluster_config_endpoint_type
  use_private_cluster_endpoint = var.private_only
  kube_type                    = "kubernetes"
  ibmcloud_api_key             = var.ibmcloud_api_key
  enable_auto_protect          = true
  # Disable automatic tag addition to prevent drift with the iks_base module
  add_cluster_tags = false

  # ---- BRS prerequisite inputs (from module.brs_instance) ----
  connection_env_type      = var.classic_cluster ? "kIksClassic" : "kIksVpc"
  brs_endpoint_type        = var.brs_endpoint_type
  brs_tenant_id            = module.brs_instance.tenant_id
  brs_connection_id        = module.brs_instance.connection_id
  brs_registration_token   = module.brs_instance.registration_token
  brs_instance_guid        = module.brs_instance.brs_instance_guid
  brs_instance_crn         = module.brs_instance.brs_instance_crn
  brs_instance_public_url  = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.public"])
  brs_instance_private_url = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.private"])
  resolved_policy_ids      = module.brs_instance.resolved_policy_ids
  brs_connector_metadata   = (var.existing_brs_instance_crn == null || var.existing_brs_instance_crn == "") ? [] : module.brs_instance.brs_connector_metadata
  brs_service_type         = var.service_type

  dsc_storage_class     = var.dsc_storage_class
  dsc_worker_pool_zones = 1

  # ---- Backup Policy ----
  auto_protect_policy_name = "${var.prefix}-retention"

  protection_groups = [
    {
      # ========================================
      # Basic Configuration
      # ========================================
      name        = "${var.prefix}-advanced-pg"
      policy_name = "${var.prefix}-retention"
      description = "Comprehensive protection group demonstrating label filtering and Asia/Kolkata timezone"

      # ========================================
      # Priority & QoS
      # ========================================
      priority         = "kHigh"      # kLow, kMedium, kHigh
      qos_policy       = "kBackupSSD" # kBackupHDD, kBackupSSD, kBackupAll
      delete_snapshots = true

      # ========================================
      # Scheduling & Timing
      # ========================================
      start_time = {
        hour      = 2              # 2 AM India Standard Time
        minute    = 30             # 2:30 AM India Standard Time
        time_zone = "Asia/Kolkata" # India Standard Time
      }

      # ========================================
      # Pause & Blackout Control
      # ========================================
      is_paused = false # Set to true to pause future runs
      # abort_in_blackouts = false  # Let running backups complete
      # pause_in_blackouts = true  # Don't start new backups during blackouts

      # ========================================
      # Kubernetes-Specific Features
      # ========================================
      enable_indexing       = true  # Enable search/indexing of backed up data
      leverage_csi_snapshot = true  # Use CSI snapshots for faster backups
      non_snapshot_backup   = false # Use snapshot-based backups
      volume_backup_failure = false # Don't fail entire backup if volume fails

      # ========================================
      # Objects to Protect
      # ========================================
      objects = [
        {
          name = kubernetes_namespace_v1.test_namespaces["app"].metadata[0].name

          # Backup configuration
          backup_only_pvc             = false # Backup entire namespace, not just PVCs
          fail_backup_on_hook_failure = false # Continue backup even if hooks fail

          # Resource filtering
          included_resources = [
            "deployments",
            "statefulsets",
            "secrets"
          ]

          # DO NOT include excluded_resources when using included_resources

          # Explicitly set include_params to null to prevent API from returning empty block
          include_params = null
        }
      ]

      # ========================================
      # Label-Based Filtering (Global)
      # ========================================
      include_params = {
        label_combination_method = "OR" # Include if ANY label matches
        label_vector = [
          {
            key   = "backup-enabled"
            value = "true"
          },
          {
            key   = "environment"
            value = "production"
          }
        ]
      }

      exclude_params = {
        label_combination_method = "AND" # Exclude only if ALL labels match
        label_vector = [
          {
            key   = "backup-exclude"
            value = "true"
          }
        ]
      }

      # ========================================
      # Alerts Configuration
      # ========================================
      alert_policy = {
        backup_run_status = [
          "kFailure",
          "kSlaViolation",
          "kWarning"
        ]

        alert_targets = [
          {
            email_address  = "backup-admin@example.com"
            language       = "en-us"
            recipient_type = "kTo"
          },
          {
            email_address  = "devops-team@example.com"
            language       = "en-us"
            recipient_type = "kCc"
          }
        ]

        raise_object_level_failure_alert                    = true
        raise_object_level_failure_alert_after_last_attempt = true
        raise_object_level_failure_alert_after_each_attempt = false
      }

      # ========================================
      # SLA Configuration
      # ========================================
      sla = [
        {
          backup_run_type = "kIncremental"
          sla_minutes     = 60 # 1 hour for incremental backups
        },
        {
          backup_run_type = "kFull"
          sla_minutes     = 120 # 2 hours for full backups
        }
      ]
    },
    {
      name        = "${var.prefix}-pvc-only-pg"
      policy_name = "${var.prefix}-retention"
      description = "PVC-only protection group targeting specific included PVC"

      priority         = "kMedium"
      is_paused        = false
      delete_snapshots = true

      start_time = {
        hour      = 3
        minute    = 0
        time_zone = "Asia/Kolkata"
      }

      enable_indexing       = true
      leverage_csi_snapshot = true
      non_snapshot_backup   = false
      volume_backup_failure = false

      objects = [
        {
          name                        = kubernetes_namespace_v1.test_namespaces["pvc"].metadata[0].name
          backup_only_pvc             = true
          fail_backup_on_hook_failure = false
          include_pvcs = [
            {
              name = kubernetes_persistent_volume_claim_v1.test_pvcs["db-main"].metadata[0].name
            }
          ]
        }
      ]
    },
    {
      name        = "${var.prefix}-exclude-pvc-pg"
      policy_name = "${var.prefix}-retention"
      description = "Protection group excluding ephemeral PVC with delete_snapshots = false"

      priority         = "kLow"
      is_paused        = true
      delete_snapshots = false

      start_time = {
        hour      = 4
        minute    = 0
        time_zone = "Asia/Kolkata"
      }

      enable_indexing       = true
      leverage_csi_snapshot = true
      non_snapshot_backup   = false
      volume_backup_failure = false

      objects = [
        {
          name                        = kubernetes_namespace_v1.test_namespaces["excl"].metadata[0].name
          backup_only_pvc             = false
          fail_backup_on_hook_failure = false
          excluded_resources          = ["events", "replicasets"]
          # Exclude ephemeral PVCs by label via per-object exclude_params
          # (exclude_pvcs.{id,name} is Computed-only in ibm provider; tracked in
          # https://github.com/IBM-Cloud/terraform-provider-ibm/issues/7163).
          exclude_params = {
            label_combination_method = "AND"
            label_vector = [
              {
                key   = "data-class"
                value = "ephemeral"
              }
            ]
          }
        }
      ]
    }
  ]

  depends_on = [
    kubernetes_deployment_v1.test_workloads,
    ibm_is_virtual_endpoint_gateway_ip.brs_vpe,
  ]
  # recoveries = [{
  #   name                 = "restore-production-namespace"
  #   snapshot_environment = "kKubernetes"
  #   kubernetes_params = {
  #     recovery_action = "RecoverNamespaces"
  #     objects = [{
  #       snapshot_id         = "snapshot-123"
  #       protection_group_id = "pg-456"
  #     }]
  #   }
  # }]
  # ========================================
}

##############################################################################
# VPE Gateway — routes DSC↔BRS over IBM private backbone (VPC clusters only)
##############################################################################

data "ibm_is_security_group" "kube_vpeg_sg" {
  count = local.brs_vpe_active ? 1 : 0
  name  = "kube-vpegw-${local.vpc_id}"

  depends_on = [
    module.iks_base,
    data.ibm_container_vpc_cluster.vpc_cluster_data,
  ]
}

locals {
  brs_vpe_subnets_list = local.brs_vpe_active ? [for v in values(local.brs_vpe_subnets) : v[0]] : []
}

resource "ibm_is_subnet_reserved_ip" "brs_vpe" {
  count = length(local.brs_vpe_subnets_list)

  subnet      = local.brs_vpe_subnets_list[count.index].id
  name        = "${local.brs_vpe_name}-${replace(local.brs_vpe_subnets_list[count.index].zone, "${var.region}-", "")}"
  auto_delete = false
}

resource "ibm_is_virtual_endpoint_gateway" "brs_vpe" {
  count           = local.brs_vpe_active ? 1 : 0
  name            = local.brs_vpe_name
  vpc             = local.vpc_id
  resource_group  = module.resource_group.resource_group_id
  security_groups = [data.ibm_is_security_group.kube_vpeg_sg[0].id]

  target {
    crn           = module.brs_instance.brs_instance_crn
    resource_type = "provider_cloud_service"
  }

  depends_on = [
    ibm_is_subnet_reserved_ip.brs_vpe,
  ]
}

resource "ibm_is_virtual_endpoint_gateway_ip" "brs_vpe" {
  count = length(local.brs_vpe_subnets_list)

  gateway     = ibm_is_virtual_endpoint_gateway.brs_vpe[0].id
  reserved_ip = ibm_is_subnet_reserved_ip.brs_vpe[count.index].reserved_ip
}
