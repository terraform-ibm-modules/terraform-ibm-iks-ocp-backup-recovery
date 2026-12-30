data "ibm_container_cluster_versions" "cluster_versions" {
  count = var.enable_odf && var.odf_version == null ? 1 : 0
}

##############################################################################
# Resource Group
##############################################################################

module "resource_group" {
  source  = "terraform-ibm-modules/resource-group/ibm"
  version = "1.6.1"
  # if an existing resource group is not set (null) create a new one using prefix
  resource_group_name          = var.resource_group == null ? "${var.prefix}-resource-group" : null
  existing_resource_group_name = var.resource_group
}

########################################################################################################################
# VPC + Subnet + Public Gateway
#
# NOTE: This is a very simple VPC with single subnet in a single zone with a public gateway enabled, that will allow
# all traffic ingress/egress by default.
# For production use cases this would need to be enhanced by adding more subnets and zones for resiliency, and
# ACLs/Security Groups for network security.
########################################################################################################################

resource "ibm_is_vpc" "vpc" {
  name                      = "${var.prefix}-vpc"
  resource_group            = module.resource_group.resource_group_id
  address_prefix_management = "auto"
  tags                      = var.resource_tags
}

resource "ibm_is_public_gateway" "gateway" {
  name           = "${var.prefix}-gateway-1"
  vpc            = ibm_is_vpc.vpc.id
  resource_group = module.resource_group.resource_group_id
  zone           = "${var.region}-1"
}

resource "ibm_is_subnet" "subnet_zone_1" {
  name                     = "${var.prefix}-subnet-1"
  vpc                      = ibm_is_vpc.vpc.id
  resource_group           = module.resource_group.resource_group_id
  zone                     = "${var.region}-1"
  total_ipv4_address_count = 256
  public_gateway           = ibm_is_public_gateway.gateway.id
}

resource "ibm_is_public_gateway" "gateway_extra" {
  count          = var.multi_zone ? 2 : 0
  name           = "${var.prefix}-gateway-${count.index + 2}"
  vpc            = ibm_is_vpc.vpc.id
  resource_group = module.resource_group.resource_group_id
  zone           = "${var.region}-${count.index + 2}"
}

resource "ibm_is_subnet" "subnet_extra" {
  count                    = var.multi_zone ? 2 : 0
  name                     = "${var.prefix}-subnet-${count.index + 2}"
  vpc                      = ibm_is_vpc.vpc.id
  resource_group           = module.resource_group.resource_group_id
  zone                     = "${var.region}-${count.index + 2}"
  total_ipv4_address_count = 256
  public_gateway           = ibm_is_public_gateway.gateway_extra[count.index].id
}

########################################################################################################################
# Wait for IAM to propagate subnet visibility before creating the cluster.
# Without this, the container service sometimes rejects the token as not
# authorised to view the subnet that was just created in the same apply.
########################################################################################################################

resource "time_sleep" "wait_for_subnet" {
  depends_on      = [ibm_is_subnet.subnet_zone_1, ibm_is_subnet.subnet_extra]
  create_duration = "60s"
}

########################################################################################################################
# OCP VPC cluster (single-zone by default, 3-zone when var.multi_zone = true)
########################################################################################################################

locals {
  cluster_vpc_subnets = {
    default = concat(
      [
        {
          id         = ibm_is_subnet.subnet_zone_1.id
          cidr_block = ibm_is_subnet.subnet_zone_1.ipv4_cidr_block
          zone       = ibm_is_subnet.subnet_zone_1.zone
        }
      ],
      [
        for s in ibm_is_subnet.subnet_extra : {
          id         = s.id
          cidr_block = s.ipv4_cidr_block
          zone       = s.zone
        }
      ]
    )
  }

  worker_pools = [
    {
      subnet_prefix    = "default"
      pool_name        = "default" # ibm_container_vpc_cluster automatically names default pool "default" (See https://github.com/IBM-Cloud/terraform-provider-ibm/issues/2849)
      machine_type     = var.worker_flavor
      workers_per_zone = var.workers_per_zone != null ? var.workers_per_zone : (var.multi_zone ? 1 : 2)
      operating_system = var.use_iks ? "UBUNTU_24_64" : "RHCOS"
    }
  ]

  resolved_odf_version = var.enable_odf ? (
    var.odf_version != null ? var.odf_version : "${regex("^([0-9]+\\.[0-9]+)", data.ibm_container_cluster_versions.cluster_versions[0].default_openshift_version)[0]}.0"
  ) : null

  ocp_addons = merge(
    {
      vpc-block-csi-driver = {
        version = "5.2"
      }
    },
    var.enable_vpc_file_csi ? {
      vpc-file-csi-driver = {
        version = "2.0"
      }
    } : {},
    var.enable_odf ? {
      openshift-data-foundation = {
        version = local.resolved_odf_version
        parameters_json = jsonencode({
          osdStorageClassName       = "ibmc-vpc-block-metro-10iops-tier"
          billingType               = "advanced"
          resourceProfile           = "performance"
          osdSize                   = "512Gi"
          numOfOsd                  = "1"
          autoDiscoverDevices       = "false"
          clusterEncryption         = "false"
          hpcsEncryption            = "false"
          ignoreNoobaa              = "false"
          ocsUpgrade                = "false"
          autoDetectFlexibleScaling = "false"
        })
      }
    } : {}
  )

  iks_addons = merge(
    {
      vpc-block-csi-driver = {
        version = "5.2"
      }
    },
    var.enable_vpc_file_csi ? {
      vpc-file-csi-driver = {
        version = "2.0"
      }
    } : {}
  )

  cluster_name = "${var.prefix}-cluster"
  cluster_id   = var.use_iks ? module.iks_base[0].cluster_id : module.ocp_base[0].cluster_id
  cluster_crn  = var.use_iks ? module.iks_base[0].cluster_crn : module.ocp_base[0].cluster_crn
}

