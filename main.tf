##############################################################################
# Locals — Execution Stage & Phase Control
##############################################################################

locals {
  # Resolved execution flags based on execution_stage profile
  stage_cluster_infra_prep  = var.execution_stage == "all" || var.execution_stage == "cluster_prep" ? true : (var.execution_stage == "custom" ? var.enable_cluster_infra_prep : false)
  stage_dsc_helm_deployment = var.execution_stage == "all" || var.execution_stage == "cluster_prep" ? true : (var.execution_stage == "custom" ? var.enable_dsc_helm_deployment : false)
  stage_brs_registration    = var.execution_stage == "all" || var.execution_stage == "brs_management" ? true : (var.execution_stage == "custom" ? var.enable_brs_registration : false)
  stage_protection_groups   = var.execution_stage == "all" || var.execution_stage == "brs_management" ? true : (var.execution_stage == "custom" ? var.enable_protection_groups : false)
  stage_backup_and_recovery = var.execution_stage == "all" || var.execution_stage == "brs_management" ? true : (var.execution_stage == "custom" ? var.enable_backup_and_recovery : false)
}


##############################################################################
# Locals — Environment & Cluster
##############################################################################

locals {
  # Environment type detection — derived from connection_env_type suffix.
  is_vpc     = length(regexall("Vpc$", var.connection_env_type)) > 0
  is_classic = length(regexall("Classic$", var.connection_env_type)) > 0

  # Deployment mode flag.
  # DSC, source registration, and protection groups are always deployed in every
  # deployment_mode. deploy_recovery is the only mode-gated flag.
  deploy_recovery = var.deployment_mode == "full_backup_recovery"

  # Cluster attributes — resolved from the VPC or Classic data source, or from
  # caller-supplied overrides (used in cross-account brs_management invocations
  # where the provider cannot reach the source cluster).
  cluster_crn                  = var.cluster_crn != null ? var.cluster_crn : (local.is_vpc ? try(data.ibm_container_vpc_cluster.vpc_cluster[0].crn, null) : try(data.ibm_container_cluster.classic_cluster[0].crn, null))
  cluster_region               = try(element(split(":", local.cluster_crn), 5), local.brs_instance_region, "")
  cluster_private_endpoint_url = local.is_vpc ? try(data.ibm_container_vpc_cluster.vpc_cluster[0].private_service_endpoint_url, null) : try(data.ibm_container_cluster.classic_cluster[0].private_service_endpoint_url, null)
  cluster_public_endpoint_url  = local.is_vpc ? try(data.ibm_container_vpc_cluster.vpc_cluster[0].public_service_endpoint_url, null) : try(data.ibm_container_cluster.classic_cluster[0].public_service_endpoint_url, null)
  cluster_private_available    = local.is_vpc ? try(data.ibm_container_vpc_cluster.vpc_cluster[0].private_service_endpoint, false) : try(data.ibm_container_cluster.classic_cluster[0].private_service_endpoint, false)
  cluster_config_endpoint_type_effective = var.cluster_config_endpoint_type != "default" ? var.cluster_config_endpoint_type : (
    local.stage_cluster_infra_prep && try(coalesce(local.cluster_public_endpoint_url), "") == "" ? "private" : "default"
  )
  cluster_endpoint = var.cluster_endpoint != null ? var.cluster_endpoint : (
    (var.cluster_config_endpoint_type != "default" || var.use_private_cluster_endpoint) && local.cluster_private_available
    ? try(coalesce(local.cluster_private_endpoint_url, local.cluster_public_endpoint_url), null)
    : try(coalesce(local.cluster_public_endpoint_url, local.cluster_private_endpoint_url), null)
  )
  cluster_kubectl_endpoint = var.kubectl_cluster_endpoint != null ? var.kubectl_cluster_endpoint : (
    var.cluster_config_endpoint_type != "default"
    ? try(coalesce(local.cluster_private_endpoint_url, local.cluster_public_endpoint_url, var.cluster_endpoint), null)
    : try(coalesce(local.cluster_public_endpoint_url, local.cluster_private_endpoint_url, var.cluster_endpoint), null)
  )
}

##############################################################################
# Locals — DSC Configuration
##############################################################################

locals {
  # Look up connector info matching cluster's connection environment type from BRS metadata
  brs_connector_metadata = (
    var.brs_connector_metadata != null
    ? var.brs_connector_metadata
    : [
      for conn in coalesce(try(data.ibm_backup_recovery_connectors_metadata.connectors_metadata[0].k8s_connector_info_list, null), []) : {
        k8s_platform_type  = conn.k8s_platform_type
        helm_chart_oci_ref = conn.helm_chart_oci_ref
        helm_install_cmd   = conn.helm_install_cmd
      }
    ]
  )
  discovered_k8s_connector = try(
    [
      for conn in local.brs_connector_metadata :
      conn if conn.k8s_platform_type == var.connection_env_type
    ][0],
    null
  )
  discovered_helm_ref = try(local.discovered_k8s_connector.helm_chart_oci_ref[0], null)

  # Helm chart URI parsing — if var.dsc_chart_uri is explicitly provided, parse it;
  # otherwise derive chart name, version, and OCI registry location from BRS connectors metadata,
  # falling back to default BRS OCI registry reference if metadata is not yet available at plan time.
  uri_no_digest      = var.dsc_chart_uri != null ? split("@", var.dsc_chart_uri)[0] : null
  chart_with_version = local.uri_no_digest != null ? element(split("/", local.uri_no_digest), -1) : null

  dsc_chart = (
    var.dsc_chart_uri != null
    ? split(":", local.chart_with_version)[0]
    : "brs-ds-connector-chart"
  )

  dsc_chart_version = (
    var.dsc_chart_uri != null
    ? replace(local.chart_with_version, "${local.dsc_chart}:", "")
    : coalesce(try(local.discovered_helm_ref.tag, null), "7.3.13-release-20261002-46146703")
  )

  dsc_chart_location = (
    var.dsc_chart_uri != null
    ? replace(local.uri_no_digest, "/${local.chart_with_version}", "")
    : "oci://icr.io/brs-charts"
  )

  # Resolved storage class for the DSC PVC — used in both the Helm values and
  # the diagnostics script so the expression is not repeated.
  #
  # On Classic clusters with a managed DSC worker pool, we auto-create one
  # zone-pinned StorageClass per DSC zone (ibmc-block-silver-<zone>).  All
  # Classic ibmc-block-* classes use Immediate volumeBindingMode — the PV is
  # provisioned before the pod schedules, so without zone-pinning the IBM block
  # provisioner picks any cluster zone at random and the pod can end up stuck
  # Pending on a node in a different zone with no DSC node there.
  # The StatefulSet creates PVCs sequentially (pod-0 first); with dsc_replicas=N
  # pods spread across zones, pod-i uses the SC for zone-i.  With dsc_replicas=1
  # only SC for zone-0 is used, matching the single DSC node in that zone.
  # Users can override by setting var.dsc_storage_class explicitly.
  dsc_storage_class = (
    var.dsc_storage_class != null ? var.dsc_storage_class : (
      local.is_vpc ? "ibmc-vpc-block-metro-5iops-tier" :
      (local.is_classic && var.create_dsc_worker_pool && length(local.classic_zones_list) > 0
        ? "ibmc-block-silver-${local.classic_zones_list[0].zone}"
      : "ibmc-block-silver")
    )
  )

  # Resolved worker pool flavor — bxf.4x16 is a VPC-only flavor; classic clusters
  # require classic flavors (b3c.* prefix). When the user has explicitly set
  # dsc_worker_pool_flavor away from the default we honour it; otherwise we pick
  # the correct default for the cluster type.
  dsc_worker_pool_flavor = var.dsc_worker_pool_flavor != "bxf.4x16" ? var.dsc_worker_pool_flavor : (local.is_vpc ? "bxf.4x16" : "b3c.4x16")

  # VPC DSC worker pool zone math — calculates workers per zone based on total replicas.
  # Prefer "default" (or the first non-dsc-pool-* pool) rather than
  # worker_pools[0], whose API ordering is non-deterministic and can resolve
  # to a single-zone dsc-pool-zone-* pool during Day-2 multi-zone scale-out.
  vpc_non_dsc_pools = local.stage_cluster_infra_prep && local.is_vpc ? [
    for p in try(data.ibm_container_vpc_cluster.vpc_cluster[0].worker_pools, []) : p.name
    if !startswith(p.name, "dsc-pool-")
  ] : []
  vpc_base_worker_pool_name = local.stage_cluster_infra_prep && local.is_vpc ? (
    contains(local.vpc_non_dsc_pools, "default") ? "default" : (
      length(local.vpc_non_dsc_pools) > 0 ? local.vpc_non_dsc_pools[0] : try(data.ibm_container_vpc_cluster.vpc_cluster[0].worker_pools[0].name, "default")
    )
  ) : null
  num_zones     = local.is_vpc && var.create_dsc_worker_pool ? min(var.dsc_worker_pool_zones, var.dsc_replicas) : 0
  zones_list    = local.is_vpc && var.create_dsc_worker_pool ? try([for zone in data.ibm_container_vpc_worker_pool.pool[0].zones : zone], []) : []
  base_workers  = local.num_zones > 0 ? floor(var.dsc_replicas / local.num_zones) : 0
  extra_workers = local.num_zones > 0 ? var.dsc_replicas % local.num_zones : 0

  # Classic DSC worker pool zone math — read zone names and VLANs from the
  # cluster's default pool, then take the first dsc_worker_pool_zones entries.
  # One pool is created per zone (mirroring VPC); each pool gets its own
  # size_per_zone so dsc_replicas is distributed exactly with zero over-provisioning:
  #   pools[0..extra-1] → base + 1 nodes   (remainder zones)
  #   pools[extra..Z-1] → base nodes        (even zones)
  # e.g. dsc_replicas=7, zones=3 → pools [3, 2, 2] = 7 total (exact)
  classic_non_dsc_pools = local.stage_cluster_infra_prep && local.is_classic ? [
    for p in try(data.ibm_container_cluster.classic_cluster[0].worker_pools, []) : p
    if !startswith(p.name, "brs-dsc-zone-")
  ] : []
  classic_default_pools = [for p in local.classic_non_dsc_pools : p if p.name == "default"]
  classic_base_pool     = length(local.classic_default_pools) > 0 ? local.classic_default_pools[0] : (length(local.classic_non_dsc_pools) > 0 ? local.classic_non_dsc_pools[0] : try(data.ibm_container_cluster.classic_cluster[0].worker_pools[0], null))
  classic_all_zones     = local.is_classic && var.create_dsc_worker_pool ? try(local.classic_base_pool.zones, []) : []
  classic_zones_list    = slice(local.classic_all_zones, 0, min(var.dsc_worker_pool_zones, var.dsc_replicas, length(local.classic_all_zones)))
  classic_num_zones     = length(local.classic_zones_list)
  classic_base_workers  = local.classic_num_zones > 0 ? floor(var.dsc_replicas / local.classic_num_zones) : 1
  classic_extra_workers = local.classic_num_zones > 0 ? var.dsc_replicas % local.classic_num_zones : 0

  binaries_path = "/tmp"
}

##############################################################################
# Locals — BRS Instance
#
# The BRS instance is owned by the caller (DA or example) and its resolved
# attributes are passed in as prerequisite variables.
##############################################################################

locals {
  brs_instance_region = var.brs_instance_crn != null ? element(split(":", var.brs_instance_crn), 5) : null

  # URL used by Terraform provider resources and scripts to reach the BRS API.
  backup_recovery_instance_url = var.brs_endpoint_type == "public" ? var.brs_instance_public_url : var.brs_instance_private_url
}

resource "terraform_data" "install_dependencies" {
  count = var.install_required_binaries ? 1 : 0
  input = {
    binaries_path = local.binaries_path
  }
  provisioner "local-exec" {
    command     = "${path.module}/scripts/install-binaries.sh ${self.input.binaries_path}"
    interpreter = ["/bin/bash", "-c"]
  }
}

