##############################################################################
# backup-recovery-cross-cluster example
#
# Demonstrates BRS VPE connectivity for two clusters within the SAME IBM Cloud
# account — a source cluster that is backed up and a target cluster that
# receives cross-cluster recoveries.
#
# Both clusters live in the same account but in separate VPCs so that each
# gets its own VPE Gateway bound to the BRS instance.
#
#   SOURCE cluster  (ibm / ibm.source_cluster = ibm)
#     - IKS VPC cluster  (created or existing)
#     - VPC + subnet + public gateway  (created when source_cluster_name_id = null)
#     - VPE Gateway bound to source VPC  (create_source_cluster_brs_vpe_gateway = true)
#
#   TARGET cluster  (ibm / ibm.source_cluster = ibm)
#     - IKS VPC cluster  (created or existing)
#     - VPC + subnet + public gateway  (created when target_cluster_name_id = null)
#     - VPE Gateway bound to target VPC  (create_source_cluster_brs_vpe_gateway = true)
#
# The BRS instance is created once (by module.brs_instance) and shared between
# module.source_backup_recovery and module.target_backup_recovery.
# Each cluster gets its own data-source connection (module.brs_target_connection).
#
# Apply order (enforced by the module's internal dependency graph)
# -----------------------------------------------------------------------
# Track A: BRS instance → source connection → source registration token
# Track B: source VPC → source cluster
# Gate: source VPEG live + source cluster ready → DSC Helm → source registration
#
# Track C: target VPC → target cluster
# Gate: target VPEG live + target cluster ready → target DSC Helm → target registration
# Gate: target registration complete → backup polling → cross-cluster recovery
#
# After apply, exec into the DSC pod on each cluster and run:
#   getent hosts <brs_private_hostname>
# The result should resolve to the VPEG reserved IP, confirming that
# DSC→BRS traffic routes through the IBM private backbone.
##############################################################################

locals {
  # When an existing BRS CRN is provided, derive its region from field [5] of the CRN
  # (e.g. "crn:v1:bluemix:public:backup-recovery:au-syd:...") so the registry module's
  # region/CRN validation always passes regardless of what var.region is set to.
  brs_region = var.existing_brs_instance_crn != null && var.existing_brs_instance_crn != "" ? element(split(":", var.existing_brs_instance_crn), 5) : var.region

  source_cluster_id = var.source_cluster_name_id != null ? data.ibm_container_vpc_cluster.source_cluster_data[0].id : ibm_container_vpc_cluster.source_cluster[0].id
  target_cluster_id = var.target_cluster_name_id != null ? data.ibm_container_vpc_cluster.target_cluster_data[0].id : ibm_container_vpc_cluster.target_cluster[0].id

  source_cluster_subnet_ids = var.source_cluster_name_id != null ? distinct(flatten(
    data.ibm_container_vpc_cluster.source_cluster_data[0].worker_pools[*].zones[*].subnets[*].id
  )) : []
  target_cluster_subnet_ids = var.target_cluster_name_id != null ? distinct(flatten(
    data.ibm_container_vpc_cluster.target_cluster_data[0].worker_pools[*].zones[*].subnets[*].id
  )) : []

  # VPC ID and subnet list for the source VPE Gateway.
  source_vpc_id = var.source_cluster_name_id == null ? ibm_is_vpc.source_vpc[0].id : try(data.ibm_is_subnet.source_cluster_subnet[0].vpc, null)
  source_vpc_subnets = var.source_cluster_name_id == null ? [
    {
      name = ibm_is_subnet.source_subnet[0].name
      id   = ibm_is_subnet.source_subnet[0].id
      zone = ibm_is_subnet.source_subnet[0].zone
    }
    ] : [for s in data.ibm_is_subnet.source_cluster_subnet : {
      name = s.name
      id   = s.id
      zone = s.zone
  }]

  # VPC ID and subnet list for the target VPE Gateway.
  target_vpc_id = var.target_cluster_name_id == null ? ibm_is_vpc.target_vpc[0].id : try(data.ibm_is_subnet.target_cluster_subnet[0].vpc, null)
  target_vpc_subnets = var.target_cluster_name_id == null ? [
    {
      name = ibm_is_subnet.target_subnet[0].name
      id   = ibm_is_subnet.target_subnet[0].id
      zone = ibm_is_subnet.target_subnet[0].zone
    }
    ] : [for s in data.ibm_is_subnet.target_cluster_subnet : {
      name = s.name
      id   = s.id
      zone = s.zone
  }]

  # Namespace created on the source cluster for the test workload.
  source_namespace = kubernetes_namespace_v1.source_app.metadata[0].name

  # Snapshot metadata persisted in Terraform state by backup_run_result; null when recovery is disabled.
  snapshot_data = var.enable_recovery ? terraform_data.backup_run_result[0].output : null
}

