##############################################################################
# backup-recovery-with-vpe-cross-account example
#
# Demonstrates BRS VPE connectivity across two IBM Cloud accounts:
#
#   SOURCE account  (source_ibmcloud_api_key / ibm.source provider alias)
#     - IKS VPC cluster  (created or existing)
#     - VPC + subnet + public gateway  (created when cluster_name_id = null)
#     - VPE Gateway  (ibm_is_virtual_endpoint_gateway.brs_vpe — source account)
#
#   TARGET account  (ibmcloud_api_key / default ibm provider)
#     - BRS instance  (new or existing)
#     - BRS data-source connection + registration token
#     - S2S IAM authorization policy  (module.brs_s2s_auth — target account)
#
# Apply order
# -----------
# Track A (target account, starts immediately):
#   BRS instance → connection → registration token
#   S2S IAM auth policy  (waits only for BRS instance GUID)
#
# Track B (source account, starts immediately in parallel with Track A):
#   VPC → subnet → gateway → IKS cluster
#
# Gate: S2S policy created → VPEG created (source account VPC)
# Gate: VPEG live + cluster kubeconfig ready → DSC Helm install
# → source registration → protection groups → (optional) backup + recovery
#
# After apply, exec into the DSC pod and run:
#   getent hosts <brs_private_hostname>
# The result should resolve to the VPEG reserved IP, confirming that
# DSC→BRS traffic routes through the IBM private backbone.
##############################################################################

locals {
  brs_region = var.existing_brs_instance_crn != null && var.existing_brs_instance_crn != "" ? element(split(":", var.existing_brs_instance_crn), 5) : (var.brs_region != null ? var.brs_region : var.region)

  # cluster_id: existing cluster ID or newly created cluster ID.
  cluster_id = var.cluster_name_id != null ? data.ibm_container_vpc_cluster.vpc_cluster_data[0].id : ibm_container_vpc_cluster.vpc_cluster[0].id

  # cluster_endpoint / cluster_crn: resolved from whichever source-account data
  # source or resource is active. Falls back to the private endpoint when the
  # public endpoint is empty (private-only cluster) or when private is requested.
  cluster_public_endpoint       = var.cluster_name_id != null ? data.ibm_container_vpc_cluster.vpc_cluster_data[0].public_service_endpoint_url : ibm_container_vpc_cluster.vpc_cluster[0].public_service_endpoint_url
  cluster_private_endpoint      = var.cluster_name_id != null ? data.ibm_container_vpc_cluster.vpc_cluster_data[0].private_service_endpoint_url : ibm_container_vpc_cluster.vpc_cluster[0].private_service_endpoint_url
  cluster_endpoint              = (var.cluster_config_endpoint_type != "default" || local.cluster_public_endpoint == "") ? local.cluster_private_endpoint : local.cluster_public_endpoint
  cluster_registration_endpoint = try(coalesce(local.cluster_private_endpoint, local.cluster_public_endpoint), null)
  cluster_crn                   = var.cluster_name_id != null ? data.ibm_container_vpc_cluster.vpc_cluster_data[0].crn : ibm_container_vpc_cluster.vpc_cluster[0].crn

  # vpc_id / vpc_subnets: used by ibm_is_virtual_endpoint_gateway.brs_vpe and
  # data.ibm_is_security_group.kube_vpeg_sg.
  # NEW cluster (cluster_name_id = null): taken from the ibm_is_vpc / ibm_is_subnet
  # resources created earlier in this file.
  # EXISTING cluster (cluster_name_id != null): auto-discovered from the subnets
  # attached to the cluster's worker pools (see data.ibm_is_subnet.cluster_subnet).
  vpc_id = var.cluster_name_id == null ? ibm_is_vpc.vpc[0].id : data.ibm_is_subnet.cluster_subnet[0].vpc
  vpc_subnets = var.cluster_name_id == null ? [
    {
      name = ibm_is_subnet.subnet_zone_1[0].name
      id   = ibm_is_subnet.subnet_zone_1[0].id
      zone = ibm_is_subnet.subnet_zone_1[0].zone
    }
    ] : [for s in data.ibm_is_subnet.cluster_subnet : {
      name = s.name
      id   = s.id
      zone = s.zone
  }]

  # All subnet IDs attached to the existing cluster's worker pools, de-duplicated
  # (a single-zone cluster lists the same subnet once per worker pool).
  cluster_subnet_ids = var.cluster_name_id != null ? distinct(flatten(
    data.ibm_container_vpc_cluster.vpc_cluster_data[0].worker_pools[*].zones[*].subnets[*].id
  )) : []
}

##############################################################################
# Source account identity (used for cross-account S2S policy)
# The ibm_iam_auth_token data source only exposes raw JWT strings.
# Decode the payload (middle segment) to extract the BSS account ID.
##############################################################################