##############################################################################
# Cluster Data Sources
##############################################################################

data "ibm_container_vpc_cluster" "vpc_cluster" {
  # Only query when cluster_prep is running — brs_management-only callers must
  # supply cluster_endpoint + cluster_crn directly to avoid cross-account 404s.
  count = local.stage_cluster_infra_prep && local.is_vpc ? 1 : 0

  name              = var.cluster_id
  resource_group_id = var.cluster_resource_group_id
  wait_till         = var.wait_till
  wait_till_timeout = var.wait_till_timeout
}

data "ibm_container_cluster" "classic_cluster" {
  # Only query when cluster_prep is running — brs_management-only callers must
  # supply cluster_endpoint + cluster_crn directly to avoid cross-account 404s.
  count = local.stage_cluster_infra_prep && local.is_classic ? 1 : 0

  name              = var.cluster_id
  resource_group_id = var.cluster_resource_group_id
  wait_till         = var.wait_till
  wait_till_timeout = var.wait_till_timeout
}

data "ibm_container_cluster_config" "cluster_config" {
  count = local.stage_cluster_infra_prep || local.stage_dsc_helm_deployment ? 1 : 0

  cluster_name_id   = var.cluster_id
  resource_group_id = var.cluster_resource_group_id
  config_dir        = "${path.module}/kubeconfig"
  endpoint_type     = local.cluster_config_endpoint_type_effective != "default" ? local.cluster_config_endpoint_type_effective : null
  admin             = true

  # Wait for cluster to be ready before fetching config
  # This prevents timeouts when cluster is still provisioning
  depends_on = [
    data.ibm_container_vpc_cluster.vpc_cluster,
    data.ibm_container_cluster.classic_cluster
  ]
}

data "ibm_container_vpc_worker_pool" "pool" {
  count = local.stage_cluster_infra_prep && local.is_vpc ? 1 : 0

  cluster          = data.ibm_container_vpc_cluster.vpc_cluster[0].id
  worker_pool_name = local.vpc_base_worker_pool_name
}

##############################################################################
# Data Source Connector Worker Pools
##############################################################################

# VPC clusters — one pool per zone, spread dsc_replicas evenly across zones.
resource "ibm_container_vpc_worker_pool" "data_source_connector" {
  count = local.stage_cluster_infra_prep && local.is_vpc && var.create_dsc_worker_pool ? local.num_zones : 0

  cluster           = data.ibm_container_vpc_cluster.vpc_cluster[0].id
  worker_pool_name  = "dsc-pool-zone-${count.index + 1}"
  flavor            = local.dsc_worker_pool_flavor
  vpc_id            = data.ibm_container_vpc_worker_pool.pool[0].vpc_id
  worker_count      = count.index < local.extra_workers ? local.base_workers + 1 : local.base_workers
  resource_group_id = var.cluster_resource_group_id

  dynamic "zones" {
    for_each = length(local.zones_list) > 0 ? [local.zones_list[min(count.index, length(local.zones_list) - 1)]] : []
    content {
      name      = zones.value.name
      subnet_id = zones.value.subnet_id
    }
  }

  labels = {
    "dedicated" = "data-source-connector"
  }

  taints {
    key    = "dedicated"
    value  = "data-source-connector"
    effect = "NoSchedule"
  }

  lifecycle {
    precondition {
      condition     = length(local.zones_list) > 0
      error_message = "No zones were returned for base VPC worker pool '${coalesce(local.vpc_base_worker_pool_name, "default")}'. Verify the cluster has at least one active zone/subnet."
    }

    # The IBM IKS API returns the zones block with computed subnet_id/name values
    # that differ from config after apply, causing a forced replace on every plan.
    # Ignoring zones prevents this perpetual destroy+recreate cycle.
    ignore_changes = [zones]
  }
}

# Classic clusters — one pool per zone (mirrors VPC), each with its own
# size_per_zone so dsc_replicas is distributed exactly:
#   first classic_extra_workers pools → base_workers + 1
#   remaining pools                  → base_workers
# Total nodes = dsc_replicas exactly, zero over-provisioning.
# Each pool has exactly one zone attached via the zone attachment below.
resource "ibm_container_worker_pool" "data_source_connector" {
  count = local.stage_cluster_infra_prep && local.is_classic && var.create_dsc_worker_pool ? local.classic_num_zones : 0

  cluster          = data.ibm_container_cluster.classic_cluster[0].id
  worker_pool_name = "brs-dsc-zone-${count.index + 1}"
  machine_type     = local.dsc_worker_pool_flavor
  size_per_zone    = count.index < local.classic_extra_workers ? local.classic_base_workers + 1 : local.classic_base_workers

  labels = {
    "dedicated" = "data-source-connector"
  }

  taints {
    key    = "dedicated"
    value  = "data-source-connector"
    effect = "NoSchedule"
  }
}

# Classic clusters — attach exactly one zone per pool, reusing the VLANs from
# the default pool.  Since each pool has a single zone, size_per_zone on pool[i]
# applies only to zone[i] — no cross-zone bleed.
resource "ibm_container_worker_pool_zone_attachment" "data_source_connector" {
  count = local.stage_cluster_infra_prep && local.is_classic && var.create_dsc_worker_pool ? local.classic_num_zones : 0

  cluster         = data.ibm_container_cluster.classic_cluster[0].id
  worker_pool     = element(split("/", ibm_container_worker_pool.data_source_connector[count.index].id), 1)
  zone            = local.classic_zones_list[count.index].zone
  private_vlan_id = local.classic_zones_list[count.index].private_vlan
  public_vlan_id  = local.classic_zones_list[count.index].public_vlan

  timeouts {
    create = "90m"
    update = "90m"
    delete = "30m"
  }
}

##############################################################################
# Zone-pinned StorageClasses for Classic DSC PVCs
##############################################################################

# Classic ibmc-block-* storage classes use Immediate volumeBindingMode — the
# PV is provisioned at PVC-creation time, before the pod is scheduled.  The
# IBM block provisioner picks a zone from the cluster's own zone list without
# regard to where the DSC node actually lives, so the pod can land Pending
# forever with a PVC in zone-A and the only DSC node in zone-B.
#
# Fix: create one StorageClass per DSC zone (one per pool) that adds the
# `zone` parameter recognised by the ibm.io/ibmc-block provisioner.  With
# zone explicitly set, the provisioner always creates the PV in that zone.
# The Helm chart's volumeClaimTemplate.storageClass is set to zone-0's SC
# (ibmc-block-silver-<zone>).  When dsc_replicas > 1 the StatefulSet creates
# additional PVCs (pod-1, pod-2 …) using the same SC — they all land in zone-0
# and the pods schedule onto the zone-0 DSC node.  For multi-zone spread with
# one pod per zone the user should set var.dsc_storage_class explicitly to a
# custom SC or use WaitForFirstConsumer classes (not available on Classic).

resource "kubernetes_manifest" "dsc_block_sc" {
  for_each = local.is_classic && var.create_dsc_worker_pool && local.stage_cluster_infra_prep ? {
    for z in local.classic_zones_list : z.zone => z
  } : {}

  manifest = {
    apiVersion = "storage.k8s.io/v1"
    kind       = "StorageClass"
    metadata = {
      name = "ibmc-block-silver-${each.key}"
      labels = {
        "app"                           = "ibmcloud-block-storage-plugin"
        "kubernetes.io/cluster-service" = "true"
        "managed-by"                    = "terraform-ibm-iks-ocp-backup-recovery"
      }
    }
    provisioner          = "ibm.io/ibmc-block"
    reclaimPolicy        = "Delete"
    volumeBindingMode    = "Immediate"
    allowVolumeExpansion = true
    parameters = {
      type         = "Endurance"
      iopsPerGB    = "4"
      sizeRange    = "[20-12000]Gi"
      fsType       = "ext4"
      billingType  = "hourly"
      classVersion = "2"
      zone         = each.key
    }
  }

  depends_on = [ibm_container_worker_pool_zone_attachment.data_source_connector]
}

##############################################################################
# Wait for DSC Worker Pool Node(s) to be Ready
##############################################################################

# The IBM Cloud provider marks the worker pool as "created" as soon as the API
# confirms the pool exists, but the underlying VMs may not be in Kubernetes
# Ready state for several minutes after that. Scheduling the Helm release
# immediately causes the DSC pod to stay Pending until the node becomes Ready,
# which exhausts the Helm timeout (context deadline exceeded).
# This resource runs kubectl wait after pool creation to block the Helm install
# until at least one node with the "dedicated=data-source-connector" label is
# schedulable.  It is a no-op when create_dsc_worker_pool is false.
resource "terraform_data" "wait_for_dsc_node_ready" {
  count = local.stage_cluster_infra_prep && var.create_dsc_worker_pool && (local.is_vpc || local.is_classic) ? 1 : 0

  depends_on = [
    terraform_data.install_dependencies,
    ibm_container_vpc_worker_pool.data_source_connector,
    ibm_container_worker_pool.data_source_connector,
    ibm_container_worker_pool_zone_attachment.data_source_connector,
  ]

  input = {
    kubeconfig_path = data.ibm_container_cluster_config.cluster_config[0].config_file_path
    binaries_path   = local.binaries_path
  }

  # kubeconfig_path is stored in input so it is available to the provisioner
  # environment at apply time. Schematics runs each job in a fresh temp dir,
  # so the path changes between jobs (tfws-XXXXX) — ignore_changes prevents
  # a spurious in-place update on every idempotency plan.
  lifecycle {
    ignore_changes = [input]
  }

  provisioner "local-exec" {
    # Wait up to 15 minutes for at least one DSC node to become Ready.
    # --selector matches the label applied to every dsc-pool-zone-* worker pool.
    # `kubectl wait node --selector=...` fails immediately with "no matching resources
    # found" when zero nodes with that label exist yet (the VM is still provisioning).
    # So we first poll until at least one matching node appears, then wait for Ready.
    #
    # After the node reports Ready we sleep an additional 120 s. A node enters the
    # Ready condition as soon as its kubelet registers, but the scheduler's internal
    # cache and taint/toleration logic may not yet have accepted the node. Without
    # this extra delay the Helm install starts while the scheduler still considers
    # the node unschedulable, the DSC pod stays Pending for the entire Helm timeout,
    # and the install fails with "context deadline exceeded".
    command     = <<-EOT
      export PATH="$${PATH}:${try(coalesce(try(self.input.binaries_path, null)), "/tmp")}"
      echo "Waiting for DSC node to appear (label dedicated=data-source-connector)..."
      for i in $(seq 1 90); do
        if kubectl get nodes --selector='dedicated=data-source-connector' --no-headers 2>/dev/null | grep -q .; then
          echo "Node found, waiting for Ready condition..."
          kubectl wait node --selector='dedicated=data-source-connector' --for=condition=Ready --timeout=900s || exit 1
          echo "Node is Ready. Sleeping 120 s to allow scheduler cache to sync..."
          sleep 120
          echo "Scheduler sync wait complete."
          exit 0
        fi
        echo "No DSC node yet, retry $i/90 (sleeping 10s)..."
        sleep 10
      done
      echo "Timed out waiting for DSC node to appear after 15 minutes"
      exit 1
    EOT
    interpreter = ["/bin/bash", "-c"]
    environment = {
      KUBECONFIG = self.input.kubeconfig_path
    }
  }
}

##############################################################################
# Data Source Connector Namespace
##############################################################################

resource "kubernetes_namespace_v1" "dsc_namespace" {
  count = local.stage_dsc_helm_deployment ? 1 : 0

  metadata {
    name = var.dsc_namespace
    labels = {
      "velero.io/exclude-from-backup" = "true"
    }
  }

  timeouts {
    delete = "10m"
  }

  lifecycle {
    ignore_changes = [
      metadata[0].annotations,
      metadata[0].labels
    ]
  }
}


##############################################################################
# Freeze immutable Helm values at first install
##############################################################################