##############################################################################
# Resource Group (single group — same account)
##############################################################################

module "resource_group" {
  source                       = "terraform-ibm-modules/resource-group/ibm"
  version                      = "1.6.1"
  resource_group_name          = var.resource_group == null ? "${var.prefix}-resource-group" : null
  existing_resource_group_name = var.resource_group
}

##############################################################################
# Source VPC + subnet + gateway  (created when source_cluster_name_id = null)
##############################################################################

resource "ibm_is_vpc" "source_vpc" {
  count = var.source_cluster_name_id == null ? 1 : 0

  name                      = "${var.prefix}-source-vpc"
  resource_group            = module.resource_group.resource_group_id
  address_prefix_management = "auto"
  tags                      = var.resource_tags
}

resource "ibm_is_public_gateway" "source_gateway" {
  count = var.source_cluster_name_id == null ? 1 : 0

  name           = "${var.prefix}-source-gateway"
  vpc            = ibm_is_vpc.source_vpc[0].id
  resource_group = module.resource_group.resource_group_id
  zone           = "${var.region}-1"
}

resource "ibm_is_subnet" "source_subnet" {
  count = var.source_cluster_name_id == null ? 1 : 0

  name                     = "${var.prefix}-source-subnet"
  vpc                      = ibm_is_vpc.source_vpc[0].id
  resource_group           = module.resource_group.resource_group_id
  zone                     = "${var.region}-1"
  total_ipv4_address_count = 256
  public_gateway           = ibm_is_public_gateway.source_gateway[0].id
}

resource "time_sleep" "wait_for_source_subnet" {
  count           = var.source_cluster_name_id == null ? 1 : 0
  depends_on      = [ibm_is_subnet.source_subnet]
  create_duration = "30s"
}

##############################################################################
# Target VPC + subnet + gateway  (created when target_cluster_name_id = null)
##############################################################################

resource "ibm_is_vpc" "target_vpc" {
  count = var.target_cluster_name_id == null ? 1 : 0

  name                      = "${var.prefix}-target-vpc"
  resource_group            = module.resource_group.resource_group_id
  address_prefix_management = "auto"
  tags                      = var.resource_tags
}

resource "ibm_is_public_gateway" "target_gateway" {
  count = var.target_cluster_name_id == null ? 1 : 0

  name           = "${var.prefix}-target-gateway"
  vpc            = ibm_is_vpc.target_vpc[0].id
  resource_group = module.resource_group.resource_group_id
  zone           = "${var.region}-1"
}

resource "ibm_is_subnet" "target_subnet" {
  count = var.target_cluster_name_id == null ? 1 : 0

  name                     = "${var.prefix}-target-subnet"
  vpc                      = ibm_is_vpc.target_vpc[0].id
  resource_group           = module.resource_group.resource_group_id
  zone                     = "${var.region}-1"
  total_ipv4_address_count = 256
  public_gateway           = ibm_is_public_gateway.target_gateway[0].id
}

resource "time_sleep" "wait_for_target_subnet" {
  count           = var.target_cluster_name_id == null ? 1 : 0
  depends_on      = [ibm_is_subnet.target_subnet]
  create_duration = "30s"
}

##############################################################################
# Source IKS cluster  (created when source_cluster_name_id = null)
##############################################################################

resource "ibm_container_vpc_cluster" "source_cluster" {
  count = var.source_cluster_name_id == null ? 1 : 0

  name                                = "${var.prefix}-source-cluster"
  vpc_id                              = ibm_is_vpc.source_vpc[0].id
  flavor                              = "bxf.4x16"
  force_delete_storage                = true
  resource_group_id                   = module.resource_group.resource_group_id
  worker_count                        = 2
  disable_outbound_traffic_protection = true
  tags                                = var.resource_tags

  zones {
    subnet_id = ibm_is_subnet.source_subnet[0].id
    name      = "${var.region}-1"
  }

  lifecycle {
    ignore_changes = [tags]
  }

  depends_on = [time_sleep.wait_for_source_subnet]
}

