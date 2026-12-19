##############################################################################
# backup-recovery-with-vpe example
#
# Demonstrates BRS VPE connectivity within a SINGLE IBM Cloud account:
#
#   - IKS VPC cluster  (created or existing)
#   - VPC + subnet + public gateway  (created when cluster_name_id = null)
#   - BRS instance  (new or existing)
#   - VPE Gateway in the cluster VPC → routes DSC↔BRS over IBM private backbone
#   - Protection group targeting var.workload_namespace
#
# For a cross-account variant (BRS in a different IBM Cloud account) see
# examples/backup-recovery-with-vpe-cross-account.
#
# Apply order (enforced by the root module's internal dependency graph):
#   VPC → subnet → cluster → VPEG → DSC Helm → source registration → PG
##############################################################################

locals {
  # When an existing BRS CRN is provided, derive its region from field [5] of the CRN
  # (e.g. "crn:v1:bluemix:public:backup-recovery:au-syd:...") so the registry module's
  # region/CRN validation always passes regardless of what var.region is set to.
  brs_region = var.existing_brs_instance_crn != null && var.existing_brs_instance_crn != "" ? element(split(":", var.existing_brs_instance_crn), 5) : var.region

  # cluster_id resolves to the newly-created cluster ID or the existing one.
  cluster_id = var.cluster_name_id != null ? data.ibm_container_vpc_cluster.vpc_cluster_data[0].name : ibm_container_vpc_cluster.vpc_cluster[0].id

  # VPC and subnet info for the VPE Gateway.
  # For a new cluster these are known at plan time from the ibm_is_* resources.
  # For an existing cluster (cluster_name_id != null) the caller must supply
  # var.vpc_id and var.vpc_subnets explicitly.
  vpc_id = var.cluster_name_id == null ? ibm_is_vpc.vpc[0].id : var.vpc_id
  vpc_subnets = var.cluster_name_id == null ? [
    {
      name = ibm_is_subnet.subnet_zone_1[0].name
      id   = ibm_is_subnet.subnet_zone_1[0].id
      zone = ibm_is_subnet.subnet_zone_1[0].zone
    }
  ] : var.vpc_subnets

  brs_vpe_name     = "${var.prefix}-brs-connection-vpe"
  brs_vpe_subnets  = { for s in local.vpc_subnets : s.zone => s }
  brs_instance_crn = module.brs_instance.brs_instance_crn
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

##############################################################################
# VPC + Subnet + Public Gateway  (only when creating a new cluster)
##############################################################################

resource "ibm_is_vpc" "vpc" {
  count                     = var.cluster_name_id == null ? 1 : 0
  name                      = "${var.prefix}-vpc"
  resource_group            = module.resource_group.resource_group_id
  address_prefix_management = "auto"
  tags                      = var.resource_tags
}

resource "ibm_is_public_gateway" "gateway" {
  count          = var.cluster_name_id == null ? 1 : 0
  name           = "${var.prefix}-gateway-1"
  vpc            = ibm_is_vpc.vpc[0].id
  resource_group = module.resource_group.resource_group_id
  zone           = "${var.region}-1"
}

resource "ibm_is_subnet" "subnet_zone_1" {
  count                    = var.cluster_name_id == null ? 1 : 0
  name                     = "${var.prefix}-subnet-1"
  vpc                      = ibm_is_vpc.vpc[0].id
  resource_group           = module.resource_group.resource_group_id
  zone                     = "${var.region}-1"
  total_ipv4_address_count = 256
  public_gateway           = ibm_is_public_gateway.gateway[0].id
}

##############################################################################
# IKS VPC Cluster  (only when creating a new cluster)
##############################################################################

resource "ibm_container_vpc_cluster" "vpc_cluster" {
  count                               = var.cluster_name_id == null ? 1 : 0
  name                                = "${var.prefix}-cluster"
  vpc_id                              = ibm_is_vpc.vpc[0].id
  flavor                              = "bxf.4x16"
  force_delete_storage                = true
  resource_group_id                   = module.resource_group.resource_group_id
  worker_count                        = 2
  disable_outbound_traffic_protection = true
  tags                                = var.resource_tags
  zones {
    subnet_id = ibm_is_subnet.subnet_zone_1[0].id
    name      = "${var.region}-1"
  }
  lifecycle {
    ignore_changes = [tags]
  }
}

# Install / upgrade vpc-block-csi-driver to 5.2 immediately after the cluster
# is created. This must complete before the backup module runs because the DSC
# PVC uses ibmc-vpc-block-metro-5iops-tier which depends on the CSI driver.
resource "ibm_container_addons" "vpc_cluster_addons" {
  count      = var.cluster_name_id == null ? 1 : 0
  cluster    = ibm_container_vpc_cluster.vpc_cluster[0].name
  depends_on = [ibm_container_vpc_cluster.vpc_cluster]

  addons {
    name    = "vpc-block-csi-driver"
    version = "5.2"
  }
  lifecycle {
    # The IBM IKS API returns additional system-managed addons (e.g. kube-audit-webhook,
    # vpc-file-csi-driver) that are not declared here. Ignoring these fields prevents
    # the consistency check from detecting a perpetual update diff after first apply.
    ignore_changes = [addons]
  }
}

##############################################################################
# Existing cluster lookup  (only when cluster_name_id is provided)
##############################################################################

data "ibm_container_vpc_cluster" "vpc_cluster_data" {
  count             = var.cluster_name_id != null ? 1 : 0
  name              = var.cluster_name_id
  resource_group_id = module.resource_group.resource_group_id
}

# For existing clusters: fetch current addons then upgrade vpc-block-csi-driver
# to 5.2 while preserving all other installed addons unchanged.
data "ibm_container_addons" "existing_cluster_addons" {
  count      = var.cluster_name_id != null ? 1 : 0
  cluster    = var.cluster_name_id
  depends_on = [data.ibm_container_vpc_cluster.vpc_cluster_data]
}

locals {
  existing_addons_map = var.cluster_name_id != null ? {
    for addon in try(data.ibm_container_addons.existing_cluster_addons[0].addons, []) :
    addon.name => addon.version
  } : {}
  merged_addons = var.cluster_name_id != null ? merge(
    local.existing_addons_map,
    { "vpc-block-csi-driver" = "5.2" }
  ) : {}
}

resource "ibm_container_addons" "existing_cluster_addons_upgrade" {
  count      = var.cluster_name_id != null ? 1 : 0
  cluster    = var.cluster_name_id
  depends_on = [data.ibm_container_addons.existing_cluster_addons]

  dynamic "addons" {
    for_each = local.merged_addons
    content {
      name    = addons.key
      version = addons.value
    }
  }
}

##############################################################################
# Cluster kubeconfig
##############################################################################

data "ibm_container_cluster_config" "cluster_config" {
  cluster_name_id   = local.cluster_id
  resource_group_id = module.resource_group.resource_group_id
  admin             = true
  config_dir        = "${path.module}/kubeconfig"
  endpoint_type     = var.cluster_config_endpoint_type != "default" ? var.cluster_config_endpoint_type : null
}

# Wait for RBAC and operator sync before the kubernetes/helm providers start
# making API calls. Without this, providers initialise before the kubeconfig
# host is populated and fall back to localhost:80.
resource "time_sleep" "wait_operators" {
  depends_on = [
    data.ibm_container_cluster_config.cluster_config,
    ibm_container_addons.vpc_cluster_addons,
    ibm_container_addons.existing_cluster_addons_upgrade,
  ]
  create_duration = "60s"
}

##############################################################################
# BRS Instance (owned by this example)
##############################################################################

module "brs_instance" {
  source  = "terraform-ibm-modules/backup-recovery/ibm"
  version = "2.0.1"
  providers = {
    ibm = ibm
  }

  region                    = local.brs_region
  resource_group_id         = module.resource_group.resource_group_id
  ibmcloud_api_key          = var.ibmcloud_api_key
  instance_name             = "${var.prefix}-brs"
  existing_brs_instance_crn = var.existing_brs_instance_crn != null && var.existing_brs_instance_crn != "" ? var.existing_brs_instance_crn : null
  create_new_instance       = var.existing_brs_instance_crn == null
  connection_name           = "${var.prefix}-brs-connection"
  service_type              = var.service_type
  create_new_connection     = true
  resource_tags             = var.resource_tags
  access_tags               = var.access_tags
  endpoint_type             = "public"
  connection_env_type       = "kIksVpc"
  policies = [
    {
      name              = "${var.prefix}-retention"
      create_new_policy = true
      schedule = {
        unit         = "Days"
        day_schedule = { frequency = 1 }
      }
      retention = {
        unit     = "Days"
        duration = 30
      }
      use_default_backup_target = true
    }
  ]
}

##############################################################################
# BRS Backup & Recovery with VPEG connectivity
##############################################################################

module "backup_recovery" {
  source = "../.."
  providers = {
    ibm = ibm
  }

  # ---- Cluster ----
  cluster_id                   = local.cluster_id
  cluster_resource_group_id    = module.resource_group.resource_group_id
  cluster_config_endpoint_type = var.cluster_config_endpoint_type
  kube_type                    = "kubernetes"
  connection_env_type          = "kIksVpc"
  ibmcloud_api_key             = var.ibmcloud_api_key
  dsc_storage_class            = "ibmc-vpc-block-metro-5iops-tier"
  dsc_worker_pool_zones        = 1
  enable_auto_protect          = false

  # ---- BRS prerequisite inputs (from module.brs_instance) ----
  # brs_endpoint_type = "public" lets Terraform (workstation/CI) reach the BRS API.
  # DSC traffic routes privately via the VPE Gateway created below.
  brs_endpoint_type        = "public"
  brs_tenant_id            = module.brs_instance.tenant_id
  brs_connection_id        = module.brs_instance.connection_id
  brs_registration_token   = module.brs_instance.registration_token
  brs_instance_guid        = module.brs_instance.brs_instance_guid
  brs_instance_crn         = module.brs_instance.brs_instance_crn
  brs_instance_public_url  = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.public"])
  brs_instance_private_url = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.private"])
  resolved_policy_ids      = module.brs_instance.resolved_policy_ids
  brs_connector_metadata   = module.brs_instance.brs_connector_metadata
  brs_service_type         = var.service_type

  protection_groups = [
    {
      name        = "${var.prefix}-advanced-pg"
      policy_name = "${var.prefix}-retention"
      description = "Advanced label-filtered protection group for ${var.workload_namespace} in Asia/Kolkata timezone"

      priority         = "kHigh"
      qos_policy       = "kBackupSSD"
      is_paused        = false
      delete_snapshots = true

      start_time = {
        hour      = 2
        minute    = 30
        time_zone = "Asia/Kolkata"
      }

      enable_indexing       = true
      leverage_csi_snapshot = true
      non_snapshot_backup   = false
      volume_backup_failure = false

      objects = [
        {
          name                        = kubernetes_namespace_v1.test_namespaces["app"].metadata[0].name
          backup_only_pvc             = false
          fail_backup_on_hook_failure = false
          included_resources = [
            "deployments",
            "statefulsets",
            "secrets"
          ]
          include_params = null
        }
      ]

      include_params = {
        label_combination_method = "OR"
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
        label_combination_method = "AND"
        label_vector = [
          {
            key   = "backup-exclude"
            value = "true"
          }
        ]
      }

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
          }
        ]
        raise_object_level_failure_alert                    = true
        raise_object_level_failure_alert_after_last_attempt = true
        raise_object_level_failure_alert_after_each_attempt = false
      }

      sla = [
        {
          backup_run_type = "kIncremental"
          sla_minutes     = 60
        },
        {
          backup_run_type = "kFull"
          sla_minutes     = 120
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

  depends_on = [kubernetes_deployment_v1.test_workloads]
}

##############################################################################
# VPE Gateway — routes DSC↔BRS over IBM private backbone
##############################################################################

data "ibm_is_security_group" "kube_vpeg_sg" {
  count = var.create_source_cluster_brs_vpe_gateway ? 1 : 0
  name  = "kube-vpegw-${local.vpc_id}"

  depends_on = [
    ibm_container_vpc_cluster.vpc_cluster,
    data.ibm_container_vpc_cluster.vpc_cluster_data,
  ]
}

locals {
  brs_vpe_subnets_list = var.create_source_cluster_brs_vpe_gateway ? values(local.brs_vpe_subnets) : []
}

resource "ibm_is_subnet_reserved_ip" "brs_vpe" {
  count = length(local.brs_vpe_subnets_list)

  subnet      = local.brs_vpe_subnets_list[count.index].id
  name        = "${local.brs_vpe_name}-${replace(local.brs_vpe_subnets_list[count.index].zone, "${var.region}-", "")}"
  auto_delete = false
}

resource "ibm_is_virtual_endpoint_gateway" "brs_vpe" {
  count           = var.create_source_cluster_brs_vpe_gateway ? 1 : 0
  name            = local.brs_vpe_name
  vpc             = local.vpc_id
  resource_group  = module.resource_group.resource_group_id
  security_groups = [data.ibm_is_security_group.kube_vpeg_sg[0].id]

  target {
    crn           = local.brs_instance_crn
    resource_type = "provider_cloud_service"
  }

  depends_on = [
    module.backup_recovery,
    ibm_is_subnet_reserved_ip.brs_vpe,
  ]
}

resource "ibm_is_virtual_endpoint_gateway_ip" "brs_vpe" {
  count = length(local.brs_vpe_subnets_list)

  gateway     = ibm_is_virtual_endpoint_gateway.brs_vpe[0].id
  reserved_ip = ibm_is_subnet_reserved_ip.brs_vpe[count.index].reserved_ip
}