# volumeClaimTemplate.storageClass is an immutable StatefulSet field —
# the Kubernetes API rejects any helm upgrade that changes it.
# Storing it in input under ignore_changes freezes the value at first apply
# so post-install changes to var.dsc_storage_class never reach helm upgrade.
# To change it: terraform destroy, clean up PVCs/PVs, then terraform apply.
resource "terraform_data" "dsc_immutable_values" {
  count = local.stage_dsc_helm_deployment ? 1 : 0

  input = {
    storage_class = local.dsc_storage_class
    namespace     = kubernetes_namespace_v1.dsc_namespace[0].metadata[0].name
    dsc_name      = var.dsc_name
  }

  lifecycle {
    ignore_changes = [input]
  }

  depends_on = [
    kubernetes_namespace_v1.dsc_namespace,
    kubernetes_manifest.dsc_block_sc,
  ]
}

# Mutable destroy-time DSC PVC cleanup hook (kept separate from
# dsc_immutable_values so API key rotations and upgrades from older state
# always refresh destroy credentials without unfreezing storage_class).
# helm_release.data_source_connector depends_on this resource so Helm
# uninstalls first during terraform destroy before PVCs are purged.
resource "terraform_data" "purge_dsc_pvc_on_destroy" {
  count = local.stage_dsc_helm_deployment ? 1 : 0

  input = {
    namespace                    = kubernetes_namespace_v1.dsc_namespace[0].metadata[0].name
    kubeconfig_path              = data.ibm_container_cluster_config.cluster_config[0].config_file_path
    dsc_name                     = var.dsc_name
    cluster_id                   = var.cluster_id
    cluster_resource_group_id    = var.cluster_resource_group_id
    cluster_config_endpoint_type = local.cluster_config_endpoint_type_effective
    cluster_region               = local.cluster_region
    ibmcloud_api_key             = sensitive(var.ibmcloud_api_key)
    binaries_path                = local.binaries_path
  }

  # On destroy: delete DSC PVCs after helm uninstall. RECLAIMPOLICY=Retain PVs
  # are printed for manual deletion; Delete-policy PVs are removed automatically.
  # on_failure = continue: PVC cleanup is best-effort — if the cluster or
  # namespace is already gone (e.g. force-deleted externally), a kubectl error
  # must not block the rest of `terraform destroy`.
  provisioner "local-exec" {
    when        = destroy
    on_failure  = continue
    interpreter = ["/bin/bash", "-c"]
    environment = {
      KUBECONFIG                = try(coalesce(try(self.input.kubeconfig_path, null)), "")
      CLUSTER_ID                = try(coalesce(try(self.input.cluster_id, null)), "")
      CLUSTER_RESOURCE_GROUP_ID = try(coalesce(try(self.input.cluster_resource_group_id, null)), "")
      CLUSTER_ENDPOINT_TYPE     = try(coalesce(try(self.input.cluster_config_endpoint_type, null)), "")
      CLUSTER_REGION            = try(coalesce(try(self.input.cluster_region, null)), "")
      IBMCLOUD_API_KEY          = try(coalesce(try(self.input.ibmcloud_api_key, null)), "") # pragma: allowlist secret
      BINARIES_PATH             = try(coalesce(try(self.input.binaries_path, null)), "/tmp")
    }
    command = "${path.module}/scripts/purge-stale-dsc-pvc.sh '${try(coalesce(try(self.input.namespace, null)), "ibm-brs-data-source-connector")}' '${try(coalesce(try(self.input.dsc_name, null)), "dsc")}' destroy"
  }

  depends_on = [
    kubernetes_namespace_v1.dsc_namespace,
    kubernetes_manifest.dsc_block_sc,
  ]
}
##############################################################################
# Check for existing BRS agent namespaces (conflict detection)
##############################################################################

# If a brs-backup-agent-* namespace already exists on the cluster, it means
# the cluster is already registered to a BRS instance. We should not silently
# overwrite or re-attach the cluster to a new BRS instance, as this would
# fragment backup data across BRS instances and confuse customers.
# Exit early with a clear explanation of what the customer must do.
resource "terraform_data" "check_existing_registration" {
  count = local.stage_dsc_helm_deployment ? 1 : 0

  input = {
    kubeconfig_path = data.ibm_container_cluster_config.cluster_config[0].config_file_path
  }

  # See wait_for_dsc_node_ready: same Schematics temp-dir drift reason.
  lifecycle {
    ignore_changes = [input]
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    environment = {
      KUBECONFIG = self.input.kubeconfig_path
    }
    command = "${path.module}/scripts/check-existing-registration.sh"
  }

  depends_on = [
    data.ibm_container_cluster_config.cluster_config,
    terraform_data.install_dependencies,
  ]
}



##############################################################################
# Purge stale DSC PVCs before Helm install
##############################################################################

# Orphaned PVCs from a failed install hold stale gandalf state and an expired
# token; re-mounting them crashes the DSC immediately. The script deletes them
# only when no live pod exists — upgrades are safe. Destroy-time PVC cleanup
# is handled by dsc_immutable_values (destroyed after helm_release).
resource "terraform_data" "purge_stale_dsc_pvc" {
  count = local.stage_dsc_helm_deployment ? 1 : 0

  triggers_replace = {
    namespace          = kubernetes_namespace_v1.dsc_namespace[0].metadata[0].name
    registration_token = var.brs_registration_token != null ? var.brs_registration_token : ""
  }

  input = {
    namespace       = kubernetes_namespace_v1.dsc_namespace[0].metadata[0].name
    kubeconfig_path = data.ibm_container_cluster_config.cluster_config[0].config_file_path
    dsc_name        = var.dsc_name
  }

  # See wait_for_dsc_node_ready: same Schematics temp-dir drift reason.
  lifecycle {
    ignore_changes = [input]
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    environment = {
      KUBECONFIG = self.input.kubeconfig_path
    }
    command = "${path.module}/scripts/purge-stale-dsc-pvc.sh '${self.input.namespace}' '${self.input.dsc_name}'"
  }

  depends_on = [
    kubernetes_namespace_v1.dsc_namespace,
    terraform_data.check_existing_registration,
    terraform_data.install_dependencies,
  ]
}

##############################################################################
# Data Source Connector Metadata & Helm Release
##############################################################################

data "ibm_backup_recovery_connectors_metadata" "connectors_metadata" {
  count           = local.stage_dsc_helm_deployment && var.dsc_chart_uri == null && var.execution_stage != "cluster_prep" && var.brs_connector_metadata == null ? 1 : 0
  x_ibm_tenant_id = var.brs_tenant_id
  endpoint_type   = var.brs_endpoint_type
  instance_id     = var.brs_instance_guid
  region          = local.brs_instance_region
  service_name    = var.brs_service_type
}

resource "helm_release" "data_source_connector" {
  count = local.stage_dsc_helm_deployment ? 1 : 0

  name             = var.dsc_name
  chart            = local.dsc_chart
  repository       = local.dsc_chart_location
  namespace        = kubernetes_namespace_v1.dsc_namespace[0].metadata[0].name
  version          = local.dsc_chart_version != "" ? local.dsc_chart_version : null
  create_namespace = false
  timeout          = var.dsc_helm_timeout
  wait             = true
  atomic           = false # DSC docs §8: rollbacks are unsupported and can corrupt PVC state.
  cleanup_on_fail  = true

  values = [
    yamlencode({
      secrets = {
        registrationToken = var.brs_registration_token != null ? var.brs_registration_token : ""
      }
      # image.tag is intentionally omitted — the chart uses its AppVersion as the
      # default tag, which is pinned to the chart version in dsc_chart_uri.
      # DSC docs §6.1: "image.tag need not be supplied during helm install/upgrade".
      replicaCount     = var.dsc_replicas
      fullnameOverride = var.dsc_name
      resources = {
        limits = {
          cpu    = var.dsc_pod_cpu_limits
          memory = var.dsc_pod_memory_limits
        }
        requests = {
          cpu    = var.dsc_pod_cpu_requests
          memory = var.dsc_pod_memory_requests
        }
      }
      nodeSelector = var.create_dsc_worker_pool ? {
        "dedicated" = "data-source-connector"
      } : {}
      tolerations = var.create_dsc_worker_pool ? [
        {
          key      = "dedicated"
          operator = "Equal"
          value    = "data-source-connector"
          effect   = "NoSchedule"
        }
      ] : []
      volumeClaimTemplate = {
        # Frozen at first apply — see dsc_immutable_values.
        storageClass = terraform_data.dsc_immutable_values[0].input.storage_class
      }
      deploymentPlatform = {
        rocp = {
          # OpenShift (ROKS) requires SCC permissions for nonroot-v2; standard Kubernetes (IKS) does not.
          sccEnabled = var.kube_type == "openshift"
        }
      }
    })
  ]

  depends_on = [
    terraform_data.install_dependencies,
    terraform_data.dsc_immutable_values,
    terraform_data.purge_dsc_pvc_on_destroy,
    terraform_data.wait_for_dsc_node_ready,
    terraform_data.check_existing_registration,
    terraform_data.purge_stale_dsc_pvc,
    ibm_container_vpc_worker_pool.data_source_connector,
    ibm_container_worker_pool.data_source_connector,
    kubernetes_namespace_v1.dsc_namespace,
  ]

  lifecycle {
    precondition {
      condition = (
        var.kube_type == "kubernetes" ? contains(["kIksVpc", "kIksClassic"], var.connection_env_type) :
        var.kube_type == "openshift" ? contains(["kRoksVpc", "kRoksClassic"], var.connection_env_type) :
        false
      )
      error_message = "Invalid connection_env_type '${var.connection_env_type}' for kube_type '${var.kube_type}'. When kube_type is 'kubernetes', connection_env_type must be 'kIksVpc' or 'kIksClassic'. When kube_type is 'openshift', connection_env_type must be 'kRoksVpc' or 'kRoksClassic'."
    }
  }

  # Post-install diagnostics snapshot (runs after helm_release succeeds;
  # on_failure = continue ensures diagnostics never fail an otherwise healthy install).
  provisioner "local-exec" {
    on_failure  = continue
    interpreter = ["/bin/bash", "-c"]
    environment = {
      KUBECONFIG    = data.ibm_container_cluster_config.cluster_config[0].config_file_path
      BINARIES_PATH = local.binaries_path
    }
    command = "${path.module}/scripts/dsc-helm-diagnostics.sh '${self.namespace}' '${local.dsc_storage_class}'"
  }
}

##############################################################################
# BRS Agent Service Account & RBAC
##############################################################################

# Ignore changes to image_pull_secret, secret, and annotations as they are
# updated by the cluster outside of terraform. This prevents terraform from
# recreating/updating the service account on every apply.
resource "kubernetes_service_account_v1" "brsagent" {
  count = local.stage_dsc_helm_deployment ? 1 : 0

  metadata {
    name      = "brsagent"
    namespace = var.dsc_namespace
  }

  lifecycle {
    ignore_changes = [
      image_pull_secret,
      secret,
      metadata[0].annotations,
    ]
  }
  depends_on = [kubernetes_namespace_v1.dsc_namespace]
}

resource "kubernetes_cluster_role_binding_v1" "brsagent_admin" {
  count = local.stage_dsc_helm_deployment ? 1 : 0

  metadata {
    name = "brsagent-admin"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "cluster-admin"
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.brsagent[0].metadata[0].name
    namespace = kubernetes_service_account_v1.brsagent[0].metadata[0].namespace
  }
}

resource "kubernetes_secret_v1" "brsagent_token" {
  count = local.stage_dsc_helm_deployment ? 1 : 0

  metadata {
    name      = "brsagent-token"
    namespace = kubernetes_service_account_v1.brsagent[0].metadata[0].namespace
    annotations = {
      "kubernetes.io/service-account.name" = kubernetes_service_account_v1.brsagent[0].metadata[0].name
    }
  }
  type                           = "kubernetes.io/service-account-token"
  wait_for_service_account_token = true
}

##############################################################################
# Source Registration
##############################################################################