# Install / upgrade vpc-block-csi-driver to 5.2 on the source cluster immediately
# after it is created. Must complete before backup module runs.
resource "ibm_container_addons" "source_cluster_addons" {
  count             = var.source_cluster_name_id == null ? 1 : 0
  cluster           = ibm_container_vpc_cluster.source_cluster[0].name
  manage_all_addons = false
  depends_on        = [ibm_container_vpc_cluster.source_cluster]

  addons {
    name    = "vpc-block-csi-driver"
    version = "5.2"
  }
  lifecycle {
    # The IBM IKS API returns additional system-managed addons that are not declared
    # here. Ignoring these fields prevents perpetual update diffs after first apply.
    ignore_changes = [addons]
  }
}

##############################################################################
# Target IKS cluster  (created when target_cluster_name_id = null)
##############################################################################

resource "ibm_container_vpc_cluster" "target_cluster" {
  count = var.target_cluster_name_id == null ? 1 : 0

  name                                = "${var.prefix}-target-cluster"
  vpc_id                              = ibm_is_vpc.target_vpc[0].id
  flavor                              = "bxf.4x16"
  force_delete_storage                = true
  resource_group_id                   = module.resource_group.resource_group_id
  worker_count                        = 2
  disable_outbound_traffic_protection = true
  tags                                = var.resource_tags

  zones {
    subnet_id = ibm_is_subnet.target_subnet[0].id
    name      = "${var.region}-1"
  }

  lifecycle {
    ignore_changes = [tags]
  }

  depends_on = [time_sleep.wait_for_target_subnet]
}

# Install / upgrade vpc-block-csi-driver to 5.2 on the target cluster immediately
# after it is created. Must complete before recovery module runs.
resource "ibm_container_addons" "target_cluster_addons" {
  count             = var.target_cluster_name_id == null ? 1 : 0
  cluster           = ibm_container_vpc_cluster.target_cluster[0].name
  manage_all_addons = false
  depends_on        = [ibm_container_vpc_cluster.target_cluster]

  addons {
    name    = "vpc-block-csi-driver"
    version = "5.2"
  }
  lifecycle {
    # The IBM IKS API returns additional system-managed addons that are not declared
    # here. Ignoring these fields prevents perpetual update diffs after first apply.
    ignore_changes = [addons]
  }
}

##############################################################################
# Existing cluster lookup & addon upgrade (only when existing clusters are provided)
##############################################################################

data "ibm_container_vpc_cluster" "source_cluster_data" {
  count             = var.source_cluster_name_id != null ? 1 : 0
  name              = var.source_cluster_name_id
  resource_group_id = module.resource_group.resource_group_id
}

data "ibm_is_subnet" "source_cluster_subnet" {
  count      = length(local.source_cluster_subnet_ids)
  identifier = local.source_cluster_subnet_ids[count.index]
}

data "ibm_container_vpc_cluster" "target_cluster_data" {
  count             = var.target_cluster_name_id != null ? 1 : 0
  name              = var.target_cluster_name_id
  resource_group_id = module.resource_group.resource_group_id
}

data "ibm_is_subnet" "target_cluster_subnet" {
  count      = length(local.target_cluster_subnet_ids)
  identifier = local.target_cluster_subnet_ids[count.index]
}

# Drop legacy full-addon state entries on upgrade without disabling other addons.
removed {
  from = ibm_container_addons.existing_source_cluster_addons_upgrade

  lifecycle {
    destroy = false
  }
}

removed {
  from = ibm_container_addons.existing_target_cluster_addons_upgrade

  lifecycle {
    destroy = false
  }
}

# For existing clusters: manage only vpc-block-csi-driver with
# manage_all_addons = false so other addons (e.g. vpc-file-csi-driver, ODF) and
# their parameters_json are never modified, drifted, or stripped.
resource "ibm_container_addons" "existing_source_vpc_block_csi_addon" {
  count             = var.source_cluster_name_id != null ? 1 : 0
  cluster           = var.source_cluster_name_id
  manage_all_addons = false

  addons {
    name    = "vpc-block-csi-driver"
    version = "5.2"
  }

  lifecycle {
    ignore_changes = [addons]
  }
}

