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

########################################################################################################################
# Wait for IAM to propagate subnet visibility before creating the cluster.
# Without this, the container service sometimes rejects the token as not
# authorised to view the subnet that was just created in the same apply.
########################################################################################################################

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

########################################################################################################################
# OCP Cluster
########################################################################################################################

locals {
  cluster_vpc_subnets = (var.cluster_name_id == null && !var.classic_cluster) ? {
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
      pool_name        = "default" # ibm_container_vpc_cluster automatically names default pool "default" (See https://github.com/IBM-Cloud/terraform-provider-ibm/issues/2849)
      machine_type     = "bxf.4x16"
      operating_system = "RHCOS"
      workers_per_zone = 2 # minimum of 2 is allowed when using single zone
    }
  ]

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

module "ocp_base" {
  count                               = var.cluster_name_id == null && !var.classic_cluster ? 1 : 0
  source                              = "terraform-ibm-modules/base-ocp-vpc/ibm"
  version                             = "4.1.5"
  resource_group_id                   = module.resource_group.resource_group_id
  region                              = var.region
  resource_tags                       = var.resource_tags
  cluster_name                        = "${var.prefix}-cluster"
  force_delete_storage                = true
  vpc_id                              = ibm_is_vpc.vpc[0].id
  vpc_subnets                         = local.cluster_vpc_subnets
  ocp_version                         = var.ocp_version
  worker_pools                        = local.worker_pools
  access_tags                         = var.access_tags
  ocp_entitlement                     = var.ocp_entitlement
  disable_outbound_traffic_protection = !var.private_only
  cluster_config_endpoint_type        = var.cluster_config_endpoint_type
  addons = {
    vpc-block-csi-driver = {
      version = "5.2"
    }
  }
  depends_on = [time_sleep.wait_for_subnet]
}

# Lookup the current default OpenShift version
data "ibm_container_cluster_versions" "cluster_versions" {}

locals {
  default_version = data.ibm_container_cluster_versions.cluster_versions.default_openshift_version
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
  entitlement          = var.ocp_entitlement

  timeouts {
    delete = "2h"
    create = "3h"
  }

  lifecycle {
    ignore_changes = [tags]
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

# For existing VPC clusters: manage only vpc-block-csi-driver with
# manage_all_addons = false so other addons (e.g. ODF, vpc-file-csi-driver) and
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

locals {
  cluster_id = var.cluster_name_id != null ? (var.classic_cluster ? data.ibm_container_cluster.classic_cluster_data[0].id : data.ibm_container_vpc_cluster.vpc_cluster_data[0].id) : (var.classic_cluster ? ibm_container_cluster.classic_cluster[0].id : module.ocp_base[0].cluster_id)

  cluster_name_id_for_config = var.cluster_name_id != null ? (var.classic_cluster ? data.ibm_container_cluster.classic_cluster_data[0].id : data.ibm_container_vpc_cluster.vpc_cluster_data[0].id) : (var.classic_cluster ? ibm_container_cluster.classic_cluster[0].id : module.ocp_base[0].cluster_id)
}

data "ibm_container_cluster_config" "cluster_config" {
  cluster_name_id   = local.cluster_name_id_for_config
  resource_group_id = module.resource_group.resource_group_id
  admin             = true
  config_dir        = "${path.module}/kubeconfig"
  endpoint_type     = var.cluster_config_endpoint_type != "default" ? var.cluster_config_endpoint_type : null
}

# Sleep to allow RBAC sync on cluster and give the default vpc-block-csi-driver
# addon a brief settling buffer before the backup module starts.
# NOTE: Clusters enabling vpc-file-csi-driver or openshift-data-foundation (ODF)
# should explicitly verify addon data-plane readiness (CSI controllers, node
# DaemonSets, StorageClasses, and ODF StorageCluster/ocs-storagecluster phase=Ready)
# before applying the backup/recovery module.
resource "time_sleep" "wait_operators" {
  depends_on = [
    data.ibm_container_cluster_config.cluster_config,
    module.ocp_base,
    ibm_container_addons.existing_cluster_vpc_block_csi_addon,
  ]
  create_duration = "60s"
}


########################################################################################################################
# Backup & Recovery for IKS/ROKS with Data Source Connector
########################################################################################################################


########################################################################################################################
# BRS Instance (owned by this example)
########################################################################################################################

locals {
  # When an existing BRS CRN is provided, derive its region from field [5] of the CRN
  # (e.g. "crn:v1:bluemix:public:backup-recovery:au-syd:...") so the registry module's
  # region/CRN validation always passes regardless of what var.region is set to.
  brs_region = var.existing_brs_instance_crn != null && var.existing_brs_instance_crn != "" ? element(split(":", var.existing_brs_instance_crn), 5) : var.region
}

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
  connection_name           = "${var.prefix}-brs-connection-${var.classic_cluster ? "RoksClassic" : "RoksVpc"}"
  service_type              = var.service_type
  create_new_connection     = true
  resource_tags             = var.resource_tags
  access_tags               = var.access_tags
  endpoint_type             = var.brs_endpoint_type
  connection_env_type       = var.classic_cluster ? "kRoksClassic" : "kRoksVpc"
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

module "backup_recover_protect_ocp" {
  source = "../.."
  providers = {
    ibm = ibm
  }

  # ---- Cluster ----
  cluster_id                   = local.cluster_id
  cluster_resource_group_id    = module.resource_group.resource_group_id
  cluster_config_endpoint_type = var.cluster_config_endpoint_type
  use_private_cluster_endpoint = var.private_only
  # In private_only mode (Outbound Traffic Protection enabled), ocp_base and
  # test_workloads already verify worker + CSI readiness; avoid blocking 90m on
  # non-essential web console operator status keeping the cluster in "warning".
  wait_till           = var.private_only ? "OneWorkerNodeReady" : "Normal"
  kube_type           = "openshift"
  ibmcloud_api_key    = var.ibmcloud_api_key
  enable_auto_protect = true
  # Disable automatic tag addition to prevent drift with the ocp_base module
  add_cluster_tags = false

  # ---- BRS prerequisite inputs (from module.brs_instance) ----
  connection_env_type      = var.classic_cluster ? "kRoksClassic" : "kRoksVpc"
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

  # Use kNodePort service type to validate nodeport datamover communication
  datamover_service_type = var.datamover_service_type

  # ---- Backup Policy ----
  auto_protect_policy_name = "${var.prefix}-retention"

  # Protect the multi-namespace test workloads. Referencing the namespace and PVC
  # resources (not literal strings) ensures they exist before BRS source discovery
  # resolves names to IDs. policy_name must match a policy created by
  # module.brs_instance above.
  protection_groups = [
    {
      name        = "${var.prefix}-advanced-pg"
      policy_name = "${var.prefix}-retention"
      description = "Advanced label-filtered protection group in Asia/Kolkata timezone"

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
    kubernetes_deployment_v1.test_workloads,
    ibm_is_virtual_endpoint_gateway_ip.brs_vpe,
  ]
}

##############################################################################
# VPE Gateway — routes DSC↔BRS over IBM private backbone (VPC clusters only)
##############################################################################

data "ibm_is_security_group" "kube_vpeg_sg" {
  count = local.brs_vpe_active ? 1 : 0
  name  = "kube-vpegw-${local.vpc_id}"

  depends_on = [
    module.ocp_base,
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