# Wait for DSC to stabilize after helm installation before source registration.
resource "time_sleep" "wait_for_dsc_stabilization" {
  count      = local.stage_dsc_helm_deployment ? 1 : 0
  depends_on = [helm_release.data_source_connector]

  # 10m observed minimum for the DSC gRPC tunnel to BRS to fully establish after
  # the pod passes Kubernetes readiness (/bifrost/readyz). The readiness probe only
  # confirms the HTTP server started — the BRS cluster-config protobin handshake
  # and reverse-tunnel setup take several additional minutes. Without this wait,
  # source_registration hits the BRS API before the DSC has connected, causing
  # RegisterProtectionSourceWithContext: Gateway Timeout (BRS internal 9-10 min limit).
  create_duration = "10m"
}

# On destroy this sends DELETE to BRS, permanently removing the connector identity.
# Correct for a full terraform destroy (PVCs also deleted).
# NOT correct for a temporary scale-down (kubectl scale ... --replicas=0): pods
# retain their identity and reconnect automatically when scaled back up — do not
# deregister. Because terraform destroy always deletes PVCs too, the destroy path
# here is always safe.
resource "ibm_backup_recovery_source_registration" "source_registration" {
  count = local.stage_brs_registration ? 1 : 0

  x_ibm_tenant_id = var.brs_tenant_id
  environment     = "kKubernetes"
  connection_id   = var.brs_connection_id
  endpoint_type   = var.brs_endpoint_type
  instance_id     = var.brs_instance_guid
  region          = local.brs_instance_region
  service_name    = var.brs_service_type

  kubernetes_params {
    endpoint                = local.cluster_endpoint
    kubernetes_distribution = var.kube_type == "openshift" ? "kROKS" : "kIKS"
    dynamic "auto_protect_config" {
      for_each = var.enable_auto_protect && var.auto_protect_policy_name != null && try(var.resolved_policy_ids[var.auto_protect_policy_name], null) != null ? [1] : []
      content {
        is_default_auto_protected = true
        policy_id                 = var.resolved_policy_ids[var.auto_protect_policy_name]
      }
    }
    kubernetes_type    = "kCluster"
    client_private_key = try(chomp(kubernetes_secret_v1.brsagent_token[0].data["token"]), chomp(var.brsagent_token), "")
    # Set explicitly: IBM provider >= 2.7.0 sends an unset datamover_hostport_number
    # as 0, which the BRS API rejects unless datamover_service_type is HostPort
    # ("Hostport number is supported only with service type 'HostPort'").
    # Defaults (kHostPort / 33769) are the documented defaults for the datamover.
    # The port is only meaningful for kHostPort, so it is not set for other service types.
    datamover_service_type    = var.datamover_service_type
    datamover_hostport_number = var.datamover_service_type == "kHostPort" ? var.datamover_hostport_number : null

    # Custom container image overrides (for private registries or pinning).
    # If var.registration_images is null, all image locations evaluate to null and BRS uses native default images.
    cohesity_dataprotect_plugin_image_location = try(var.registration_images.cohesity_dataprotect_plugin, null)
    data_mover_image_location                  = try(var.registration_images.data_mover, null)
    init_container_image_location              = try(var.registration_images.init_container, null)
    velero_aws_plugin_image_location           = try(var.registration_images.velero_aws_plugin, null)
    velero_image_location                      = try(var.registration_images.velero, null)
    velero_openshift_plugin_image_location     = try(var.registration_images.velero_openshift_plugin, null)
    upgrade_mode                               = var.upgrade_mode
  }

  lifecycle {
    precondition {
      condition     = local.stage_dsc_helm_deployment || (var.brsagent_token != null && trimspace(var.brsagent_token) != "")
      error_message = "brsagent_token must be provided when registering a cluster without DSC Helm deployment (e.g. execution_stage = \"brs_management\" or \"custom\" with enable_dsc_helm_deployment = false)."
    }

    # Workaround for IBM provider bug where unset connector_group_id is stored as -1
    # in state, causing perpetual -1 -> null drift and update failures
    # ("Entity access info must contain endpoint").
    # Remove once https://github.com/IBM-Cloud/terraform-provider-ibm/issues/7157 is resolved.
    ignore_changes = [connector_group_id]
  }

  depends_on = [
    helm_release.data_source_connector,
    time_sleep.wait_for_dsc_stabilization,
    # BRS removes the brs-backup-agent-* namespace and source registration
    # asynchronously after this DELETE, via the DSC tunnel and the brsagent RBAC,
    # so both must outlive it. Depending on both destroy-time waiters (rather than
    # the reverse) destroys them after us. Never reference this resource from
    # either waiter: that inverts the edge, runs them before the DELETE, and
    # orphans the namespace or races connection deletion.
    terraform_data.wait_before_helm_destroy,
    terraform_data.brs_source_deregistration_wait,
  ]
}

# Approve pending Kubernetes component upgrades (Velero, DataMover, Dataprotect plugin)
# for sources registered with upgrade_mode = "kAlwaysAsk" (IBM BaaS 7.3.13 / ibm >= 2.12.0).
resource "ibm_backup_recovery_kubernetes_component_upgrade_action" "component_upgrade" {
  count = local.stage_brs_registration && var.approve_kubernetes_component_upgrade ? 1 : 0

  action          = "Approve"
  source_id       = tonumber(split("::", ibm_backup_recovery_source_registration.source_registration[0].id)[1])
  x_ibm_tenant_id = var.brs_tenant_id
  instance_id     = var.brs_instance_guid
  region          = local.brs_instance_region
  endpoint_type   = var.brs_endpoint_type
  service_name    = var.brs_service_type

  depends_on = [terraform_data.wait_for_source_discovery]
}

# Poll until BRS confirms the source registration is gone, before the data source
# connection is deleted — deleting a connection a source still references fails
# with "can't be deleted as it is being used by the source". Runs after the DELETE
# and before the helm release / brsagent RBAC are torn down.
#
# Identified by connection ID + cluster endpoint, never by source_id: referencing
# the registration resource inverts the destroy edge and runs this poller before
# the DELETE it is waiting on.
resource "terraform_data" "brs_source_deregistration_wait" {
  count = local.stage_brs_registration ? 1 : 0

  depends_on = [
    helm_release.data_source_connector,
    kubernetes_cluster_role_binding_v1.brsagent_admin,
    kubernetes_secret_v1.brsagent_token,
  ]

  input = {
    region           = local.brs_instance_region
    tenant_id        = var.brs_tenant_id
    brs_endpoint     = local.backup_recovery_instance_url
    connection_id    = tostring(var.brs_connection_id)
    cluster_endpoint = local.cluster_endpoint
    ibmcloud_api_key = sensitive(var.ibmcloud_api_key) # pragma: allowlist secret
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["/bin/bash", "-c"]
    # Signature: REGION TENANT BRS_ENDPOINT CONNECTION_ID CLUSTER_ENDPOINT [TIMEOUT_S] [POLL_S]
    # Exits 0 on timeout so destroy always proceeds.
    command = "${path.module}/scripts/wait-for-deregistration.sh '${try(coalesce(try(self.input.region, null)), "")}' '${try(coalesce(try(self.input.tenant_id, null)), "")}' '${try(coalesce(try(self.input.brs_endpoint, null)), "")}' '${try(coalesce(try(self.input.connection_id, null)), "")}' '${try(coalesce(try(self.input.cluster_endpoint, null)), "")}' 600 20"
    environment = {
      IBMCLOUD_API_KEY = try(coalesce(try(self.input.ibmcloud_api_key, null)), "") # pragma: allowlist secret
    }
  }
}

# Destroy-time gate: keeps the DSC pod and the brsagent SA/CRB/token alive until
# BRS has finished removing the brs-backup-agent-* namespace. source_registration
# depends on this, so it runs after the DELETE; helm_release and the brsagent RBAC
# depend on it, so they are torn down only once it returns.
resource "terraform_data" "wait_before_helm_destroy" {
  count = local.stage_brs_registration ? 1 : 0

  depends_on = [
    helm_release.data_source_connector,
    kubernetes_cluster_role_binding_v1.brsagent_admin,
    kubernetes_secret_v1.brsagent_token,
  ]

  # This resource exists solely to run a destroy-time provisioner (namespace
  # cleanup) before the helm release is destroyed; it has no create/update
  # behavior, so it never needs to be replaced. Values needed by the destroy
  # provisioner are stored in input (available via self.input at destroy time).
  # No triggers_replace: a helm release update (e.g. the by-design registration
  # token rotation) would make helm_release.id "known after apply" and cascade
  # into a spurious replacement. An input change is only ever an in-place update
  # that runs no provisioner, so it is side-effect free.
  input = {
    kubeconfig_path              = try(data.ibm_container_cluster_config.cluster_config[0].config_file_path, "")
    dsc_namespace                = var.dsc_namespace
    binaries_path                = local.binaries_path
    cluster_id                   = var.cluster_id
    cluster_resource_group_id    = var.cluster_resource_group_id
    cluster_config_endpoint_type = local.cluster_config_endpoint_type_effective
    cluster_region               = local.cluster_region
    cluster_endpoint             = try(coalesce(local.cluster_kubectl_endpoint), "")
    cluster_token                = sensitive(try(chomp(kubernetes_secret_v1.brsagent_token[0].data["token"]), chomp(var.brsagent_token), ""))
    ibmcloud_api_key             = sensitive(var.ibmcloud_api_key)
  }

  # self.input is wrapped in try() so the destroy provisioner stays safe when the
  # resource instance was created by an older module version that stored these
  # values in triggers_replace instead of input (in that case self.input is null
  # in state). When KUBECONFIG is missing or stale on a fresh destroy runner,
  # ensure_kubeconfig refreshes credentials via ibmcloud ks or brsagent token.
  provisioner "local-exec" {
    when        = destroy
    interpreter = ["/bin/bash", "-c"]
    # Signature: DSC_NAMESPACE [MAX_ATTEMPTS] [BINARIES_PATH]. 30 x 30s = 15 min.
    # Always exits 0 — an unreachable cluster must not block destroy — but says so.
    command = "${path.module}/scripts/wait_for_namespace_cleanup.sh '${try(coalesce(try(self.input.dsc_namespace, null)), "ibm-brs-data-source-connector")}' 30 '${try(coalesce(try(self.input.binaries_path, null)), "/tmp")}'"
    environment = {
      KUBECONFIG                = try(coalesce(try(self.input.kubeconfig_path, null)), "")
      CLUSTER_ID                = try(coalesce(try(self.input.cluster_id, null)), "")
      CLUSTER_RESOURCE_GROUP_ID = try(coalesce(try(self.input.cluster_resource_group_id, null)), "")
      CLUSTER_ENDPOINT_TYPE     = try(coalesce(try(self.input.cluster_config_endpoint_type, null)), "")
      CLUSTER_REGION            = try(coalesce(try(self.input.cluster_region, null)), "")
      CLUSTER_ENDPOINT          = try(coalesce(try(self.input.cluster_endpoint, null)), "")
      CLUSTER_TOKEN             = try(coalesce(try(self.input.cluster_token, null)), "")
      IBMCLOUD_API_KEY          = try(coalesce(try(self.input.ibmcloud_api_key, null)), "") # pragma: allowlist secret
    }
  }
}