resource "ibm_container_addons" "existing_target_vpc_block_csi_addon" {
  count             = var.target_cluster_name_id != null ? 1 : 0
  cluster           = var.target_cluster_name_id
  manage_all_addons = false

  addons {
    name    = "vpc-block-csi-driver"
    version = "5.2"
  }

  lifecycle {
    ignore_changes = [addons]
  }
}

##############################################################################
# Cluster kubeconfigs
##############################################################################

data "ibm_container_cluster_config" "source_cluster_config" {
  cluster_name_id   = local.source_cluster_id
  resource_group_id = module.resource_group.resource_group_id
  admin             = true
  config_dir        = "${path.module}/kubeconfig"
  endpoint_type     = var.cluster_config_endpoint_type != "default" ? var.cluster_config_endpoint_type : null
}

data "ibm_container_cluster_config" "target_cluster_config" {
  cluster_name_id   = local.target_cluster_id
  resource_group_id = module.resource_group.resource_group_id
  admin             = true
  config_dir        = "${path.module}/kubeconfig"
  endpoint_type     = var.cluster_config_endpoint_type != "default" ? var.cluster_config_endpoint_type : null
}

# Brief pause after kubeconfig is available to let RBAC sync propagate.
# Also waits for vpc-block-csi-driver addon upgrade on both clusters so the
# DSC PVC provisioner is ready before the backup module starts.
resource "time_sleep" "wait_clusters" {
  depends_on = [
    data.ibm_container_cluster_config.source_cluster_config,
    data.ibm_container_cluster_config.target_cluster_config,
    ibm_container_addons.source_cluster_addons,
    ibm_container_addons.target_cluster_addons,
    ibm_container_addons.existing_source_vpc_block_csi_addon,
    ibm_container_addons.existing_target_vpc_block_csi_addon,
  ]
  create_duration = "60s"
}

##############################################################################
# Test workload on source cluster
##############################################################################

resource "kubernetes_namespace_v1" "source_app" {
  provider = kubernetes.source

  metadata {
    name = "${var.prefix}-source-app"
    labels = {
      "backup-enabled" = "true"
      "environment"    = "production"
    }
  }

  depends_on = [time_sleep.wait_clusters]
}

