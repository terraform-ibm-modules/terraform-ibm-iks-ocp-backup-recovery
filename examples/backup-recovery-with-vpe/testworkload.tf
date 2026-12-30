##############################################################################
# Multi-Namespace Test Workloads
#
# Creates three namespaces with distinct labels and multiple workloads inside
# each namespace so that BRS protection groups can exercise:
#   - app  (var.workload_namespace): advanced label-filtered backup (Asia/Kolkata,
#                                     include_params/exclude_params, included_resources)
#   - pvc  (<prefix>-pvc-ns):        PVC-only backup with include_pvcs
#   - excl (<prefix>-excl-ns):       full namespace backup with per-object exclude_params and excluded_resources
#
# All PVC names are prefixed with var.prefix to stay globally unique when
# multiple clusters share the same BRS instance.
#
# Ordering:
#   cluster kubeconfig available  ->  namespaces  ->  PVCs  ->  Deployments
#   workloads ready               ->  module.backup_recovery (depends_on)
##############################################################################

locals {
  workload_storage_class = "ibmc-vpc-block-metro-5iops-tier"

  workload_namespaces = {
    app = {
      name = var.workload_namespace
      labels = {
        "app.kubernetes.io/managed-by" = "terraform"
        "backup-enabled"               = "true"
        "backup-scope"                 = "app"
        "environment"                  = "production"
      }
    }
    pvc = {
      name = "${var.prefix}-pvc-ns"
      labels = {
        "app.kubernetes.io/managed-by" = "terraform"
        "backup-enabled"               = "true"
        "backup-scope"                 = "pvc-only"
        "tier"                         = "storage"
      }
    }
    excl = {
      name = "${var.prefix}-excl-ns"
      labels = {
        "app.kubernetes.io/managed-by" = "terraform"
        "backup-enabled"               = "true"
        "backup-scope"                 = "exclude-pvc"
        "tier"                         = "analytics"
      }
    }
  }

  workloads = {
    app-primary = {
      namespace_key = "app"
      name          = "app-primary"
      pvc_name      = "${var.prefix}-pvc-app-primary"
      labels = {
        "app"            = "app-primary"
        "backup-enabled" = "true"
        "environment"    = "production"
        "workload-role"  = "primary"
      }
    }
    app-web = {
      namespace_key = "app"
      name          = "app-web"
      pvc_name      = null
      labels = {
        "app"            = "app-web"
        "backup-enabled" = "true"
        "workload-role"  = "stateless"
      }
    }
    app-excluded = {
      namespace_key = "app"
      name          = "app-excluded"
      pvc_name      = null
      labels = {
        "app"            = "app-excluded"
        "backup-exclude" = "true"
        "workload-role"  = "scratch"
      }
    }
    db-main = {
      namespace_key = "pvc"
      name          = "db-main"
      pvc_name      = "${var.prefix}-pvc-db-main"
      labels = {
        "app"        = "db-main"
        "data-class" = "critical"
      }
    }
    db-scratch = {
      namespace_key = "pvc"
      name          = "db-scratch"
      pvc_name      = "${var.prefix}-pvc-db-scratch"
      labels = {
        "app"        = "db-scratch"
        "data-class" = "scratch"
      }
    }
    analytics-data = {
      namespace_key = "excl"
      name          = "analytics-data"
      pvc_name      = "${var.prefix}-pvc-analytics-data"
      labels = {
        "app"        = "analytics-data"
        "data-class" = "persistent"
      }
    }
    analytics-tmp = {
      namespace_key = "excl"
      name          = "analytics-tmp"
      pvc_name      = "${var.prefix}-pvc-analytics-tmp"
      labels = {
        "app"        = "analytics-tmp"
        "data-class" = "ephemeral"
      }
    }
  }

  pvc_workloads = {
    for k, v in local.workloads : k => v if v.pvc_name != null
  }
}

# ── Namespaces ──────────────────────────────────────────────────────────────

moved {
  from = kubernetes_namespace_v1.brs_testing
  to   = kubernetes_namespace_v1.test_namespaces["app"]
}

resource "kubernetes_namespace_v1" "test_namespaces" {
  for_each = local.workload_namespaces

  metadata {
    name   = each.value.name
    labels = each.value.labels
  }

  lifecycle {
    ignore_changes = [metadata[0].annotations]
  }

  depends_on = [time_sleep.wait_operators]
}

# ── Persistent Volume Claims (10 Gi VPC Block) ──────────────────────────────

resource "kubernetes_persistent_volume_claim_v1" "test_pvcs" {
  for_each = local.pvc_workloads

  metadata {
    name      = each.value.pvc_name
    namespace = kubernetes_namespace_v1.test_namespaces[each.value.namespace_key].metadata[0].name
    labels    = each.value.labels
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.workload_storage_class

    resources {
      requests = {
        storage = "10Gi"
      }
    }
  }

  # Required for WaitForFirstConsumer storage classes: the PVC binds when the
  # Deployment pod mounts it below.
  wait_until_bound = false
}

# ── Deployments (Stateful + Stateless) ──────────────────────────────────────

resource "kubernetes_deployment_v1" "test_workloads" {
  for_each = local.workloads

  #checkov:skip=CKV_K8S_8:Test workload - liveness probe not required
  #checkov:skip=CKV_K8S_9:Test workload - readiness probe not required
  #checkov:skip=CKV_K8S_28:Test workload - NET_RAW capability not dropped
  #checkov:skip=CKV_K8S_29:Test workload - security context not applied
  #checkov:skip=CKV_K8S_30:Test workload - container security context not applied
  #checkov:skip=CKV_K8S_14:Test workload - using latest tag for simplicity
  #checkov:skip=CKV_K8S_43:Test workload - image digest not used

  metadata {
    name      = each.value.name
    namespace = kubernetes_namespace_v1.test_namespaces[each.value.namespace_key].metadata[0].name
    labels    = each.value.labels
  }

  spec {
    replicas = 1

    strategy {
      type = each.value.pvc_name != null ? "Recreate" : "RollingUpdate"
    }

    selector {
      match_labels = {
        app = each.value.name
      }
    }

    template {
      metadata {
        labels = each.value.labels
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

        container {
          name    = "test-app"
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
            each.value.pvc_name != null ? <<-EOT
              if [ ! -f /data/testfile.dat ]; then
                echo "Generating 10MB test data...";
                dd if=/dev/urandom of=/data/testfile.dat bs=1M count=10 && sync;
                echo "Data generation complete. Calculating MD5 checksum...";
              else
                echo "Existing test data found — skipping generation.";
              fi
              md5sum /data/testfile.dat;
              echo "Pod is ready. Sleeping...";
              sleep infinity
            EOT
            : "echo 'Stateless pod is ready. Sleeping...'; sleep infinity"
          ]

          dynamic "volume_mount" {
            for_each = each.value.pvc_name != null ? [1] : []
            content {
              name       = "data-storage"
              mount_path = "/data"
            }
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

        dynamic "volume" {
          for_each = each.value.pvc_name != null ? [1] : []
          content {
            name = "data-storage"
            persistent_volume_claim {
              claim_name = kubernetes_persistent_volume_claim_v1.test_pvcs[each.key].metadata[0].name
            }
          }
        }
      }
    }
  }

  wait_for_rollout = true
}