# Poll the BRS protection-sources API until the DSC initial discovery pass is
# complete — i.e., until the registered cluster appears as a source node with
# at least one child object (namespace or PVC).  This replaces the old blind
# time_sleep which was either too short (sources empty) or wasteful (waited
# long after discovery had already finished).
#
# The script calls `ibmcloud backup-recovery protection-source list` every 30 s
# and exits 0 as soon as children are visible, or exits 1 after a configurable
# timeout (default 30 min).  Terraform will surface the timeout as a clear
# error rather than a silent precondition failure.
resource "terraform_data" "wait_for_source_discovery" {
  count = local.stage_brs_registration ? 1 : 0

  depends_on = [
    ibm_backup_recovery_source_registration.source_registration,
    helm_release.data_source_connector,
    terraform_data.install_dependencies
  ]

  triggers_replace = {
    connection_id = var.brs_connection_id
    dsc_version   = local.dsc_chart_version
    source_id     = try(tostring(ibm_backup_recovery_source_registration.source_registration[0].source_id), "")
  }

  input = {
    region          = local.brs_instance_region
    tenant_id       = var.brs_tenant_id
    registration_id = try(tostring(ibm_backup_recovery_source_registration.source_registration[0].source_id), "")
    brs_endpoint    = local.backup_recovery_instance_url
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    # Script signature: REGION TENANT REGISTRATION_ID BRS_ENDPOINT [TIMEOUT_S] [POLL_S]
    command = "${path.module}/scripts/wait-for-source-discovery.sh '${try(coalesce(try(self.input.region, null)), "")}' '${try(coalesce(try(self.input.tenant_id, null)), "")}' '${try(coalesce(try(self.input.registration_id, null)), "")}' '${try(coalesce(try(self.input.brs_endpoint, null)), "")}'"
    environment = {
      IBMCLOUD_API_KEY = var.ibmcloud_api_key # pragma: allowlist secret
    }
  }
}

##############################################################################
# Patch Datamover Tolerations (Stopgap for Tainted Nodes)
##############################################################################

# BRS does not currently expose tolerations in its source registration API.
# If a cluster has tainted worker nodes (e.g. GPU, database, or dedicated pools),
# cohesity-dm cannot schedule there by default, preventing backups of workloads
# on those nodes. This resource patches the cohesity-dm DaemonSet with user-defined
# tolerations once BRS has deployed the agent and discovery completes.
resource "terraform_data" "patch_datamover_tolerations" {
  count = local.stage_brs_registration && length(var.datamover_tolerations) > 0 ? 1 : 0

  depends_on = [
    terraform_data.wait_for_source_discovery,
    terraform_data.install_dependencies,
    ibm_backup_recovery_source_registration.source_registration,
  ]

  triggers_replace = {
    tolerations_hash = md5(jsonencode(var.datamover_tolerations))
    source_id        = try(tostring(ibm_backup_recovery_source_registration.source_registration[0].source_id), "")
  }

  input = {
    kubeconfig_path  = try(data.ibm_container_cluster_config.cluster_config[0].config_file_path, "")
    cluster_endpoint = local.cluster_kubectl_endpoint
    ca_certificate   = try(data.ibm_container_cluster_config.cluster_config[0].ca_certificate, "")
    token            = sensitive(try(chomp(kubernetes_secret_v1.brsagent_token[0].data["token"]), chomp(var.brsagent_token), ""))
    tolerations_json = jsonencode(var.datamover_tolerations)
    binaries_path    = local.binaries_path
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = "${path.module}/scripts/patch-datamover-tolerations.sh"
    environment = {
      KUBECONFIG       = self.input.kubeconfig_path
      CLUSTER_ENDPOINT = self.input.cluster_endpoint
      CLUSTER_CA_CERT  = try(coalesce(try(self.input.ca_certificate, null)), "")
      CLUSTER_TOKEN    = self.input.token
      TOLERATIONS_JSON = self.input.tolerations_json
      BINARIES_PATH    = self.input.binaries_path
    }
  }
}

data "ibm_backup_recovery_protection_sources" "sources" {
  count           = local.stage_brs_registration || local.stage_protection_groups ? 1 : 0
  x_ibm_tenant_id = var.brs_tenant_id
  environment     = "kKubernetes"
  instance_id     = var.brs_instance_guid
  region          = local.brs_instance_region
  endpoint_type   = var.brs_endpoint_type
  service_name    = var.brs_service_type
  # Cap hierarchy depth to the 3 levels traversed below (cluster -> namespace -> workload)
  # and avoid IBM provider schema-depth crashes on 4-level nested Kubernetes source trees.
  # Tracked in https://github.com/IBM-Cloud/terraform-provider-ibm/issues/7158.
  num_levels = 3

  depends_on = [
    terraform_data.wait_for_source_discovery,
    terraform_data.patch_datamover_tolerations,
  ]
}

##############################################################################
# Locals — Protection Source Tree
#
# Flatten the kKubernetes source tree returned by the BRS protection-sources
# API into a flat name→ID map used to resolve protection group object names
# (namespaces, PVCs, etc.) to the numeric IDs that the BRS API requires.
#
# The tree has three levels inside each environment envelope:
#
#   protection_sources[N]          ← env envelope (no protection_source attr)
#     └── nodes[M]                 ← cluster node
#           IKS:  protection_source[0].id = cluster source_id
#           OCP:  NO protection_source attr at this level
#           └── nodes[K]           ← namespace / label nodes
#                 IKS:  protection_source[0].id = namespace object id
#                 OCP:  protection_source[0].id = namespace object id
#                       protection_source[0].parent_id = cluster source_id
#                 └── nodes[J]     ← workload nodes (PVCs, pods, etc.)
#
# When source_id is not yet known or not found in the tree (source discovery
# still in progress), the cluster filter is skipped so all nodes are included —
# this avoids an empty all_flat_objects and prevents a spurious precondition
# failure while the DSC is still doing its initial discovery pass.
##############################################################################

locals {
  # The registered source_id as a string — used for tree-filtering comparisons.
  source_id_str = try(tostring(ibm_backup_recovery_source_registration.source_registration[0].source_id), "")

  # All top-level environment entries returned by the BRS protection-sources API,
  # with a null guard so the expression is safe before the data source is populated.
  raw_envs = try(data.ibm_backup_recovery_protection_sources.sources[0].protection_sources, []) != null ? try(data.ibm_backup_recovery_protection_sources.sources[0].protection_sources, []) : []

  # IKS clusters: the registered source_id equals protection_source[0].id on the
  # cluster node. Build a set of all such IDs so we can cheaply detect IKS mode.
  known_cluster_node_ids = toset(flatten([
    for env in local.raw_envs : [
      for cluster_node in(env.nodes != null ? env.nodes : []) :
      tostring(cluster_node.protection_source[0].id)
      if cluster_node.protection_source != null && length(cluster_node.protection_source) > 0
    ]
  ]))

  # OCP clusters: the registered source_id appears as protection_source[0].parent_id
  # on namespace nodes. Build a set of all such parent IDs so we can detect OCP mode.
  known_namespace_parent_ids = toset(flatten([
    for env in local.raw_envs : [
      for cluster_node in(env.nodes != null ? env.nodes : []) : [
        for namespace_node in(cluster_node.nodes != null ? cluster_node.nodes : []) :
        tostring(try(namespace_node.protection_source[0].parent_id, ""))
        if namespace_node.protection_source != null && length(namespace_node.protection_source) > 0 &&
        try(namespace_node.protection_source[0].parent_id, null) != null
      ]
    ]
  ]))

  # Whether to scope the tree walk to a single registered cluster.
  # Skipped when source_id is not yet known or not found in the tree.
  should_filter_by_registered_cluster = (
    try(ibm_backup_recovery_source_registration.source_registration[0].source_id, null) != null &&
    (
      contains(local.known_cluster_node_ids, local.source_id_str) ||
      contains(local.known_namespace_parent_ids, local.source_id_str)
    )
  )

  # Cluster-level nodes — one per registered cluster within each environment.
  # When filtering is active, only the node matching the registered cluster is kept.
  #   IKS: match by cluster_node.protection_source[0].id == source_id
  #   OCP: match by any namespace child having protection_source[0].parent_id == source_id
  cluster_nodes = flatten([
    for env in local.raw_envs : [
      for cluster_node in(env.nodes != null ? env.nodes : []) : cluster_node
      if !local.should_filter_by_registered_cluster ||
      # IKS path — source_id is the cluster node's own object ID
      (cluster_node.protection_source != null &&
        length(cluster_node.protection_source) > 0 &&
      tostring(cluster_node.protection_source[0].id) == local.source_id_str) ||
      # OCP path — source_id appears as parent_id on one of the cluster's namespace children
      anytrue([
        for namespace_node in(cluster_node.nodes != null ? cluster_node.nodes : []) :
        (namespace_node.protection_source != null &&
          length(namespace_node.protection_source) > 0 &&
        tostring(try(namespace_node.protection_source[0].parent_id, "")) == local.source_id_str)
      ])
    ]
  ])

  # protection_source entries on cluster-level nodes (the cluster objects themselves).
  cluster_protection_sources = flatten([
    for cluster_node in local.cluster_nodes : [
      for ps in(cluster_node.protection_source != null ? cluster_node.protection_source : []) : {
        id   = ps.id
        name = ps.name
      }
    ]
  ])

  # Namespace-level nodes — direct children of each cluster node.
  namespace_nodes = flatten([
    for cluster_node in local.cluster_nodes :
    (cluster_node.nodes != null ? cluster_node.nodes : [])
  ])

  # protection_source entries on namespace nodes (namespace / project objects).
  namespace_protection_sources = flatten([
    for namespace_node in local.namespace_nodes : [
      for ps in(namespace_node.protection_source != null ? namespace_node.protection_source : []) : {
        id   = ps.id
        name = ps.name
      }
    ]
  ])

  # Workload-level nodes — direct children of each namespace node (PVCs, pods, etc.).
  workload_nodes = flatten([
    for namespace_node in local.namespace_nodes :
    (namespace_node.nodes != null ? namespace_node.nodes : [])
  ])

  # protection_source entries on workload nodes (individual PVC / workload objects).
  workload_protection_sources = flatten([
    for workload_node in local.workload_nodes : [
      for ps in(workload_node.protection_source != null ? workload_node.protection_source : []) : {
        id   = ps.id
        name = ps.name
      }
    ]
  ])

  # Flat list of every discoverable object across all three levels, indexed by name.
  # The grouping operator (...) keeps duplicate names as a list so the map never
  # errors when the same name appears at more than one level.
  all_flat_objects     = concat(local.cluster_protection_sources, local.namespace_protection_sources, local.workload_protection_sources)
  object_name_to_id    = { for obj in local.all_flat_objects : obj.name => obj.id... }
  namespace_name_to_id = { for obj in local.namespace_protection_sources : obj.name => obj.id... }

  # Partition each protection group's `objects` into:
  #  - label_names: plain name-only entries (no `id` and no per-object overrides)
  #    are automatically translated to ["kubernetes.io/metadata.name:<name>"] when
  #    a source_id is available (managed source_registration or explicit pg.source_id),
  #    so BRS protects them by namespace label without binding to fragile internal
  #    namespace object IDs (resilient to namespace delete/recreate/restore).
  #    In split-stage "custom" mode with enable_brs_registration = false and no
  #    pg.source_id, ibm v2.12.0 requires source_id for label_names, so plain
  #    objects remain in `objects` and resolve via namespace_name_to_id.
  #  - objects: entries with an explicit `id` or any per-object override
  #    (backup_only_pvc, include_pvcs, exclude_pvcs, quiesce_groups, resource or
  #    label filters) that require `kubernetes_params.objects`.
  pg_effective_params = {
    for pg in var.protection_groups : pg.name => {
      label_names = concat(
        coalesce(pg.label_names, []),
        [
          for o in coalesce(pg.objects, []) : ["kubernetes.io/metadata.name:${o.name}"]
          if(local.stage_brs_registration || pg.source_id != null) &&
          length(coalesce(pg.label_ids, [])) == 0 &&
          o.id == null &&
          o.name != null && o.name != "" &&
          !coalesce(o.backup_only_pvc, false) &&
          !coalesce(o.fail_backup_on_hook_failure, false) &&
          length(coalesce(o.included_resources, [])) == 0 &&
          length(coalesce(o.excluded_resources, [])) == 0 &&
          length(coalesce(o.include_pvcs, [])) == 0 &&
          length(coalesce(o.exclude_pvcs, [])) == 0 &&
          o.include_params == null &&
          o.exclude_params == null &&
          length(coalesce(o.quiesce_groups, [])) == 0
        ]
      )
      objects = [
        for o in coalesce(pg.objects, []) : o
        if !(
          (local.stage_brs_registration || pg.source_id != null) &&
          length(coalesce(pg.label_ids, [])) == 0 &&
          o.id == null &&
          o.name != null && o.name != "" &&
          !coalesce(o.backup_only_pvc, false) &&
          !coalesce(o.fail_backup_on_hook_failure, false) &&
          length(coalesce(o.included_resources, [])) == 0 &&
          length(coalesce(o.excluded_resources, [])) == 0 &&
          length(coalesce(o.include_pvcs, [])) == 0 &&
          length(coalesce(o.exclude_pvcs, [])) == 0 &&
          o.include_params == null &&
          o.exclude_params == null &&
          length(coalesce(o.quiesce_groups, [])) == 0
        ) && (o.id != null || try(local.namespace_name_to_id[o.name][0], null) != null)
      ]
      unresolved_object_names = [
        for o in coalesce(pg.objects, []) : o.name
        if !(
          (local.stage_brs_registration || pg.source_id != null) &&
          length(coalesce(pg.label_ids, [])) == 0 &&
          o.id == null &&
          o.name != null && o.name != "" &&
          !coalesce(o.backup_only_pvc, false) &&
          !coalesce(o.fail_backup_on_hook_failure, false) &&
          length(coalesce(o.included_resources, [])) == 0 &&
          length(coalesce(o.excluded_resources, [])) == 0 &&
          length(coalesce(o.include_pvcs, [])) == 0 &&
          length(coalesce(o.exclude_pvcs, [])) == 0 &&
          o.include_params == null &&
          o.exclude_params == null &&
          length(coalesce(o.quiesce_groups, [])) == 0
        ) && o.id == null && o.name != null && o.name != "" && try(local.namespace_name_to_id[o.name][0], null) == null
      ]
    }
  }
}