# StatefulSet with volumeClaimTemplates — BRS requires StatefulSet PVCs for
# snapshot-based backups; Deployment PVCs cause restore PV-binding conflicts.
resource "kubernetes_stateful_set_v1" "source_app" {
  #checkov:skip=CKV_K8S_8:Test workload - liveness probe not required
  #checkov:skip=CKV_K8S_9:Test workload - readiness probe not required
  #checkov:skip=CKV_K8S_28:Test workload - NET_RAW capability not dropped
  #checkov:skip=CKV_K8S_29:Test workload - security context not applied
  #checkov:skip=CKV_K8S_30:Test workload - container security context not applied
  #checkov:skip=CKV_K8S_14:Test workload - using latest tag for simplicity
  #checkov:skip=CKV_K8S_43:Test workload - image digest not used
  provider = kubernetes.source

  metadata {
    name      = "sample-app-with-data"
    namespace = local.source_namespace
    labels = {
      app = "sample-app-with-data"
    }
  }

  spec {
    replicas     = 1
    service_name = "sample-app"

    selector {
      match_labels = {
        app = "sample-app-with-data"
      }
    }

    volume_claim_template {
      metadata {
        name = "data-storage"
      }
      spec {
        access_modes       = ["ReadWriteOnce"]
        storage_class_name = "ibmc-vpc-block-metro-5iops-tier"
        resources {
          requests = {
            storage = "10Gi"
          }
        }
      }
    }

    template {
      metadata {
        labels = {
          app = "sample-app-with-data"
        }
      }
      spec {
        security_context {
          run_as_non_root = true
          run_as_user     = 10000
          run_as_group    = 10000
          fs_group        = 10000
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        init_container {
          name    = "data-writer"
          image   = "icr.io/ext/cohesity/busybox:latest"
          command = ["sh", "-c"]

          security_context {
            run_as_non_root            = true
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities {
              drop = ["ALL"]
            }
          }

          args = [
            <<-EOT
              if [ ! -f /data/backup-info.txt ]; then
                echo 'Generating cross-cluster backup test data...'
                dd if=/dev/urandom of=/data/testfile.dat bs=1M count=100
                echo "Backup test data - $(date)" > /data/backup-info.txt
              else
                echo 'Restored backup data already present — skipping regeneration'
              fi
              echo 'Init container complete'
            EOT
          ]
          volume_mount {
            name       = "data-storage"
            mount_path = "/data"
          }
          resources {
            requests = {
              cpu    = "50m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "250m"
              memory = "256Mi"
            }
          }
        }

        container {
          name    = "app"
          image   = "icr.io/ext/cohesity/busybox:latest"
          command = ["sh", "-c", "echo 'App running'; sleep infinity"]

          security_context {
            run_as_non_root            = true
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities {
              drop = ["ALL"]
            }
          }

          volume_mount {
            name       = "data-storage"
            mount_path = "/data"
          }
          resources {
            requests = {
              cpu    = "100m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "512Mi"
            }
          }
        }
      }
    }
  }

  depends_on = [kubernetes_namespace_v1.source_app]

  wait_for_rollout = false
}

resource "terraform_data" "wait_for_source_workload" {
  triggers_replace = {
    namespace   = local.source_namespace
    statefulset = kubernetes_stateful_set_v1.source_app.metadata[0].name
  }

  input = {
    namespace   = local.source_namespace
    statefulset = kubernetes_stateful_set_v1.source_app.metadata[0].name
    kubeconfig  = data.ibm_container_cluster_config.source_cluster_config.config_file_path
  }

  lifecycle {
    ignore_changes = [input]
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      export KUBECONFIG="${self.input.kubeconfig}"
      echo "Waiting for StatefulSet ${self.input.statefulset} in namespace ${self.input.namespace}..."
      kubectl wait --for=jsonpath='{.status.readyReplicas}'=1 --timeout=300s \
        statefulset/${self.input.statefulset} \
        -n ${self.input.namespace}
      echo "StatefulSet is ready!"
    EOT
  }

  depends_on = [
    kubernetes_stateful_set_v1.source_app,
    kubernetes_namespace_v1.source_app,
  ]
}

##############################################################################
# BRS Instance (owned by this example — shared by source and target clusters)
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
  instance_name             = "${var.prefix}-brs-instance"
  existing_brs_instance_crn = var.existing_brs_instance_crn != null && var.existing_brs_instance_crn != "" ? var.existing_brs_instance_crn : null
  create_new_instance       = var.existing_brs_instance_crn == null || var.existing_brs_instance_crn == ""
  connection_name           = var.source_connection_name != null ? var.source_connection_name : "${var.prefix}-source-connection"
  service_type              = var.service_type
  create_new_connection     = var.brs_create_new_connection
  resource_tags             = var.resource_tags
  access_tags               = var.access_tags
  endpoint_type             = "public"
  connection_env_type       = "kIksVpc"
  policies = [{
    name              = "${var.prefix}-continuous-backup"
    create_new_policy = true
    schedule = {
      unit = "Hours"
      hour_schedule = {
        frequency = 4
      }
    }
    retention = {
      unit     = "Weeks"
      duration = 1
    }
  }]
}

##############################################################################
# Target cluster BRS connection (reuses the same BRS instance)
##############################################################################

module "brs_target_connection" {
  source  = "terraform-ibm-modules/backup-recovery/ibm"
  version = "2.0.1"
  providers = {
    ibm = ibm
  }

  region                    = local.brs_region
  resource_group_id         = module.resource_group.resource_group_id
  ibmcloud_api_key          = var.ibmcloud_api_key
  instance_name             = "${var.prefix}-brs-instance"
  existing_brs_instance_crn = module.brs_instance.brs_instance_crn
  create_new_instance       = false
  connection_name           = var.target_connection_name != null ? var.target_connection_name : "${var.prefix}-target-connection"
  service_type              = var.service_type
  create_new_connection     = var.brs_create_new_connection
  resource_tags             = var.resource_tags
  access_tags               = var.access_tags
  endpoint_type             = "public"
  connection_env_type       = "kIksVpc"
  policies                  = []
}

##############################################################################
# Source cluster — BRS backup & recovery module
##############################################################################