data "ibm_iam_auth_token" "source_account" {
  provider = ibm.source
}

locals {
  src_jwt_raw = split(".", data.ibm_iam_auth_token.source_account.iam_access_token)[1]
  src_jwt_padded = format("%s%s",
    local.src_jwt_raw,
    substr("====", 0, (4 - (length(local.src_jwt_raw) % 4)) % 4)
  )
  source_account_id = jsondecode(
    base64decode(replace(replace(local.src_jwt_padded, "-", "+"), "_", "/"))
  ).account.bss
}

##############################################################################
# Resource groups
##############################################################################

# Source-account resource group (cluster, VPC, VPEG).
module "source_resource_group" {
  source  = "terraform-ibm-modules/resource-group/ibm"
  version = "1.6.1"
  providers = {
    ibm = ibm.source
  }
  resource_group_name          = var.source_resource_group == null ? "${var.prefix}-source-rg" : null
  existing_resource_group_name = var.source_resource_group
}

# Target-account resource group (BRS instance).
module "target_resource_group" {
  source  = "terraform-ibm-modules/resource-group/ibm"
  version = "1.6.1"
  # uses default ibm provider (target account)
  resource_group_name          = var.target_resource_group == null ? "${var.prefix}-target-rg" : null
  existing_resource_group_name = var.target_resource_group
}

##############################################################################
# Source-account VPC + subnet + gateway  (created when cluster_name_id = null)
##############################################################################

resource "ibm_is_vpc" "vpc" {
  count    = var.cluster_name_id == null ? 1 : 0
  provider = ibm.source

  name                      = "${var.prefix}-vpc"
  resource_group            = module.source_resource_group.resource_group_id
  address_prefix_management = "auto"
  tags                      = var.resource_tags
}

resource "ibm_is_public_gateway" "gateway" {
  count    = var.cluster_name_id == null ? 1 : 0
  provider = ibm.source

  name           = "${var.prefix}-gateway-1"
  vpc            = ibm_is_vpc.vpc[0].id
  resource_group = module.source_resource_group.resource_group_id
  zone           = "${var.region}-1"
}

resource "ibm_is_subnet" "subnet_zone_1" {
  count    = var.cluster_name_id == null ? 1 : 0
  provider = ibm.source

  name                     = "${var.prefix}-subnet-1"
  vpc                      = ibm_is_vpc.vpc[0].id
  resource_group           = module.source_resource_group.resource_group_id
  zone                     = "${var.region}-1"
  total_ipv4_address_count = 256
  public_gateway           = ibm_is_public_gateway.gateway[0].id
}

resource "time_sleep" "wait_for_subnet" {
  count           = var.cluster_name_id == null ? 1 : 0
  depends_on      = [ibm_is_subnet.subnet_zone_1]
  create_duration = "30s"
}

##############################################################################
# Source-account IKS cluster  (created when cluster_name_id = null)
##############################################################################

resource "ibm_container_vpc_cluster" "vpc_cluster" {
  count    = var.cluster_name_id == null ? 1 : 0
  provider = ibm.source

  name                                = "${var.prefix}-cluster"
  vpc_id                              = ibm_is_vpc.vpc[0].id
  flavor                              = "bxf.4x16"
  force_delete_storage                = true
  resource_group_id                   = module.source_resource_group.resource_group_id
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

  depends_on = [time_sleep.wait_for_subnet]
}

# Install / upgrade vpc-block-csi-driver to 5.2 immediately after the cluster
# is created. Must complete before the backup module runs because DSC PVC
# provisioning depends on the CSI driver.
resource "ibm_container_addons" "vpc_cluster_addons" {
  count             = var.cluster_name_id == null ? 1 : 0
  provider          = ibm.source
  cluster           = ibm_container_vpc_cluster.vpc_cluster[0].name
  manage_all_addons = false

  depends_on = [ibm_container_vpc_cluster.vpc_cluster]

  addons {
    name    = "vpc-block-csi-driver"
    version = "5.2"
  }
}

##############################################################################
# Existing cluster lookup  (when cluster_name_id is provided)
##############################################################################

data "ibm_container_vpc_cluster" "vpc_cluster_data" {
  count    = var.cluster_name_id != null ? 1 : 0
  provider = ibm.source

  name              = var.cluster_name_id
  resource_group_id = module.source_resource_group.resource_group_id
}

# Existing cluster: look up the subnets used by its worker pools to derive the
# VPC ID and subnet list needed for the BRS VPE gateway.
data "ibm_is_subnet" "cluster_subnet" {
  count      = length(local.cluster_subnet_ids)
  provider   = ibm.source
  identifier = local.cluster_subnet_ids[count.index]
}