##############################################################################
# Protection Groups (granular backup control)
##############################################################################

resource "ibm_backup_recovery_protection_group" "protection_group" {
  for_each = local.stage_protection_groups ? { for pg in var.protection_groups : pg.name => pg } : {}

  x_ibm_tenant_id    = var.brs_tenant_id
  name               = each.value.name
  environment        = "kKubernetes"
  policy_id          = var.resolved_policy_ids[each.value.policy_name]
  description        = each.value.description
  is_paused          = each.value.is_paused
  abort_in_blackouts = each.value.abort_in_blackouts
  pause_in_blackouts = each.value.pause_in_blackouts
  priority           = each.value.priority
  qos_policy         = each.value.qos_policy
  endpoint_type      = var.brs_endpoint_type
  instance_id        = var.brs_instance_guid
  service_name       = var.brs_service_type
  region             = local.brs_instance_region
  delete_snapshots   = each.value.delete_snapshots

  kubernetes_params {
    enable_indexing                          = each.value.enable_indexing
    leverage_csi_snapshot                    = each.value.leverage_csi_snapshot
    non_snapshot_backup                      = each.value.non_snapshot_backup
    volume_backup_failure                    = each.value.volume_backup_failure
    exclude_object_ids                       = each.value.exclude_object_ids != null ? each.value.exclude_object_ids : []
    label_ids                                = each.value.label_ids
    exclude_label_ids                        = each.value.exclude_label_ids
    source_id                                = (length(local.pg_effective_params[each.key].label_names) > 0 || length(coalesce(each.value.exclude_label_names, [])) > 0) ? try(tonumber(split("::", ibm_backup_recovery_source_registration.source_registration[0].id)[1]), each.value.source_id) : each.value.source_id
    cluster_scoped_resource_inclusion_policy = each.value.cluster_scoped_resource_inclusion_policy

    dynamic "label_names" {
      for_each = local.pg_effective_params[each.key].label_names
      content {
        names = label_names.value
      }
    }

    dynamic "exclude_label_names" {
      for_each = each.value.exclude_label_names != null ? each.value.exclude_label_names : []
      content {
        names = exclude_label_names.value
      }
    }

    dynamic "objects" {
      for_each = local.pg_effective_params[each.key].objects
      content {
        id                          = objects.value.id != null ? objects.value.id : try(local.namespace_name_to_id[objects.value.name][0], null)
        backup_only_pvc             = objects.value.backup_only_pvc
        fail_backup_on_hook_failure = objects.value.fail_backup_on_hook_failure
        included_resources          = objects.value.included_resources
        excluded_resources          = objects.value.excluded_resources

        dynamic "include_pvcs" {
          for_each = objects.value.include_pvcs != null ? objects.value.include_pvcs : []
          content {
            id   = include_pvcs.value.id != null ? include_pvcs.value.id : try(local.object_name_to_id[include_pvcs.value.name][0], null)
            name = include_pvcs.value.name
          }
        }

        # exclude_pvcs is omitted because ibm provider v2.12.0 marks exclude_pvcs.id
        # and exclude_pvcs.name as computed-only (IBM-Cloud/terraform-provider-ibm#7163).
        # Non-empty exclude_pvcs inputs are rejected via variable validation.

        dynamic "include_params" {
          for_each = objects.value.include_params != null ? [objects.value.include_params] : []
          content {
            label_combination_method = include_params.value.label_combination_method

            dynamic "label_vector" {
              for_each = include_params.value.label_vector != null ? include_params.value.label_vector : []
              content {
                key   = label_vector.value.key
                value = label_vector.value.value
              }
            }

            dynamic "selected_resources" {
              for_each = include_params.value.selected_resources != null ? include_params.value.selected_resources : []
              content {
                api_group         = selected_resources.value.api_group
                is_cluster_scoped = selected_resources.value.is_cluster_scoped
                kind              = selected_resources.value.kind
                name              = selected_resources.value.name
                version           = selected_resources.value.version

                dynamic "resource_list" {
                  for_each = selected_resources.value.resource_list != null ? selected_resources.value.resource_list : []
                  content {
                    entity_id = resource_list.value.entity_id
                    name      = resource_list.value.name
                  }
                }
              }
            }
          }
        }

        dynamic "exclude_params" {
          for_each = objects.value.exclude_params != null ? [objects.value.exclude_params] : []
          content {
            label_combination_method = exclude_params.value.label_combination_method

            dynamic "label_vector" {
              for_each = exclude_params.value.label_vector != null ? exclude_params.value.label_vector : []
              content {
                key   = label_vector.value.key
                value = label_vector.value.value
              }
            }

            dynamic "selected_resources" {
              for_each = exclude_params.value.selected_resources != null ? exclude_params.value.selected_resources : []
              content {
                api_group         = selected_resources.value.api_group
                is_cluster_scoped = selected_resources.value.is_cluster_scoped
                kind              = selected_resources.value.kind
                name              = selected_resources.value.name
                version           = selected_resources.value.version

                dynamic "resource_list" {
                  for_each = selected_resources.value.resource_list != null ? selected_resources.value.resource_list : []
                  content {
                    entity_id = resource_list.value.entity_id
                    name      = resource_list.value.name
                  }
                }
              }
            }
          }
        }

        dynamic "quiesce_groups" {
          for_each = objects.value.quiesce_groups != null ? objects.value.quiesce_groups : []
          content {
            quiesce_mode = quiesce_groups.value.quiesce_mode

            dynamic "quiesce_rules" {
              for_each = quiesce_groups.value.quiesce_rules
              content {
                dynamic "pod_selector_labels" {
                  for_each = quiesce_rules.value.pod_selector_labels != null ? quiesce_rules.value.pod_selector_labels : []
                  content {
                    key   = pod_selector_labels.value.key
                    value = pod_selector_labels.value.value
                  }
                }

                dynamic "pre_snapshot_hooks" {
                  for_each = quiesce_rules.value.pre_snapshot_hooks
                  content {
                    commands      = pre_snapshot_hooks.value.commands
                    container     = pre_snapshot_hooks.value.container
                    fail_on_error = pre_snapshot_hooks.value.fail_on_error
                    timeout       = pre_snapshot_hooks.value.timeout
                  }
                }

                dynamic "post_snapshot_hooks" {
                  for_each = quiesce_rules.value.post_snapshot_hooks
                  content {
                    commands      = post_snapshot_hooks.value.commands
                    container     = post_snapshot_hooks.value.container
                    fail_on_error = post_snapshot_hooks.value.fail_on_error
                    timeout       = post_snapshot_hooks.value.timeout
                  }
                }
              }
            }
          }
        }
      }
    }

    # Global label-based inclusion filter
    dynamic "include_params" {
      for_each = each.value.include_params != null ? [each.value.include_params] : []
      content {
        label_combination_method = include_params.value.label_combination_method

        dynamic "label_vector" {
          for_each = include_params.value.label_vector != null ? include_params.value.label_vector : []
          content {
            key   = label_vector.value.key
            value = label_vector.value.value
          }
        }

        dynamic "selected_resources" {
          for_each = include_params.value.selected_resources != null ? include_params.value.selected_resources : []
          content {
            api_group         = selected_resources.value.api_group
            is_cluster_scoped = selected_resources.value.is_cluster_scoped
            kind              = selected_resources.value.kind
            name              = selected_resources.value.name
            version           = selected_resources.value.version

            dynamic "resource_list" {
              for_each = selected_resources.value.resource_list != null ? selected_resources.value.resource_list : []
              content {
                entity_id = resource_list.value.entity_id
                name      = resource_list.value.name
              }
            }
          }
        }
      }
    }

    # Global label-based exclusion filter
    dynamic "exclude_params" {
      for_each = each.value.exclude_params != null ? [each.value.exclude_params] : []
      content {
        label_combination_method = exclude_params.value.label_combination_method

        dynamic "label_vector" {
          for_each = exclude_params.value.label_vector != null ? exclude_params.value.label_vector : []
          content {
            key   = label_vector.value.key
            value = label_vector.value.value
          }
        }

        dynamic "selected_resources" {
          for_each = exclude_params.value.selected_resources != null ? exclude_params.value.selected_resources : []
          content {
            api_group         = selected_resources.value.api_group
            is_cluster_scoped = selected_resources.value.is_cluster_scoped
            kind              = selected_resources.value.kind
            name              = selected_resources.value.name
            version           = selected_resources.value.version

            dynamic "resource_list" {
              for_each = selected_resources.value.resource_list != null ? selected_resources.value.resource_list : []
              content {
                entity_id = resource_list.value.entity_id
                name      = resource_list.value.name
              }
            }
          }
        }
      }
    }
  }

  dynamic "alert_policy" {
    for_each = each.value.alert_policy != null ? [each.value.alert_policy] : []
    content {
      backup_run_status                                   = alert_policy.value.backup_run_status
      raise_object_level_failure_alert                    = alert_policy.value.raise_object_level_failure_alert
      raise_object_level_failure_alert_after_each_attempt = alert_policy.value.raise_object_level_failure_alert_after_each_attempt
      raise_object_level_failure_alert_after_last_attempt = alert_policy.value.raise_object_level_failure_alert_after_last_attempt

      dynamic "alert_targets" {
        for_each = alert_policy.value.alert_targets != null ? alert_policy.value.alert_targets : []
        content {
          email_address  = alert_targets.value.email_address
          language       = alert_targets.value.language
          recipient_type = alert_targets.value.recipient_type
        }
      }
    }
  }

  dynamic "sla" {
    for_each = each.value.sla != null ? each.value.sla : []
    content {
      backup_run_type = sla.value.backup_run_type
      sla_minutes     = sla.value.sla_minutes
    }
  }

  dynamic "start_time" {
    for_each = each.value.start_time != null ? [each.value.start_time] : []
    content {
      hour      = start_time.value.hour
      minute    = start_time.value.minute
      time_zone = start_time.value.time_zone
    }
  }

  dynamic "advanced_configs" {
    for_each = each.value.advanced_configs != null ? each.value.advanced_configs : []
    content {
      key   = advanced_configs.value.key
      value = advanced_configs.value.value
    }
  }

  depends_on = [
    data.ibm_backup_recovery_protection_sources.sources,
    terraform_data.wait_for_source_discovery
  ]

  lifecycle {
    precondition {
      condition     = length(local.all_flat_objects) > 0
      error_message = <<-EOT
        Protection sources are empty. The Data Source Connector may not have completed
        its initial discovery yet. Wait a few minutes and run 'terraform apply' again.
      EOT
    }

    precondition {
      condition     = length(local.pg_effective_params[each.key].unresolved_object_names) == 0
      error_message = "Protection group '${each.key}' references object namespace(s) not found in discovered BRS protection sources: ${join(", ", local.pg_effective_params[each.key].unresolved_object_names)}. Verify the namespace(s) exist on the cluster and have been discovered."
    }

    # Narrow ignore_changes to the specific BRS server-mutated sub-fields that
    # drift on read (objects ordering/empty include_params, top-level filter
    # defaults, perform_source_side_deduplication, snapshot_timeout_seconds,
    # source_id) so Day-2 updates to label_names, exclude_label_names, label_ids,
    # exclude_object_ids, leverage_csi_snapshot, non_snapshot_backup, and
    # cluster_scoped_resource_inclusion_policy apply cleanly.
    ignore_changes = [
      kubernetes_params[0].objects,
      kubernetes_params[0].include_params,
      kubernetes_params[0].exclude_params,
      kubernetes_params[0].perform_source_side_deduplication,
      kubernetes_params[0].snapshot_timeout_seconds,
      kubernetes_params[0].source_id,
    ]
  }
}