module "source_backup_recovery" {
  source = "../.."
  providers = {
    ibm        = ibm
    helm       = helm.source
    kubernetes = kubernetes.source
  }

  # ---- Cluster ----
  cluster_id                   = local.source_cluster_id
  cluster_resource_group_id    = module.resource_group.resource_group_id
  cluster_config_endpoint_type = var.cluster_config_endpoint_type
  kube_type                    = "kubernetes"
  connection_env_type          = "kIksVpc"
  ibmcloud_api_key             = var.ibmcloud_api_key
  dsc_storage_class            = "ibmc-vpc-block-metro-5iops-tier"
  dsc_worker_pool_zones        = 1
  enable_auto_protect          = false

  # ---- BRS prerequisite inputs (from module.brs_instance) ----
  # Use public endpoint so Terraform (CI/workstation) can reach the BRS API.
  # DSC traffic routes privately via the source VPE Gateway created below.
  brs_endpoint_type        = "public"
  brs_service_type         = var.service_type
  brs_tenant_id            = module.brs_instance.tenant_id
  brs_connection_id        = module.brs_instance.connection_id
  brs_registration_token   = module.brs_instance.registration_token
  brs_instance_guid        = module.brs_instance.brs_instance_guid
  brs_instance_crn         = module.brs_instance.brs_instance_crn
  brs_instance_public_url  = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.public"])
  brs_instance_private_url = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.private"])
  resolved_policy_ids      = module.brs_instance.resolved_policy_ids
  brs_connector_metadata   = (var.existing_brs_instance_crn == null || var.existing_brs_instance_crn == "") ? [] : module.brs_instance.brs_connector_metadata

  # ---- Protection group ----
  protection_groups = [{
    name        = "${var.prefix}-source-pg"
    policy_name = "${var.prefix}-continuous-backup"
    description = "Backup source cluster workloads"
    priority    = "kHigh"

    enable_indexing = true
    # CSI snapshot mode requires a VolumeSnapshotClass with driver=vpc.block.csi.ibm.io
    # to be present in the cluster before the backup runs.  If the VolumeSnapshotClass
    # is absent the snapshot stays Pending and BRS times out with kTimeout.
    # The resource "kubernetes_manifest" "source_vpc_block_snapshot_class" below creates
    # that class; both levers must be set to true together for CSI snapshots to work.
    leverage_csi_snapshot = true
    non_snapshot_backup   = false
    volume_backup_failure = false

    objects = [{
      name                        = local.source_namespace
      backup_only_pvc             = false
      fail_backup_on_hook_failure = false
      exclude_params              = null
      include_params              = null
    }]
  }]

  target_cluster_id                = local.target_cluster_id
  target_cluster_resource_group_id = module.resource_group.resource_group_id
  recoveries                       = []

  depends_on = [
    terraform_data.wait_for_source_workload,
    ibm_is_virtual_endpoint_gateway_ip.source_vpe,
  ]
}

##############################################################################
# Target cluster — BRS backup & recovery module
# Reuses the same BRS instance; uses the target connection from module.brs_target_connection.
##############################################################################

module "target_backup_recovery" {
  source = "../.."
  providers = {
    ibm        = ibm
    helm       = helm.target
    kubernetes = kubernetes.target
  }

  # ---- Cluster ----
  cluster_id                   = local.target_cluster_id
  cluster_resource_group_id    = module.resource_group.resource_group_id
  cluster_config_endpoint_type = var.cluster_config_endpoint_type
  kube_type                    = "kubernetes"
  connection_env_type          = "kIksVpc"
  ibmcloud_api_key             = var.ibmcloud_api_key
  dsc_storage_class            = "ibmc-vpc-block-metro-5iops-tier"
  dsc_worker_pool_zones        = 1
  enable_auto_protect          = false

  # ---- BRS prerequisite inputs (from module.brs_target_connection — same BRS instance, target connection) ----
  brs_endpoint_type        = "public"
  brs_service_type         = var.service_type
  brs_tenant_id            = module.brs_target_connection.tenant_id
  brs_connection_id        = module.brs_target_connection.connection_id
  brs_registration_token   = module.brs_target_connection.registration_token
  brs_instance_guid        = module.brs_instance.brs_instance_guid
  brs_instance_crn         = module.brs_instance.brs_instance_crn
  brs_instance_public_url  = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.public"])
  brs_instance_private_url = nonsensitive(module.brs_instance.brs_instance.extensions["endpoints.private"])
  resolved_policy_ids      = module.brs_instance.resolved_policy_ids
  brs_connector_metadata   = (var.existing_brs_instance_crn == null || var.existing_brs_instance_crn == "") ? [] : module.brs_instance.brs_connector_metadata