resource "terraform_data" "validate_odf_prerequisites" {
  lifecycle {
    precondition {
      condition     = !var.enable_odf || (var.multi_zone && !var.use_iks)
      error_message = "enable_odf = true requires multi_zone = true (3 subnets/zones) and use_iks = false (ROKS cluster)."
    }
  }
}

module "ocp_base" {
  count                = var.use_iks ? 0 : 1
  source               = "terraform-ibm-modules/base-ocp-vpc/ibm"
  version              = "4.1.5"
  resource_group_id    = module.resource_group.resource_group_id
  region               = var.region
  resource_tags        = var.resource_tags
  cluster_name         = local.cluster_name
  force_delete_storage = true
  vpc_id               = ibm_is_vpc.vpc.id
  ocp_version          = null
  vpc_subnets          = local.cluster_vpc_subnets
  worker_pools         = local.worker_pools
  network_plugin       = var.network_plugin
  access_tags          = []
  addons               = local.ocp_addons
  depends_on = [
    time_sleep.wait_for_subnet,
    terraform_data.validate_odf_prerequisites,
    ibm_resource_instance.kms,
    ibm_kms_key.pvc_root_key,
    ibm_iam_authorization_policy.block_storage_kms,
  ]
}

module "iks_base" {
  count                = var.use_iks ? 1 : 0
  source               = "terraform-ibm-modules/base-iks-vpc/ibm"
  version              = "1.3.11"
  resource_group_id    = module.resource_group.resource_group_id
  region               = var.region
  resource_tags        = var.resource_tags
  cluster_name         = local.cluster_name
  force_delete_storage = true
  vpc_id               = ibm_is_vpc.vpc.id
  vpc_subnets          = local.cluster_vpc_subnets
  worker_pools         = local.worker_pools
  access_tags          = []
  addons               = local.iks_addons
  depends_on = [
    time_sleep.wait_for_subnet,
    terraform_data.validate_odf_prerequisites,
    ibm_resource_instance.kms,
    ibm_kms_key.pvc_root_key,
    ibm_iam_authorization_policy.block_storage_kms,
  ]
}

data "ibm_container_cluster_config" "cluster_config" {
  cluster_name_id   = local.cluster_id
  resource_group_id = module.resource_group.resource_group_id
  admin             = true
  config_dir        = path.module
  depends_on        = [module.ocp_base, module.iks_base]
}

resource "ibm_container_vpc_worker_pool" "tainted_pool" {
  count             = var.create_tainted_worker_pool ? 1 : 0
  cluster           = local.cluster_id
  worker_pool_name  = "tainted-dedicated"
  flavor            = "bxf.4x16"
  vpc_id            = ibm_is_vpc.vpc.id
  worker_count      = 1
  resource_group_id = module.resource_group.resource_group_id

  zones {
    name      = ibm_is_subnet.subnet_zone_1.zone
    subnet_id = ibm_is_subnet.subnet_zone_1.id
  }

  labels = {
    "workload" = "dedicated"
  }

  taints {
    key    = "workload"
    value  = "dedicated"
    effect = "NoSchedule"
  }

  lifecycle {
    ignore_changes = [zones]
  }
}

resource "ibm_resource_instance" "kms" {
  count             = var.enable_kms_encryption ? 1 : 0
  name              = "${var.prefix}-kms"
  service           = "kms"
  plan              = "tiered-pricing"
  location          = var.region
  resource_group_id = module.resource_group.resource_group_id
  tags              = var.resource_tags
}

resource "ibm_kms_key" "pvc_root_key" {
  count        = var.enable_kms_encryption ? 1 : 0
  instance_id  = ibm_resource_instance.kms[0].guid
  key_name     = "${var.prefix}-pvc-root-key"
  standard_key = false
  force_delete = true
}

resource "ibm_iam_authorization_policy" "block_storage_kms" {
  count                       = var.enable_kms_encryption ? 1 : 0
  source_service_name         = "server-protect"
  target_service_name         = "kms"
  target_resource_instance_id = ibm_resource_instance.kms[0].guid
  roles                       = ["Reader"]
}