##############################################################################
# Cancel running backup jobs before protection group deletion
##############################################################################

# Cancels any active backup run on each protection group during destroy.
# Must depend on the protection group so Terraform destroys this resource first,
# running the cancel provisioner before the provider attempts to delete the group.
resource "terraform_data" "cancel_pg_runs" {
  for_each = local.stage_protection_groups ? { for pg in var.protection_groups : pg.name => pg } : {}

  input = {
    region              = local.brs_instance_region
    tenant              = var.brs_tenant_id
    brs_endpoint        = local.backup_recovery_instance_url
    protection_group_id = ibm_backup_recovery_protection_group.protection_group[each.key].id
    api_key             = sensitive(var.ibmcloud_api_key)
  }

  lifecycle {
    # Preserve pre-existing triggers_replace in state from older releases so
    # upgrading or rotating ibmcloud_api_key never forces replacement (which
    # would pause active protection groups during apply).
    ignore_changes = [triggers_replace]
  }

  provisioner "local-exec" {
    when        = destroy
    command     = "${path.module}/scripts/cancel_pg_runs.sh '${try(coalesce(try(self.input.region, null)), "")}' '${try(coalesce(try(self.input.tenant, null)), "")}' '${try(coalesce(try(self.input.protection_group_id, null)), "")}' '${try(coalesce(try(self.input.brs_endpoint, null)), "")}'"
    interpreter = ["/bin/bash", "-c"]
    environment = {
      IBMCLOUD_API_KEY = try(coalesce(try(self.input.api_key, null), try(self.triggers_replace.api_key, null)), "") # pragma: allowlist secret
    }
  }

  depends_on = [ibm_backup_recovery_protection_group.protection_group]
}

##############################################################################
# Tag cluster with BRS instance information
##############################################################################

# Adds BRS tags to identify which instance is protecting this cluster.
# Set add_cluster_tags = false to prevent tag drift when cluster tags are managed externally.
resource "ibm_resource_tag" "cluster_brs_tag" {
  count = local.stage_protection_groups && var.add_cluster_tags ? 1 : 0

  resource_id = local.cluster_crn
  tag_type    = "user"
  tags = compact([
    local.brs_instance_region != null ? "brs-region:${local.brs_instance_region}" : "",
    var.brs_instance_guid != null ? "brs-guid:${var.brs_instance_guid}" : "",
    try(split("::", ibm_backup_recovery_source_registration.source_registration[0].id)[1], "") != "" ? "brs-source-id:${split("::", ibm_backup_recovery_source_registration.source_registration[0].id)[1]}" : "",
  ])

  lifecycle {
    precondition {
      condition     = local.cluster_crn != null
      error_message = "cluster_crn must be provided when add_cluster_tags = true and cluster infrastructure prep is disabled (e.g. execution_stage = \"brs_management\" or \"custom\"), or set add_cluster_tags = false."
    }
  }
}

##############################################################################
# Auto-protect cleanup (local-exec provisioner for destroy)
##############################################################################

# When auto-protect is enabled for the registration, it creates a protection
# group that is not currently deletable via terraform. This resource uses a
# local-exec provisioner to call a script that deletes the protection group.
resource "terraform_data" "delete_auto_protect_pg" {
  count = (local.stage_brs_registration || local.stage_protection_groups) && var.enable_auto_protect && var.auto_protect_policy_name != null ? 1 : 0

  input = {
    region = local.brs_instance_region
    tenant = var.brs_tenant_id
    protection_group_id = try(coalesce(
      try(ibm_backup_recovery_source_registration.source_registration[0].auto_protection_group_id, null),
      try(ibm_backup_recovery_source_registration.source_registration[0].kubernetes_params[0].auto_protect_config[0].protection_group_id, null),
    ), "")
    brs_endpoint = local.backup_recovery_instance_url
    source_id = try(coalesce(
      try(tostring(ibm_backup_recovery_source_registration.source_registration[0].source_id), null),
      try(split("::", ibm_backup_recovery_source_registration.source_registration[0].id)[1], null),
    ), "")
    policy_id = try(coalesce(try(var.resolved_policy_ids[var.auto_protect_policy_name], null)), "")
    api_key   = sensitive(var.ibmcloud_api_key)
  }

  lifecycle {
    # Preserve pre-existing triggers_replace in state from older releases so
    # upgrading or rotating ibmcloud_api_key never forces replacement (which
    # would delete the live AutoProtectK8s protection group and its snapshots).
    ignore_changes = [triggers_replace]
  }

  provisioner "local-exec" {
    when        = destroy
    command     = "${path.module}/scripts/delete_auto_protect_pg.sh '${try(coalesce(try(self.input.region, null)), "")}' '${try(coalesce(try(self.input.tenant, null)), "")}' '${try(coalesce(try(self.input.protection_group_id, null)), "")}' '${try(coalesce(try(self.input.brs_endpoint, null)), "")}' '${try(coalesce(try(self.input.source_id, null)), "")}' '${try(coalesce(try(self.input.policy_id, null)), "")}'"
    interpreter = ["/bin/bash", "-c"]
    environment = {
      IBMCLOUD_API_KEY = try(coalesce(try(self.input.api_key, null), try(self.triggers_replace.api_key, null)), "") # pragma: allowlist secret
    }
  }
}


##############################################################################
# Locals — Recovery Helpers
##############################################################################

locals {
  # Convert full PG ID format (clusterid/::timestamp:id:id) to numeric format
  # (timestamp:id:id) — required by the protection_group_runs data source.
  # Example: "5n3kwor5cb/::8009179080677672:1753125047518:126734"
  #       -> "8009179080677672:1753125047518:126734"
  numeric_pg_ids = local.deploy_recovery ? {
    for pg_name, pg_resource in ibm_backup_recovery_protection_group.protection_group :
    pg_name => split("::", pg_resource.id)[1]
  } : {}

  # Map of protection group name to the latest successful snapshot ID.
  # Populated only after wait_for_backup_run confirms a completed run exists.
  # Checks CloudArchiveDirect object archival_info, object local_snapshot_info,
  # and run-level archival_info (matching ibm provider v2.12.0 schema).
  latest_snapshots = local.deploy_recovery ? {
    for pg_name, runs in data.ibm_backup_recovery_protection_group_runs.backup_runs :
    pg_name => try(
      compact(concat(
        flatten([
          for obj in coalesce(try(runs.runs[0].objects, null), []) : [
            for ai in coalesce(try(obj.archival_info, null), []) : [
              for tr in coalesce(try(ai.archival_target_results, null), []) :
              try(tr.snapshot_id, "")
              if contains(["Succeeded", "SucceededWithWarning", "kSuccess", "kWarning"], try(tr.status, "")) || try(tr.snapshot_id, "") != ""
            ]
          ]
        ]),
        flatten([
          for obj in coalesce(try(runs.runs[0].objects, null), []) : [
            for lsi in coalesce(try(obj.local_snapshot_info, null), []) : [
              for si in coalesce(try(lsi.snapshot_info, null), []) :
              try(si.snapshot_id, "")
            ]
          ]
        ]),
        flatten([
          for ai in coalesce(try(runs.runs[0].archival_info, null), []) : [
            for tr in coalesce(try(ai.archival_target_results, null), []) :
            try(tr.snapshot_id, "")
          ]
        ]),
      ))[0],
      null
    )
  } : {}

  # Target cluster for recovery operations.
  # For cross-cluster recovery the target must be pre-registered with the same BRS instance.
  target_cluster_id = var.recovery_mode == "cross-cluster" ? var.target_cluster_id : var.cluster_id
}

##############################################################################
# Immediate Backup Trigger for Recovery Mode
##############################################################################

# Small delay to ensure protection group is fully registered before triggering backup
resource "time_sleep" "wait_for_pg_registration" {
  count = local.stage_backup_and_recovery && local.stage_protection_groups && local.deploy_recovery && length(var.protection_groups) > 0 ? 1 : 0

  depends_on = [
    ibm_backup_recovery_protection_group.protection_group,
    terraform_data.wait_for_source_discovery
  ]

  create_duration = "90s" # Increased to 90s to match solution wrapper

  triggers = {
    protection_group_ids = join(",", [for pg in ibm_backup_recovery_protection_group.protection_group : pg.id])
  }
}

# Trigger an immediate on-demand backup run for each protection group in recovery mode,
# but only if BRS has not already started one automatically (which it does as soon as a
# protection group is registered against an active policy).
# Blindly firing a second kRegular run while a CloudArchiveDirect archival task is in
# progress causes: "CloudArchiveDirect job has an active archival task for primary target".
resource "terraform_data" "trigger_backup_run" {
  for_each = local.stage_backup_and_recovery && local.stage_protection_groups && local.deploy_recovery ? { for pg in var.protection_groups : pg.name => pg } : {}

  depends_on = [
    ibm_backup_recovery_protection_group.protection_group,
    terraform_data.wait_for_source_discovery,
    time_sleep.wait_for_pg_registration,
    terraform_data.install_dependencies
  ]

  input = {
    url                 = "https://${local.backup_recovery_instance_url}"
    tenant              = var.brs_tenant_id
    endpoint_type       = var.brs_endpoint_type
    instance_id         = var.brs_instance_guid
    protection_group_id = ibm_backup_recovery_protection_group.protection_group[each.key].id
    api_key             = sensitive(var.ibmcloud_api_key)
    binaries_path       = local.binaries_path
  }

  triggers_replace = {
    protection_group_id = ibm_backup_recovery_protection_group.protection_group[each.key].id
  }

  provisioner "local-exec" {
    command     = "${path.module}/scripts/trigger_backup_run.sh '${self.input.url}' '${self.input.tenant}' '${self.input.endpoint_type}' '${self.input.instance_id}' '${self.input.protection_group_id}'"
    interpreter = ["/bin/bash", "-c"]
    environment = {
      IBMCLOUD_API_KEY = self.input.api_key # pragma: allowlist secret
    }
  }
}

##############################################################################
# Active Backup Polling (Replaces Blind Wait)
##############################################################################