# Drop the legacy full-addon state entry on upgrade without disabling other addons.
removed {
  from = ibm_container_addons.existing_cluster_addons_upgrade

  lifecycle {
    destroy = false
  }
}

# For existing clusters: manage only vpc-block-csi-driver with
# manage_all_addons = false so other addons (e.g. vpc-file-csi-driver, ODF) and
# their parameters_json are never modified, drifted, or stripped.
resource "ibm_container_addons" "existing_cluster_vpc_block_csi_addon" {
  count             = var.cluster_name_id != null ? 1 : 0
  provider          = ibm.source
  cluster           = var.cluster_name_id
  manage_all_addons = false
  depends_on        = [data.ibm_container_vpc_cluster.vpc_cluster_data]

  addons {
    name    = "vpc-block-csi-driver"
    version = "5.2"
  }

  lifecycle {
    ignore_changes = [addons]
  }
}

##############################################################################
# Cluster kubeconfig  (source account, used by kubernetes + helm providers)
##############################################################################

data "ibm_container_cluster_config" "cluster_config" {
  provider = ibm.source

  cluster_name_id   = local.cluster_id
  resource_group_id = module.source_resource_group.resource_group_id
  admin             = true
  config_dir        = "${path.module}/kubeconfig"
  endpoint_type     = var.cluster_config_endpoint_type != "default" ? var.cluster_config_endpoint_type : (local.cluster_public_endpoint == "" ? "private" : null)
}

resource "time_sleep" "wait_operators" {
  depends_on = [
    data.ibm_container_cluster_config.cluster_config,
    ibm_container_addons.vpc_cluster_addons,
    ibm_container_addons.existing_cluster_vpc_block_csi_addon,
  ]
  create_duration = "60s"
}

##############################################################################
# BRS Instance (owned by this example — target account)
##############################################################################

module "brs_instance" {
  source  = "terraform-ibm-modules/backup-recovery/ibm"
  version = "2.0.1"
  providers = {
    ibm = ibm # target account owns the BRS instance
  }

  region                    = local.brs_region
  resource_group_id         = module.target_resource_group.resource_group_id
  ibmcloud_api_key          = var.ibmcloud_api_key
  instance_name             = "${var.prefix}-brs"
  existing_brs_instance_crn = var.existing_brs_instance_crn != null && var.existing_brs_instance_crn != "" ? var.existing_brs_instance_crn : null
  create_new_instance       = var.existing_brs_instance_crn == null || var.existing_brs_instance_crn == ""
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
# BRS backup & recovery modules (Multi-Stage Invocations)
#
# In a cross-account deployment, the root module is invoked in two distinct stages:
# 1. module.source_cluster_prep: runs against the source account (ibm.source) to
#    deploy the DSC worker pool, Helm release, and Kubernetes RBAC.
# 2. module.backup_recovery: runs against the target account (ibm) to register the
#    cluster source with BRS and configure protection groups.
#
# VPE Gateway and S2S policy are created directly in this example below the
# module call (see "S2S IAM Authorization Policy" and "VPE Gateway" sections).
##############################################################################

module "source_cluster_prep" {
  source = "../.."
  providers = {
    ibm = ibm.source # source account — cluster, VPC, DSC worker pool, Helm
  }

  execution_stage              = "cluster_prep"
  cluster_id                   = local.cluster_id
  cluster_resource_group_id    = module.source_resource_group.resource_group_id
  cluster_config_endpoint_type = var.cluster_config_endpoint_type
  kube_type                    = "kubernetes"
  connection_env_type          = "kIksVpc"
  ibmcloud_api_key             = var.source_ibmcloud_api_key != null ? var.source_ibmcloud_api_key : var.ibmcloud_api_key
  dsc_storage_class            = "ibmc-vpc-block-metro-5iops-tier"
  dsc_worker_pool_zones        = 1
  enable_auto_protect          = false

  # Registration token and BRS instance metadata for DSC Helm deployment
  brs_endpoint_type      = "public"
  brs_service_type       = var.service_type
  brs_tenant_id          = module.brs_instance.tenant_id
  brs_instance_guid      = module.brs_instance.brs_instance_guid
  brs_instance_crn       = module.brs_instance.brs_instance_crn
  brs_registration_token = module.brs_instance.registration_token
  brs_connector_metadata = (var.existing_brs_instance_crn == null || var.existing_brs_instance_crn == "") ? null : module.brs_instance.brs_connector_metadata

  depends_on = [
    time_sleep.wait_operators,
    ibm_is_virtual_endpoint_gateway_ip.brs_vpe,
  ]
}

module "backup_recovery" {
  source = "../.."
  providers = {
    ibm = ibm # target account — ibm_backup_recovery_* resources
  }