  # Target cluster is a recovery destination only — no policies or protection groups
  protection_groups = []
  recoveries        = []

  depends_on = [
    time_sleep.wait_clusters,
    ibm_is_virtual_endpoint_gateway_ip.target_vpe,
  ]
}

##############################################################################
# VPE Gateways — one per cluster VPC
# Routes DSC↔BRS traffic over the IBM private backbone for both clusters.
##############################################################################

locals {
  source_vpe_name    = "${var.prefix}-source-vpe"
  target_vpe_name    = "${var.prefix}-target-vpe"
  source_vpe_subnets = { for s in local.source_vpc_subnets : s.zone => s... }
  target_vpe_subnets = { for s in local.target_vpc_subnets : s.zone => s... }
  brs_instance_crn   = module.brs_instance.brs_instance_crn
}

data "ibm_is_security_group" "source_kube_vpeg_sg" {
  name = "kube-vpegw-${local.source_vpc_id}"

  depends_on = [
    ibm_container_vpc_cluster.source_cluster,
    data.ibm_container_vpc_cluster.source_cluster_data,
  ]
}

data "ibm_is_security_group" "target_kube_vpeg_sg" {
  name = "kube-vpegw-${local.target_vpc_id}"

  depends_on = [
    ibm_container_vpc_cluster.target_cluster,
    data.ibm_container_vpc_cluster.target_cluster_data,
  ]
}

locals {
  source_vpe_subnets_list = [for v in values(local.source_vpe_subnets) : v[0]]
  target_vpe_subnets_list = [for v in values(local.target_vpe_subnets) : v[0]]
}

resource "ibm_is_subnet_reserved_ip" "source_vpe" {
  count = length(local.source_vpe_subnets_list)

  subnet      = local.source_vpe_subnets_list[count.index].id
  name        = "${local.source_vpe_name}-${replace(local.source_vpe_subnets_list[count.index].zone, "${var.region}-", "")}"
  auto_delete = false
}

resource "ibm_is_virtual_endpoint_gateway" "source_vpe" {
  name            = local.source_vpe_name
  vpc             = local.source_vpc_id
  resource_group  = module.resource_group.resource_group_id
  security_groups = [data.ibm_is_security_group.source_kube_vpeg_sg.id]

  target {
    crn           = local.brs_instance_crn
    resource_type = "provider_cloud_service"
  }

  depends_on = [
    ibm_is_subnet_reserved_ip.source_vpe,
  ]
}

resource "ibm_is_virtual_endpoint_gateway_ip" "source_vpe" {
  count = length(local.source_vpe_subnets_list)

  gateway     = ibm_is_virtual_endpoint_gateway.source_vpe.id
  reserved_ip = ibm_is_subnet_reserved_ip.source_vpe[count.index].reserved_ip
}

resource "ibm_is_subnet_reserved_ip" "target_vpe" {
  count = length(local.target_vpe_subnets_list)

  subnet      = local.target_vpe_subnets_list[count.index].id
  name        = "${local.target_vpe_name}-${replace(local.target_vpe_subnets_list[count.index].zone, "${var.region}-", "")}"
  auto_delete = false
}

resource "ibm_is_virtual_endpoint_gateway" "target_vpe" {
  name            = local.target_vpe_name
  vpc             = local.target_vpc_id
  resource_group  = module.resource_group.resource_group_id
  security_groups = [data.ibm_is_security_group.target_kube_vpeg_sg.id]

  target {
    crn           = local.brs_instance_crn
    resource_type = "provider_cloud_service"
  }

  depends_on = [
    ibm_is_subnet_reserved_ip.target_vpe,
  ]
}

resource "ibm_is_virtual_endpoint_gateway_ip" "target_vpe" {
  count = length(local.target_vpe_subnets_list)

  gateway     = ibm_is_virtual_endpoint_gateway.target_vpe.id
  reserved_ip = ibm_is_subnet_reserved_ip.target_vpe[count.index].reserved_ip
}