# Actively poll for backup completion instead of blind waiting
# This script checks backup status every 30 seconds until completion or timeout
resource "terraform_data" "wait_for_backup_run" {
  for_each = local.stage_backup_and_recovery && local.stage_protection_groups && local.deploy_recovery ? { for pg in var.protection_groups : pg.name => pg } : {}

  depends_on = [
    ibm_backup_recovery_protection_group.protection_group,
    terraform_data.wait_for_source_discovery,
    terraform_data.trigger_backup_run,
    terraform_data.install_dependencies
  ]

  input = {
    url                   = "https://${local.backup_recovery_instance_url}"
    tenant                = var.brs_tenant_id
    endpoint_type         = var.brs_endpoint_type
    instance_id           = var.brs_instance_guid
    protection_group_id   = ibm_backup_recovery_protection_group.protection_group[each.key].id
    api_key               = sensitive(var.ibmcloud_api_key)
    timeout_minutes       = var.backup_run_poll_timeout_minutes
    poll_interval_seconds = var.backup_run_poll_interval_seconds
    binaries_path         = local.binaries_path
  }

  triggers_replace = {
    protection_group_id   = ibm_backup_recovery_protection_group.protection_group[each.key].id
    timeout_minutes       = tostring(var.backup_run_poll_timeout_minutes)
    poll_interval_seconds = tostring(var.backup_run_poll_interval_seconds)
  }

  provisioner "local-exec" {
    command     = "${path.module}/scripts/wait_for_backup_run.sh '${self.input.url}' '${self.input.tenant}' '${self.input.endpoint_type}' '${self.input.instance_id}' '${self.input.protection_group_id}' '${self.input.timeout_minutes}' '${self.input.poll_interval_seconds}' '${self.input.binaries_path}'"
    interpreter = ["/bin/bash", "-c"]
    environment = {
      IBMCLOUD_API_KEY = self.input.api_key
    }
  }
}

##############################################################################
# Query Protection Group Runs (Snapshot Discovery)
##############################################################################

# Data source to discover completed backup snapshots after polling confirms they exist
data "ibm_backup_recovery_protection_group_runs" "backup_runs" {
  for_each = local.stage_backup_and_recovery && local.stage_protection_groups && local.deploy_recovery ? { for pg in var.protection_groups : pg.name => pg } : {}

  x_ibm_tenant_id        = var.brs_tenant_id
  protection_group_id    = local.numeric_pg_ids[each.key]
  endpoint_type          = var.brs_endpoint_type
  instance_id            = var.brs_instance_guid
  region                 = local.brs_instance_region
  service_name           = var.brs_service_type
  include_object_details = true
  archival_run_status    = ["Succeeded", "SucceededWithWarning"]

  depends_on = [
    terraform_data.wait_for_backup_run,
    ibm_backup_recovery_protection_group.protection_group
  ]
}

##############################################################################
# Restore the backups to Same or Different Cluster
##############################################################################

resource "ibm_backup_recovery" "recover_snapshot" {
  for_each = local.stage_backup_and_recovery && local.deploy_recovery ? { for recovery in var.recoveries : recovery.name => recovery } : {}

  x_ibm_tenant_id      = var.brs_tenant_id
  name                 = each.value.name
  snapshot_environment = each.value.snapshot_environment
  endpoint_type        = var.brs_endpoint_type
  instance_id          = var.brs_instance_guid
  region               = local.brs_instance_region
  service_name         = var.brs_service_type

  # Kubernetes-specific recovery parameters
  dynamic "kubernetes_params" {
    for_each = each.value.kubernetes_params != null ? [each.value.kubernetes_params] : []
    content {
      recovery_action = kubernetes_params.value.recovery_action

      # Objects to recover
      dynamic "objects" {
        for_each = kubernetes_params.value.objects
        content {
          snapshot_id           = objects.value.snapshot_id
          point_in_time_usecs   = objects.value.point_in_time_usecs
          protection_group_id   = objects.value.protection_group_id
          protection_group_name = objects.value.protection_group_name
          recover_from_standby  = objects.value.recover_from_standby
        }
      }

      # Optional namespace recovery parameters including 7.3.13 restore_hooks
      dynamic "recover_namespace_params" {
        for_each = kubernetes_params.value.recover_namespace_params != null ? [kubernetes_params.value.recover_namespace_params] : []
        content {
          target_environment = recover_namespace_params.value.target_environment

          dynamic "kubernetes_target_params" {
            for_each = recover_namespace_params.value.kubernetes_target_params != null ? [recover_namespace_params.value.kubernetes_target_params] : []
            content {
              recover_pvcs_only                = kubernetes_target_params.value.recover_pvcs_only
              skip_cluster_compatibility_check = kubernetes_target_params.value.skip_cluster_compatibility_check

              recovery_target_config {
                recover_to_new_source = kubernetes_target_params.value.recover_to_new_source

                dynamic "new_source_config" {
                  for_each = kubernetes_target_params.value.recover_to_new_source && kubernetes_target_params.value.new_source_id != null ? [kubernetes_target_params.value.new_source_id] : []
                  content {
                    source {
                      id = new_source_config.value
                    }
                  }
                }
              }

              dynamic "rename_recovered_namespaces_params" {
                for_each = kubernetes_target_params.value.rename_recovered_namespaces_params != null ? [kubernetes_target_params.value.rename_recovered_namespaces_params] : []
                content {
                  prefix = rename_recovered_namespaces_params.value.prefix
                  suffix = rename_recovered_namespaces_params.value.suffix
                }
              }

              dynamic "recover_cluster_scoped_resources" {
                for_each = kubernetes_target_params.value.recover_cluster_scoped_resources != null ? [kubernetes_target_params.value.recover_cluster_scoped_resources] : []
                content {
                  snapshot_id = recover_cluster_scoped_resources.value.snapshot_id

                  dynamic "included_cluster_scoped_resources" {
                    for_each = recover_cluster_scoped_resources.value.included_cluster_scoped_resources != null ? [recover_cluster_scoped_resources.value.included_cluster_scoped_resources] : []
                    content {
                      dynamic "selected_resources" {
                        for_each = included_cluster_scoped_resources.value.selected_resources != null ? included_cluster_scoped_resources.value.selected_resources : []
                        content {
                          api_group         = selected_resources.value.api_group
                          is_cluster_scoped = selected_resources.value.is_cluster_scoped
                          kind              = selected_resources.value.kind
                          name              = selected_resources.value.name
                          version           = selected_resources.value.version
                        }
                      }
                    }
                  }

                  dynamic "excluded_cluster_scoped_resources" {
                    for_each = recover_cluster_scoped_resources.value.excluded_cluster_scoped_resources != null ? [recover_cluster_scoped_resources.value.excluded_cluster_scoped_resources] : []
                    content {
                      dynamic "selected_resources" {
                        for_each = excluded_cluster_scoped_resources.value.selected_resources != null ? excluded_cluster_scoped_resources.value.selected_resources : []
                        content {
                          api_group         = selected_resources.value.api_group
                          is_cluster_scoped = selected_resources.value.is_cluster_scoped
                          kind              = selected_resources.value.kind
                          name              = selected_resources.value.name
                          version           = selected_resources.value.version
                        }
                      }
                    }
                  }
                }
              }

              dynamic "objects" {
                for_each = kubernetes_target_params.value.objects != null ? kubernetes_target_params.value.objects : []
                content {
                  snapshot_id          = objects.value.snapshot_id
                  point_in_time_usecs  = objects.value.point_in_time_usecs
                  protection_group_id  = objects.value.protection_group_id
                  recover_pvcs_only    = objects.value.recover_pvcs_only
                  unbind_pvcs          = objects.value.unbind_pvcs
                  use_instant_recovery = objects.value.use_instant_recovery

                  dynamic "restore_hooks" {
                    for_each = objects.value.restore_hooks != null ? objects.value.restore_hooks : []
                    content {
                      name                           = restore_hooks.value.name
                      post_hook_error_policy         = restore_hooks.value.post_hook_error_policy
                      pre_recovery_hook_timeout_secs = restore_hooks.value.pre_recovery_hook_timeout_secs

                      dynamic "label_selector" {
                        for_each = restore_hooks.value.label_selector
                        content {
                          key   = label_selector.value.key
                          value = label_selector.value.value
                        }
                      }

                      dynamic "pre_recovery_hooks" {
                        for_each = restore_hooks.value.pre_recovery_hooks != null ? restore_hooks.value.pre_recovery_hooks : []
                        content {
                          command         = pre_recovery_hooks.value.command
                          container_image = pre_recovery_hooks.value.container_image
                          container_name  = pre_recovery_hooks.value.container_name

                          dynamic "volume_mounts" {
                            for_each = pre_recovery_hooks.value.volume_mounts != null ? pre_recovery_hooks.value.volume_mounts : []
                            content {
                              name       = volume_mounts.value.name
                              mount_path = volume_mounts.value.mount_path
                            }
                          }
                        }
                      }

                      dynamic "post_recovery_hooks" {
                        for_each = restore_hooks.value.post_recovery_hooks != null ? restore_hooks.value.post_recovery_hooks : []
                        content {
                          command              = post_recovery_hooks.value.command
                          command_timeout_secs = post_recovery_hooks.value.command_timeout_secs
                          container_name       = post_recovery_hooks.value.container_name
                          wait_for_ready       = post_recovery_hooks.value.wait_for_ready
                          wait_timeout_secs    = post_recovery_hooks.value.wait_timeout_secs
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }

  depends_on = [
    terraform_data.wait_for_backup_run,
    data.ibm_backup_recovery_protection_group_runs.backup_runs,
    ibm_backup_recovery_protection_group.protection_group,
    ibm_backup_recovery_source_registration.source_registration
  ]

  lifecycle {
    # BRS recoveries are immutable audit records — the API rejects DELETE.
    # The provider's CustomizeDiff marks ALL fields immutable; any diff on any
    # attribute causes "cannot be updated. Field: <x>". ignore_changes = all
    # prevents post-creation diffs from reaching CustomizeDiff.
    # If terraform destroy fails on this resource, remove it from state:
    #   terraform state rm 'module.<mod>.ibm_backup_recovery.recover_snapshot["<name>"]'
    ignore_changes = all

    precondition {
      condition = (
        length([for v in values(local.latest_snapshots) : v if v != null && v != ""]) > 0 ||
        (
          length(coalesce(try(each.value.kubernetes_params.objects, null), [])) > 0 &&
          alltrue([
            for o in coalesce(try(each.value.kubernetes_params.objects, null), []) :
            try(trimspace(o.snapshot_id), "") != ""
          ])
        ) ||
        (
          length(coalesce(try(each.value.kubernetes_params.recover_namespace_params.kubernetes_target_params.objects, null), [])) > 0 &&
          alltrue([
            for o in coalesce(try(each.value.kubernetes_params.recover_namespace_params.kubernetes_target_params.objects, null), []) :
            try(trimspace(o.snapshot_id), "") != ""
          ])
        )
      )
      error_message = <<-EOT
        No backup snapshots found and no explicit snapshot_id was supplied on the recovery objects.
        Either:
        1. Provide explicit snapshot_id values in recoveries[*].kubernetes_params.objects (or recover_namespace_params.kubernetes_target_params.objects)
        2. Increase backup_run_poll_timeout_minutes and ensure protection groups have run at least one successful backup before recovery
      EOT
    }

    precondition {
      condition = (
        var.recovery_mode == "same-cluster" ||
        (var.recovery_mode == "cross-cluster" && var.target_cluster_id != null && var.target_cluster_resource_group_id != null)
      )
      error_message = "For cross-cluster recovery, both target_cluster_id and target_cluster_resource_group_id must be provided."
    }
  }

}

##############################################################################
# Destroy-Time Binary Installer (Leaf Resource — Runs First on Destroy)
##############################################################################

# Because Terraform destroys dependencies in reverse order of depends_on,
# placing this leaf resource downstream of all destroy-provisioner resources
# guarantees jq, kubectl, ibmcloud, br, and ks plugins are installed on fresh
# ephemeral runners BEFORE any destroy script runs.
resource "terraform_data" "install_destroy_dependencies" {
  count = var.install_required_binaries ? 1 : 0

  input = {
    binaries_path = local.binaries_path
  }

  provisioner "local-exec" {
    when        = destroy
    command     = "${path.module}/scripts/install-binaries.sh ${try(coalesce(try(self.input.binaries_path, null)), "/tmp")}"
    interpreter = ["/bin/bash", "-c"]
  }

  depends_on = [
    terraform_data.dsc_immutable_values,
    terraform_data.brs_source_deregistration_wait,
    terraform_data.wait_before_helm_destroy,
    terraform_data.cancel_pg_runs,
    terraform_data.delete_auto_protect_pg,
  ]
}