  execution_stage              = "brs_management"
  cluster_id                   = local.cluster_id
  cluster_resource_group_id    = module.source_resource_group.resource_group_id
  cluster_config_endpoint_type = var.cluster_config_endpoint_type
  kube_type                    = "kubernetes"
  connection_env_type          = "kIksVpc"
  ibmcloud_api_key             = var.ibmcloud_api_key
  enable_auto_protect          = false
  # ibm_resource_tag runs with the target-account provider; Global Tagging refuses
  # to tag a resource that belongs to a different account. Disable here — tags must
  # be applied in the source account (or managed externally).
  add_cluster_tags = false

  # brsagent SA token created by module.source_cluster_prep (cluster_prep stage).
  # The brs_management stage has count=0 for kubernetes_secret_v1.brsagent_token,
  # so the token must be passed in explicitly from the cluster_prep output.
  brsagent_token = module.source_cluster_prep.brsagent_token

  # Supply cluster attributes directly so the root module does not attempt a
  # cross-account cluster lookup (which would 404 with the target-account provider).
  cluster_endpoint         = local.cluster_registration_endpoint
  kubectl_cluster_endpoint = local.cluster_endpoint
  cluster_crn              = local.cluster_crn

  # ---- BRS prerequisite inputs (from module.brs_instance — target account) ----
  # Use public endpoint so Terraform (CI/workstation) can reach the BRS API.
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
  brs_connector_metadata   = (var.existing_brs_instance_crn == null || var.existing_brs_instance_crn == "") ? null : module.brs_instance.brs_connector_metadata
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

  depends_on = [
    module.source_cluster_prep,
    kubernetes_deployment_v1.test_workloads,
    ibm_is_virtual_endpoint_gateway_ip.brs_vpe,
  ]
}

##############################################################################
# S2S IAM Authorization Policy (target/BRS account)
# Allows the source-account VPC endpoint-gateway service to resolve the BRS
# CRN across account boundaries. Created in the TARGET account (default ibm provider).
##############################################################################

module "brs_s2s_auth" {
  source  = "terraform-ibm-modules/s2s-auth/ibm"
  version = "2.3.1"

  enable_cbr = false

  service_map = {
    "brs-vpe-source-to-brs-target" = {
      source_service_name         = "is"
      source_resource_type        = "endpoint-gateway"
      source_service_account_id   = local.source_account_id
      target_service_name         = var.service_type
      target_resource_instance_id = module.brs_instance.brs_instance_guid
      roles                       = ["Viewer"]
      description                 = "Allow source-account VPC endpoint-gateway to target BRS instance ${module.brs_instance.brs_instance_guid}"
    }
  }
}

##############################################################################
# VPE Gateway (source account)
# Routes DSC↔BRS traffic over the IBM private backbone.
##############################################################################

locals {
  brs_vpe_name    = "${var.prefix}-brs-connection-vpe"
  brs_vpe_subnets = { for s in local.vpc_subnets : s.zone => s... }
}

data "ibm_is_security_group" "kube_vpeg_sg" {
  provider = ibm.source
  name     = "kube-vpegw-${local.vpc_id}"

  depends_on = [
    ibm_container_vpc_cluster.vpc_cluster,
    data.ibm_container_vpc_cluster.vpc_cluster_data,
    module.brs_s2s_auth,
  ]
}

locals {
  brs_vpe_subnets_list = [for v in values(local.brs_vpe_subnets) : v[0]]
}

resource "ibm_is_subnet_reserved_ip" "brs_vpe" {
  count    = length(local.brs_vpe_subnets_list)
  provider = ibm.source

  subnet      = local.brs_vpe_subnets_list[count.index].id
  name        = "${local.brs_vpe_name}-${replace(local.brs_vpe_subnets_list[count.index].zone, "${var.region}-", "")}"
  auto_delete = false
}

resource "ibm_is_virtual_endpoint_gateway" "brs_vpe" {
  provider        = ibm.source
  name            = local.brs_vpe_name
  vpc             = local.vpc_id
  resource_group  = module.source_resource_group.resource_group_id
  security_groups = [data.ibm_is_security_group.kube_vpeg_sg.id]

  target {
    crn           = module.brs_instance.brs_instance_crn
    resource_type = "provider_cloud_service"
  }

  depends_on = [
    module.brs_s2s_auth,
    ibm_is_subnet_reserved_ip.brs_vpe,
  ]
}

resource "ibm_is_virtual_endpoint_gateway_ip" "brs_vpe" {
  count    = length(local.brs_vpe_subnets_list)
  provider = ibm.source

  gateway     = ibm_is_virtual_endpoint_gateway.brs_vpe.id
  reserved_ip = ibm_is_subnet_reserved_ip.brs_vpe[count.index].reserved_ip
}