##############################################################################
# Cross-cluster recovery (optional — enabled by var.enable_recovery)
##############################################################################

# Allow time for the target registration to propagate before polling backups
resource "time_sleep" "wait_for_target_registration" {
  count = var.enable_recovery ? 1 : 0

  depends_on      = [module.target_backup_recovery]
  create_duration = "30s"
}

# Poll for the first restorable backup run on the source protection group
resource "terraform_data" "wait_for_source_backup" {
  count = var.enable_recovery ? 1 : 0

  triggers_replace = {
    protection_group_id = module.source_backup_recovery.protection_group_ids["${var.prefix}-source-pg"]
  }

  depends_on = [
    module.source_backup_recovery,
    time_sleep.wait_for_target_registration,
  ]

  input = {
    url                   = module.source_backup_recovery.brs_instance_url
    tenant                = module.brs_instance.tenant_id
    endpoint_type         = "public"
    instance_id           = module.brs_instance.brs_instance_guid
    protection_group_id   = module.source_backup_recovery.protection_group_ids["${var.prefix}-source-pg"]
    api_key               = sensitive(var.ibmcloud_api_key)
    timeout_minutes       = 45
    poll_interval_seconds = 30
    binaries_path         = "/tmp"
  }

  provisioner "local-exec" {
    command     = "${path.module}/../../scripts/wait_for_backup_run.sh '${self.input.url}' '${self.input.tenant}' '${self.input.endpoint_type}' '${self.input.instance_id}' '${self.input.protection_group_id}' '${self.input.timeout_minutes}' '${self.input.poll_interval_seconds}' '${self.input.binaries_path}' > /tmp/backup_snapshot_${self.id}.json"
    interpreter = ["/bin/bash", "-c"]
    environment = {
      IBMCLOUD_API_KEY = self.input.api_key # pragma: allowlist secret
    }
  }
}

resource "terraform_data" "backup_run_result" {
  count = var.enable_recovery ? 1 : 0

  triggers_replace = [terraform_data.wait_for_source_backup[0].id]

  input = try(jsondecode(file("/tmp/backup_snapshot_${terraform_data.wait_for_source_backup[0].id}.json")), null)

  lifecycle {
    ignore_changes = [input]
  }

  depends_on = [terraform_data.wait_for_source_backup]
}

# Trigger the cross-cluster restore via the BRS API
resource "terraform_data" "cross_cluster_recovery" {
  count = var.enable_recovery ? 1 : 0

  triggers_replace = {
    wait_for_backup     = terraform_data.wait_for_source_backup[0].id
    target_registration = module.target_backup_recovery.source_registration_id
  }

  input = {
    url              = module.source_backup_recovery.brs_instance_url
    tenant           = module.brs_instance.tenant_id
    endpoint_type    = "public"
    instance_id      = module.brs_instance.brs_instance_guid
    source_pg_id     = split("::", module.source_backup_recovery.protection_group_ids["${var.prefix}-source-pg"])[1]
    target_source_id = split("::", module.target_backup_recovery.source_registration_id)[1]
    snapshot_id      = local.snapshot_data.snapshot_id
    api_key          = sensitive(var.ibmcloud_api_key)
    recovery_name    = "${var.prefix}-restore-to-target"
    namespace_prefix = "restored-"
    binaries_path    = "/tmp"
  }

  provisioner "local-exec" {
    command     = <<-EOT
      ${path.module}/../../scripts/trigger_cross_cluster_recovery.sh \
        '${self.input.url}' \
        '${self.input.tenant}' \
        '${self.input.endpoint_type}' \
        '${self.input.instance_id}' \
        '${self.input.source_pg_id}' \
        '${self.input.target_source_id}' \
        '${self.input.snapshot_id}' \
        '${self.input.recovery_name}' \
        '${self.input.namespace_prefix}' \
        '${self.input.binaries_path}'
    EOT
    interpreter = ["/bin/bash", "-c"]
    environment = {
      IBMCLOUD_API_KEY = self.input.api_key # pragma: allowlist secret
    }
  }

  depends_on = [
    module.source_backup_recovery,
    module.target_backup_recovery,
    terraform_data.wait_for_source_backup,
    terraform_data.backup_run_result,
  ]
}
