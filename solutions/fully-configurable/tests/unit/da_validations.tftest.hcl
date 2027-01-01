# Unit tests for solutions/fully-configurable DA input variable validations.
# Run with: (cd solutions/fully-configurable && terraform test -test-directory=tests/unit)

mock_provider "ibm" {
  mock_data "ibm_iam_auth_token" {
    defaults = {
      # Header.Payload.Sig where Payload decodes to {"account":{"bss":"0123456789abcdef"}}
      iam_access_token = "hdr.eyJhY2NvdW50Ijp7ImJzcyI6IjAwMDAwMDAwIn19.sig"
    }
  }

  mock_data "ibm_resource_instance" {
    defaults = {
      id   = "crn:v1:bluemix:public:backup-recovery:us-south:a/0123456789abcdef0123456789abcdef:11111111-2222-3333-4444-555555555555::"
      crn  = "crn:v1:bluemix:public:backup-recovery:us-south:a/0123456789abcdef0123456789abcdef:11111111-2222-3333-4444-555555555555::"
      guid = "11111111-2222-3333-4444-555555555555"
      extensions = {
        "tenant-id"         = "mocktenant"
        "endpoints.public"  = "11111111-2222-3333-4444-555555555555.us-south.backup-recovery.cloud.ibm.com"
        "endpoints.private" = "11111111-2222-3333-4444-555555555555.private.us-south.backup-recovery.cloud.ibm.com"
        "cluster-endpoint"  = "11111111-2222-3333-4444-555555555555.us-south.backup-recovery.cloud.ibm.com"
      }
    }
  }

  mock_data "ibm_backup_recovery_connectors_metadata" {
    defaults = {
      k8s_connector_info_list = [
        {
          k8s_platform_type = "kRoksVpc"
          helm_chart_oci_ref = [
            { tag = "7.3.13-mock" }
          ]
        }
      ]
    }
  }

  mock_data "ibm_backup_recovery_protection_policies" {
    defaults = {
      policies = [
        {
          id   = "mock-basic-policy-id"
          name = "Basic"
        }
      ]
    }
  }
}

mock_provider "ibm" {
  alias = "source_cluster"
  mock_data "ibm_iam_auth_token" {
    defaults = {
      iam_access_token = "hdr.eyJhY2NvdW50Ijp7ImJzcyI6IjAwMDAwMDAwIn19.sig"
    }
  }

  mock_data "ibm_container_vpc_cluster" {
    defaults = {
      id                           = "mock-cluster-id"
      crn                          = "crn:v1:bluemix:public:containers-kubernetes:us-south:a/0123456789abcdef0123456789abcdef:mock-cluster-id::"
      public_service_endpoint_url  = "https://c100.us-south.containers.cloud.ibm.com:30000"
      private_service_endpoint_url = "https://c100.private.us-south.containers.cloud.ibm.com:30000"
      private_service_endpoint     = true
      worker_pools = [
        {
          name = "default"
          zones = [
            {
              name = "us-south-1"
              subnets = [
                { id = "0717-mock-subnet-1" }
              ]
            }
          ]
        }
      ]
    }
  }

  mock_data "ibm_container_cluster" {
    defaults = {
      id                           = "mock-classic-cluster-id"
      crn                          = "crn:v1:bluemix:public:containers-kubernetes:us-south:a/0123456789abcdef0123456789abcdef:mock-classic-cluster-id::"
      public_service_endpoint_url  = "https://c101.us-south.containers.cloud.ibm.com:30000"
      private_service_endpoint_url = "https://c101.private.us-south.containers.cloud.ibm.com:30000"
      private_service_endpoint     = true
      worker_pools = [
        {
          name = "default"
          zones = [
            {
              name         = "dal10"
              private_vlan = "1111111"
              public_vlan  = "2222222"
            }
          ]
        }
      ]
    }
  }

  mock_data "ibm_container_vpc_worker_pool" {
    defaults = {
      vpc_id = "r006-mock-vpc"
      zones = [
        { name = "us-south-1", subnet_id = "0717-mock-subnet-1" }
      ]
    }
  }

  mock_data "ibm_is_subnet" {
    defaults = {
      id   = "0717-mock-subnet-1"
      name = "mock-subnet-1"
      zone = "us-south-1"
      vpc  = "r006-mock-vpc"
    }
  }

  mock_data "ibm_is_security_group" {
    defaults = {
      id = "r006-mock-sg"
    }
  }

  mock_data "ibm_container_cluster_config" {
    defaults = {
      config_file_path  = "/tmp/mock-kubeconfig.yml"
      host              = "https://c100.private.us-south.containers.cloud.ibm.com:30000"
      admin_certificate = "mock-cert"
      admin_key         = "mock-key"
      ca_certificate    = "mock-ca"
    }
  }
}

mock_provider "ibm" {
  alias = "target_cluster"

  mock_data "ibm_iam_auth_token" {
    defaults = {
      iam_access_token = "hdr.eyJhY2NvdW50Ijp7ImJzcyI6IjAwMDAwMDAwIn19.sig"
    }
  }

  mock_data "ibm_container_vpc_cluster" {
    defaults = {
      id                           = "mock-target-cluster-id"
      crn                          = "crn:v1:bluemix:public:containers-kubernetes:us-east:a/0123456789abcdef0123456789abcdef:mock-target-cluster-id::"
      public_service_endpoint_url  = "https://c200.us-east.containers.cloud.ibm.com:30000"
      private_service_endpoint_url = "https://c200.private.us-east.containers.cloud.ibm.com:30000"
      private_service_endpoint     = true
      worker_pools = [
        {
          name = "default"
          zones = [
            {
              name = "us-east-1"
              subnets = [
                { id = "0757-mock-target-subnet-1" }
              ]
            }
          ]
        }
      ]
    }
  }

  mock_data "ibm_container_vpc_worker_pool" {
    defaults = {
      vpc_id = "r014-mock-target-vpc"
      zones = [
        { name = "us-east-1", subnet_id = "0757-mock-target-subnet-1" }
      ]
    }
  }

  mock_data "ibm_is_subnet" {
    defaults = {
      id   = "0757-mock-target-subnet-1"
      name = "mock-target-subnet-1"
      zone = "us-east-1"
      vpc  = "r014-mock-target-vpc"
    }
  }

  mock_data "ibm_is_security_group" {
    defaults = {
      id = "r014-mock-target-sg"
    }
  }

  mock_data "ibm_container_cluster_config" {
    defaults = {
      config_file_path  = "/tmp/mock-target-kubeconfig.yml"
      host              = "https://c200.private.us-east.containers.cloud.ibm.com:30000"
      admin_certificate = "mock-target-cert"
      admin_key         = "mock-target-key"
      ca_certificate    = "mock-target-ca"
    }
  }
}

mock_provider "kubernetes" {}
mock_provider "kubernetes" {
  alias = "target"
}
mock_provider "helm" {}
mock_provider "helm" {
  alias = "target"
}
mock_provider "time" {}

variables {
  ibmcloud_api_key                 = "mock-api-key" # pragma: allowlist secret
  source_cluster_id                = "mock-cluster-id"
  source_cluster_resource_group_id = "mock-resource-group-id"
  source_brs_connection_name       = "mock-conn"
  source_connection_env_type       = "kRoksVpc"
  source_kube_type                 = "openshift"
  existing_brs_instance_crn        = "crn:v1:bluemix:public:backup-recovery:us-south:a/0123456789abcdef0123456789abcdef:11111111-2222-3333-4444-555555555555::"
  region                           = "us-south"
}

run "invalid_provider_visibility_fails" {
  command = plan

  variables {
    provider_visibility = "internal"
  }

  expect_failures = [var.provider_visibility]
}

run "invalid_deployment_mode_fails" {
  command = plan

  variables {
    deployment_mode = "invalid_mode"
  }

  expect_failures = [var.deployment_mode]
}

run "missing_brs_instance_name_and_region_without_existing_crn_fails" {
  command = plan

  variables {
    existing_brs_instance_crn = null
    brs_instance_name         = null
    region                    = null
  }

  expect_failures = [
    var.brs_instance_name,
    var.region,
  ]
}

run "policy_create_new_without_schedule_and_retention_fails" {
  command = plan

  variables {
    policies = [
      {
        name              = "incomplete-policy"
        create_new_policy = true
      }
    ]
  }

  expect_failures = [var.policies]
}

run "policy_invalid_retention_unit_fails" {
  command = plan

  variables {
    policies = [
      {
        name              = "bad-unit-policy"
        create_new_policy = true
        schedule = {
          unit         = "Days"
          day_schedule = { frequency = 1 }
        }
        retention = {
          duration = 5
          unit     = "Hours"
        }
      }
    ]
  }

  expect_failures = [var.policies]
}

run "policy_minute_frequency_below_7_fails" {
  command = plan

  variables {
    policies = [
      {
        name              = "too-frequent-policy"
        create_new_policy = true
        schedule = {
          unit            = "Minutes"
          minute_schedule = { frequency = 5 }
        }
        retention = {
          duration = 2
          unit     = "Days"
        }
      }
    ]
  }

  expect_failures = [var.policies]
}

run "policy_invalid_data_lock_mode_fails" {
  command = plan

  variables {
    policies = [
      {
        name              = "bad-worm-policy"
        create_new_policy = true
        schedule = {
          unit         = "Days"
          day_schedule = { frequency = 1 }
        }
        retention = {
          duration = 7
          unit     = "Days"
          data_lock_config = {
            mode     = "Strict"
            unit     = "Days"
            duration = 7
          }
        }
      }
    ]
  }

  expect_failures = [var.policies]
}

run "policy_invalid_blackout_weekday_fails" {
  command = plan

  variables {
    policies = [
      {
        name              = "bad-blackout-policy"
        create_new_policy = true
        schedule = {
          unit         = "Days"
          day_schedule = { frequency = 1 }
        }
        retention = {
          duration = 7
          unit     = "Days"
        }
        blackout_window = [
          {
            day        = "Mon"
            start_time = { hour = 1, minute = 0 }
            end_time   = { hour = 2, minute = 0 }
          }
        ]
      }
    ]
  }

  expect_failures = [var.policies]
}

run "policy_invalid_run_timeout_backup_type_fails" {
  command = plan

  variables {
    policies = [
      {
        name              = "bad-timeout-policy"
        create_new_policy = true
        schedule = {
          unit         = "Days"
          day_schedule = { frequency = 1 }
        }
        retention = {
          duration = 7
          unit     = "Days"
        }
        run_timeouts = [
          {
            timeout_mins = 60
            backup_type  = "kInvalidType"
          }
        ]
      }
    ]
  }

  expect_failures = [var.policies]
}

run "policy_mismatched_tiering_cloud_platform_fails" {
  command = plan

  variables {
    policies = [
      {
        name              = "bad-tiering-policy"
        create_new_policy = true
        schedule = {
          unit         = "Days"
          day_schedule = { frequency = 1 }
        }
        retention = {
          duration = 7
          unit     = "Days"
        }
        primary_backup_target_details = {
          target_id = 123
          tier_settings = [
            {
              cloud_platform = "AWS"
              azure_tiering = {
                tiers = [
                  { tier_type = "kAzureTierCool", move_after = 30, move_after_unit = "Days" }
                ]
              }
            }
          ]
        }
      }
    ]
  }

  expect_failures = [var.policies]
}

run "full_recovery_with_multiple_pgs_requires_recovery_pg_name" {
  command = plan

  variables {
    deployment_mode                = "full_backup_recovery"
    recovery_protection_group_name = null
    protection_groups = [
      { name = "pg-1", policy_name = "Basic" },
      { name = "pg-2", policy_name = "Basic" },
    ]
  }

  expect_failures = [var.recovery_protection_group_name]
}

run "cross_cluster_recovery_requires_target_cluster_inputs" {
  command = plan

  variables {
    deployment_mode                  = "full_backup_recovery"
    recovery_type                    = "cross-cluster"
    target_cluster_id                = null
    target_cluster_resource_group_id = null
  }

  expect_failures = [
    var.target_cluster_id,
    var.target_cluster_resource_group_id,
  ]
}

run "connected_component_requires_target_cluster_inputs" {
  command = plan

  variables {
    deployment_mode                  = "connected_component"
    target_cluster_id                = null
    target_cluster_resource_group_id = null
  }

  expect_failures = [
    var.target_cluster_id,
    var.target_cluster_resource_group_id,
  ]
}

run "backup_only_with_cross_cluster_recovery_type_does_not_require_target" {
  command = plan

  variables {
    deployment_mode                  = "backup_only"
    recovery_type                    = "cross-cluster"
    target_cluster_id                = null
    target_cluster_resource_group_id = null
  }

  assert {
    condition     = local.deploy_target_cluster == false
    error_message = "Expected backup_only mode not to require target_cluster_id even if recovery_type is cross-cluster."
  }
}

run "invalid_recovery_wait_and_poll_bounds_fail" {
  command = plan

  variables {
    recovery_wait_timeout_minutes  = 180
    recovery_poll_interval_seconds = 5
  }

  expect_failures = [
    var.recovery_wait_timeout_minutes,
    var.recovery_poll_interval_seconds,
  ]
}

run "invalid_target_kube_type_fails" {
  command = plan

  variables {
    target_kube_type = "rancher"
  }

  expect_failures = [var.target_kube_type]
}

run "connected_component_mode_deploys_target_without_recovery" {
  command = plan

  override_module {
    target = module.target_cluster_registration
    outputs = {
      source_registration_id = "mock-target-reg-id"
      connection_id          = "mock-target-conn-id"
    }
  }

  variables {
    deployment_mode                  = "connected_component"
    target_cluster_id                = "mock-target-cluster-id"
    target_cluster_resource_group_id = "mock-resource-group-id"
    target_brs_connection_name       = "mock-target-conn"
    target_cluster_region            = "us-east"
  }

  assert {
    condition     = length(module.brs_target_connection) == 1
    error_message = "Expected target BRS connection in connected_component mode."
  }

  assert {
    condition     = length(module.target_cluster_prep) == 1 && length(module.target_cluster_registration) == 1
    error_message = "Expected target cluster prep and registration modules in connected_component mode."
  }

  assert {
    condition     = length(terraform_data.wait_for_backup) == 0 && length(terraform_data.recovery_trigger) == 0
    error_message = "Backup polling and recovery trigger must not be created in connected_component mode."
  }

  assert {
    condition     = length(ibm_backup_recovery_protection_source_refresh.post_recovery_refresh) == 0
    error_message = "Post-recovery refresh must not be created in connected_component mode."
  }

  assert {
    condition     = local.deploy_target_cluster == true && output.target_cluster_registration_id == "mock-target-reg-id" && output.target_cluster_connection_id == "mock-target-conn-id"
    error_message = "Expected target_cluster_registration_id and target_cluster_connection_id outputs to be populated in connected_component mode."
  }
}

run "full_recovery_with_multiple_pgs_selects_explicit_pg_name" {
  command = plan

  variables {
    deployment_mode                = "full_backup_recovery"
    recovery_type                  = "same-cluster"
    enable_auto_protect            = false
    recovery_protection_group_name = "pg-secondary"
    protection_groups = [
      { name = "pg-primary", policy_name = "Basic" },
      { name = "pg-secondary", policy_name = "Basic" },
    ]
  }

  assert {
    condition     = output.recovery_protection_group_name == "pg-secondary"
    error_message = "Expected recovery_protection_group_name output to select pg-secondary."
  }

  assert {
    condition     = output.recovery_type == "same-cluster"
    error_message = "Expected recovery_type output to be same-cluster."
  }
}

run "heterogeneous_roks_to_iks_cross_cluster_recovery" {
  command = plan

  variables {
    deployment_mode                  = "full_backup_recovery"
    recovery_type                    = "cross-cluster"
    source_kube_type                 = "openshift"
    source_connection_env_type       = "kRoksVpc"
    target_kube_type                 = "kubernetes"
    target_connection_env_type       = "kIksVpc"
    target_cluster_id                = "mock-target-cluster-id"
    target_cluster_resource_group_id = "mock-resource-group-id"
    target_brs_connection_name       = "mock-iks-target-conn"
    target_cluster_region            = "us-east"
  }

  assert {
    condition     = output.recovery_type == "cross-cluster" && local.is_vpc == true && local.target_is_vpc == true
    error_message = "Expected recovery_type output to be cross-cluster with VPC source and target."
  }

  assert {
    condition = (
      length(module.target_cluster_prep) == 1 &&
      length(module.target_cluster_registration) == 1 &&
      module.source_cluster_prep.dsc_storage_class == "ibmc-vpc-block-metro-5iops-tier" &&
      module.target_cluster_prep[0].dsc_storage_class == "ibmc-vpc-block-metro-5iops-tier" &&
      length(terraform_data.recovery_trigger) == 1 &&
      terraform_data.recovery_trigger[0].input.recovery_type == "cross-cluster"
    )
    error_message = "Expected target IKS prep/registration modules, VPC metro storage classes, and cross-cluster recovery_trigger for ROKS->IKS recovery."
  }
}

run "heterogeneous_iks_to_roks_cross_cluster_recovery" {
  command = plan

  variables {
    deployment_mode                  = "full_backup_recovery"
    recovery_type                    = "cross-cluster"
    source_kube_type                 = "kubernetes"
    source_connection_env_type       = "kIksVpc"
    target_kube_type                 = "openshift"
    target_connection_env_type       = "kRoksVpc"
    target_cluster_id                = "mock-target-cluster-id"
    target_cluster_resource_group_id = "mock-resource-group-id"
    target_brs_connection_name       = "mock-roks-target-conn"
    target_cluster_region            = "us-east"
  }

  assert {
    condition     = output.recovery_type == "cross-cluster" && local.is_vpc == true && local.target_is_vpc == true
    error_message = "Expected recovery_type output to be cross-cluster with VPC source and target."
  }

  assert {
    condition = (
      length(module.target_cluster_prep) == 1 &&
      length(module.target_cluster_registration) == 1 &&
      module.source_cluster_prep.dsc_storage_class == "ibmc-vpc-block-metro-5iops-tier" &&
      module.target_cluster_prep[0].dsc_storage_class == "ibmc-vpc-block-metro-5iops-tier" &&
      length(terraform_data.recovery_trigger) == 1 &&
      terraform_data.recovery_trigger[0].input.recovery_type == "cross-cluster"
    )
    error_message = "Expected target ROKS prep/registration modules, VPC metro storage classes, and cross-cluster recovery_trigger for IKS->ROKS recovery."
  }
}

run "advanced_protection_policies_worm_extended_blackout_timeouts" {
  command = plan

  variables {
    policies = [
      {
        name              = "adv-worm-policy"
        create_new_policy = true
        schedule = {
          unit          = "Weeks"
          week_schedule = { day_of_week = ["Monday", "Thursday"] }
        }
        retention = {
          duration = 7
          unit     = "Days"
          data_lock_config = {
            mode     = "Administrative"
            unit     = "Days"
            duration = 1
          }
        }
        extended_retention = [
          {
            schedule = {
              unit      = "Weeks"
              frequency = 1
            }
            retention = {
              duration = 14
              unit     = "Days"
              data_lock_config = {
                mode     = "Administrative"
                unit     = "Days"
                duration = 1
              }
            }
            run_type = "Regular"
          }
        ]
        blackout_window = [
          {
            day        = "Sunday"
            start_time = { hour = 2, minute = 0, time_zone = "UTC" }
            end_time   = { hour = 4, minute = 0, time_zone = "UTC" }
          }
        ]
        run_timeouts = [
          {
            timeout_mins = 120
            backup_type  = "kRegular"
          }
        ]
      },
      {
        name              = "monthly-compliance-policy"
        create_new_policy = true
        schedule = {
          unit           = "Months"
          month_schedule = { day_of_month = 1 }
        }
        retention = {
          duration = 30
          unit     = "Days"
          data_lock_config = {
            mode     = "Compliance"
            unit     = "Days"
            duration = 7
          }
        }
      },
      {
        name              = "Basic"
        create_new_policy = false
      }
    ]
  }

  assert {
    condition     = length(var.policies) == 3 && contains(keys(module.brs_instance.resolved_policy_ids), "adv-worm-policy") && contains(keys(module.brs_instance.resolved_policy_ids), "monthly-compliance-policy") && contains(keys(module.brs_instance.resolved_policy_ids), "Basic")
    error_message = "Expected all 3 advanced and existing policy definitions to pass validation and wire into module.brs_instance.resolved_policy_ids."
  }

  assert {
    condition     = var.policies[0].retention.data_lock_config.mode == "Administrative" && length(var.policies[0].extended_retention) == 1 && length(var.policies[0].blackout_window) == 1 && length(var.policies[0].run_timeouts) == 1
    error_message = "Expected WORM DataLock, extended_retention, blackout_window, and run_timeouts to be accepted."
  }

  assert {
    condition     = var.policies[1].retention.data_lock_config.mode == "Compliance" && var.policies[2].create_new_policy == false
    error_message = "Expected Compliance WORM policy and existing Basic policy lookup to be accepted."
  }
}

run "create_new_brs_instance_without_existing_crn" {
  command = plan

  variables {
    existing_brs_instance_crn = null
    create_new_brs_instance   = true
    brs_instance_name         = "mock-new-brs-instance"
    region                    = "us-south"
    resource_tags             = ["env:test", "cov:18"]
  }

  assert {
    condition     = length(module.existing_brs_crn_parser) == 0
    error_message = "Expected existing_brs_crn_parser to be skipped when provisioning a new BRS instance."
  }

  assert {
    condition     = local.region == "us-south"
    error_message = "Expected local.region to fall back to var.region when existing_brs_instance_crn is null."
  }

  assert {
    condition     = local.is_new_brs_instance == true
    error_message = "Expected local.is_new_brs_instance to be true when create_new_brs_instance is true."
  }
}

run "inferred_new_brs_instance_when_crn_null" {
  command = plan

  variables {
    existing_brs_instance_crn = null
    create_new_brs_instance   = null
    brs_instance_name         = "mock-inferred-brs"
    region                    = "us-south"
  }

  assert {
    condition     = local.is_new_brs_instance == true
    error_message = "Expected local.is_new_brs_instance to infer true when both create_new_brs_instance and existing_brs_instance_crn are null."
  }

  assert {
    condition     = length(module.existing_brs_crn_parser) == 0
    error_message = "Expected existing_brs_crn_parser to be skipped for inferred new BRS instance creation."
  }
}

run "cross_region_brs_multi_region_clusters_and_toggles" {
  command = plan

  variables {
    deployment_mode                       = "connected_component"
    existing_brs_instance_crn             = "crn:v1:bluemix:public:backup-recovery:us-south:a/0123456789abcdef0123456789abcdef:11111111-2222-3333-4444-555555555555::"
    region                                = "us-south"
    source_cluster_region                 = "eu-de"
    target_cluster_region                 = "us-east"
    target_cluster_id                     = "mock-target-cluster-id"
    target_cluster_resource_group_id      = "mock-resource-group-id"
    target_brs_connection_name            = "mock-target-xreg-conn"
    manage_vpc_block_csi_addon            = false
    create_source_cluster_brs_vpe_gateway = false
    create_target_cluster_brs_vpe_gateway = true
  }

  assert {
    condition     = local.region == "us-south" && local.source_cluster_region_resolved == "eu-de" && local.target_cluster_region_resolved == "us-east"
    error_message = "Expected BRS, source cluster, and target cluster regions to resolve independently."
  }

  assert {
    condition     = length(ibm_container_addons.source_vpc_block_csi_addon) == 0
    error_message = "Expected VPC Block CSI addon management to be skipped when manage_vpc_block_csi_addon = false."
  }

  assert {
    condition     = length(terraform_data.brs_vpe) == 0
    error_message = "Expected source VPE gateway to be skipped when create_source_cluster_brs_vpe_gateway = false."
  }

  assert {
    condition     = length(terraform_data.target_brs_vpe) == 1 && terraform_data.target_brs_vpe[0].triggers_replace.region == "us-east"
    error_message = "Expected target VPE gateway to be created targeting target_cluster_region (us-east)."
  }
}

run "classic_to_vpc_cross_cluster_storage_class_mapping" {
  command = plan

  variables {
    deployment_mode                       = "full_backup_recovery"
    recovery_type                         = "cross-cluster"
    source_cluster_id                     = "mock-classic-cluster-id"
    source_kube_type                      = "kubernetes"
    source_connection_env_type            = "kIksClassic"
    target_kube_type                      = "kubernetes"
    target_connection_env_type            = "kIksVpc"
    target_cluster_id                     = "mock-target-cluster-id"
    target_cluster_resource_group_id      = "mock-resource-group-id"
    target_brs_connection_name            = "mock-vpc-target-conn"
    target_cluster_region                 = "us-east"
    create_source_cluster_brs_vpe_gateway = true
    create_target_cluster_brs_vpe_gateway = true
  }

  assert {
    condition     = local.is_classic == true && local.is_vpc == false && local.target_is_vpc == true
    error_message = "Expected Classic source and VPC target environment detection."
  }

  assert {
    condition     = length(data.ibm_container_cluster.classic_cluster) == 1 && length(data.ibm_container_vpc_cluster.vpc_cluster) == 0 && length(ibm_container_addons.source_vpc_block_csi_addon) == 0
    error_message = "Expected classic_cluster lookup and skipped VPC Block CSI addon management for Classic source."
  }

  assert {
    condition     = length(terraform_data.brs_vpe) == 0 && length(terraform_data.target_brs_vpe) == 1
    error_message = "Expected source VPE to be skipped on Classic source while target VPE is created on VPC target."
  }

  assert {
    condition     = var.recovery_storage_class_mapping["ibmc-block-silver"] == "ibmc-vpc-block-metro-5iops-tier" && length(terraform_data.recovery_trigger) == 1 && strcontains(terraform_data.recovery_trigger[0].input.storage_class_mapping_json, "ibmc-vpc-block-metro-5iops-tier")
    error_message = "Expected Classic->VPC recovery_storage_class_mapping to encode ibmc-block-silver -> ibmc-vpc-block-metro-5iops-tier into recovery_trigger."
  }
}

run "kms_encrypted_storage_class_mapping" {
  command = plan

  variables {
    deployment_mode                  = "full_backup_recovery"
    recovery_type                    = "cross-cluster"
    target_cluster_id                = "mock-target-cluster-id"
    target_cluster_resource_group_id = "mock-resource-group-id"
    target_brs_connection_name       = "mock-kms-target-conn"
    target_cluster_region            = "us-east"
    recovery_storage_class_mapping = {
      "kms-block-src" = "kms-block-tgt"
    }
  }

  assert {
    condition     = length(terraform_data.recovery_trigger) == 1 && strcontains(terraform_data.recovery_trigger[0].input.storage_class_mapping_json, "kms-block-src") && strcontains(terraform_data.recovery_trigger[0].input.storage_class_mapping_json, "kms-block-tgt")
    error_message = "Expected custom KMS StorageClass mapping (kms-block-src -> kms-block-tgt) to be encoded into recovery_trigger."
  }
}

run "invalid_upgrade_mode_fails" {
  command = plan

  variables {
    upgrade_mode = "kInvalidMode"
  }

  expect_failures = [var.upgrade_mode]
}

run "upgrade_mode_with_registration_images_fails" {
  command = plan

  variables {
    upgrade_mode = "kAlwaysAllow"
    registration_images = {
      data_mover = "icr.io/ext/brs/cohesity-datamover:7.3.13"
    }
  }

  expect_failures = [var.upgrade_mode]
}

run "invalid_cluster_scoped_policy_fails" {
  command = plan

  variables {
    enable_auto_protect = false
    protection_groups = [
      {
        name                                     = "bad-policy-pg"
        policy_name                              = "Basic"
        cluster_scoped_resource_inclusion_policy = "kNotValid"
      }
    ]
  }

  expect_failures = [var.protection_groups]
}

run "v212_label_names_cluster_scoped_and_upgrade_mode" {
  command = plan

  variables {
    enable_auto_protect                  = false
    upgrade_mode                         = "kAlwaysAsk"
    approve_kubernetes_component_upgrade = true
    protection_groups = [
      {
        name                                     = "v212-pg"
        policy_name                              = "Basic"
        cluster_scoped_resource_inclusion_policy = "kDependentOnly"
        label_names                              = [["kubernetes.io/metadata.name:default"]]
        exclude_label_names                      = [["backup-skip:true"]]
      }
    ]
  }

  assert {
    condition = (
      contains(keys(module.protect_cluster.protection_group_ids), "v212-pg") &&
      contains(keys(output.protection_group_ids), "v212-pg") &&
      length(module.protect_cluster.protection_group_ids) == 1
    )
    error_message = "Expected DA to wire label_names protection group 'v212-pg' into module.protect_cluster and expose it via output.protection_group_ids."
  }
}

run "policy_worm_extended_retention_without_data_lock_fails" {
  command = plan

  variables {
    policies = [
      {
        name              = "invalid-worm-ext-policy"
        create_new_policy = true
        schedule = {
          unit         = "Days"
          day_schedule = { frequency = 1 }
        }
        retention = {
          duration = 7
          unit     = "Days"
          data_lock_config = {
            mode     = "Administrative"
            unit     = "Days"
            duration = 1
          }
        }
        extended_retention = [
          {
            schedule = {
              unit      = "Weeks"
              frequency = 1
            }
            retention = {
              duration = 14
              unit     = "Days"
            }
            run_type = "Regular"
          }
        ]
      }
    ]
  }

  expect_failures = [var.policies]
}

run "vpc_block_csi_addon_manage_all_addons_false" {
  command = plan

  variables {
    manage_vpc_block_csi_addon   = true
    vpc_block_csi_driver_version = "5.2"
  }

  assert {
    condition     = length(ibm_container_addons.source_vpc_block_csi_addon) == 1
    error_message = "Expected ibm_container_addons.source_vpc_block_csi_addon to be created for VPC cluster when manage_vpc_block_csi_addon = true."
  }

  assert {
    condition     = ibm_container_addons.source_vpc_block_csi_addon[0].manage_all_addons == false
    error_message = "Expected manage_all_addons = false so unrelated addons (e.g. ODF, vpc-file-csi-driver) and their parameters_json are preserved."
  }

  assert {
    condition     = length(ibm_container_addons.source_vpc_block_csi_addon[0].addons) == 1 && one(ibm_container_addons.source_vpc_block_csi_addon[0].addons).name == "vpc-block-csi-driver"
    error_message = "Expected only vpc-block-csi-driver to be declared in source_vpc_block_csi_addon."
  }
}

run "iks_source_with_vpc_file_dsc_storage_class_cov34" {
  command = plan

  variables {
    source_kube_type           = "kubernetes"
    source_connection_env_type = "kIksVpc"
    source_dsc_storage_class   = "ibmc-vpc-file-regional-max-bandwidth-sds-uid1000"
  }

  assert {
    condition     = local.is_vpc == true && local.is_classic == false
    error_message = "Expected IKS VPC source cluster to resolve local.is_vpc = true and local.is_classic = false."
  }

  assert {
    condition     = module.source_cluster_prep.dsc_storage_class == "ibmc-vpc-file-regional-max-bandwidth-sds-uid1000"
    error_message = "Expected source_dsc_storage_class to wire VPC File StorageClass through module.source_cluster_prep.dsc_storage_class."
  }

  assert {
    condition     = length(ibm_container_addons.source_vpc_block_csi_addon) == 1 && ibm_container_addons.source_vpc_block_csi_addon[0].manage_all_addons == false
    error_message = "Expected source_vpc_block_csi_addon to preserve vpc-file-csi-driver via manage_all_addons = false."
  }
}

run "full_backup_recovery_explicit_namespace_pg_snapshot_lookup" {
  command = plan

  variables {
    deployment_mode     = "full_backup_recovery"
    recovery_type       = "same-cluster"
    enable_auto_protect = false
    protection_groups = [
      {
        name        = "explicit-ns-pg"
        policy_name = "Basic"
        objects     = [{ name = "my-app-ns" }]
      }
    ]
  }

  assert {
    condition     = local.recovery_pg_first_object_name == "my-app-ns"
    error_message = "Expected local.recovery_pg_first_object_name to resolve to the explicit namespace object name."
  }

  assert {
    condition     = length(data.ibm_backup_recovery_object_snapshots.latest) == 1 && data.ibm_backup_recovery_object_snapshots.latest[0].endpoint_type == var.brs_endpoint_type && data.ibm_backup_recovery_object_snapshots.latest[0].service_name == var.brs_service_type
    error_message = "Expected data.ibm_backup_recovery_object_snapshots.latest to propagate brs_endpoint_type and brs_service_type."
  }
}

run "full_backup_recovery_auto_protect_uses_backup_run_result" {
  command = plan

  variables {
    deployment_mode     = "full_backup_recovery"
    recovery_type       = "same-cluster"
    enable_auto_protect = true
    protection_groups   = []
  }

  assert {
    condition     = local.has_explicit_snapshot_object == false
    error_message = "Expected local.has_explicit_snapshot_object to be false when Auto-Protect has no explicit protection_groups."
  }

  assert {
    condition     = length(data.ibm_backup_recovery_object_snapshots.latest) == 0
    error_message = "Expected data.ibm_backup_recovery_object_snapshots.latest to be skipped for Auto-Protect full_backup_recovery."
  }

  assert {
    condition     = length(terraform_data.backup_run_result) == 1
    error_message = "Expected terraform_data.backup_run_result to be planned for Auto-Protect full_backup_recovery."
  }

  assert {
    condition     = length(keys(terraform_data.wait_for_backup[0].triggers_replace)) == 1 && contains(keys(terraform_data.wait_for_backup[0].triggers_replace), "protection_group_id")
    error_message = "Expected wait_for_backup.triggers_replace to keep the single protection_group_id key so upgrading explicit-PG workspaces do not replace wait_for_backup."
  }
}

run "connected_component_with_empty_policies_allows_default_auto_protect" {
  command = plan

  variables {
    deployment_mode                  = "connected_component"
    enable_auto_protect              = true
    policies                         = []
    target_cluster_id                = "mock-target-cluster-id"
    target_cluster_resource_group_id = "mock-resource-group-id"
    target_brs_connection_name       = "mock-cc-target-conn"
  }

  assert {
    condition = (
      local.deploy_target_cluster == true &&
      length(module.target_cluster_prep) == 1 &&
      length(module.target_cluster_registration) == 1 &&
      length(module.protect_cluster.protection_group_ids) == 0 &&
      length(terraform_data.wait_for_backup) == 0 &&
      length(terraform_data.recovery_trigger) == 0
    )
    error_message = "Expected connected_component mode with policies = [] to deploy target cluster without protection groups or recovery resources."
  }
}

run "connected_component_with_null_policies_does_not_crash" {
  command = plan

  variables {
    deployment_mode                  = "connected_component"
    enable_auto_protect              = true
    policies                         = null
    target_cluster_id                = "mock-target-cluster-id"
    target_cluster_resource_group_id = "mock-resource-group-id"
    target_brs_connection_name       = "mock-cc-target-conn"
  }

  assert {
    condition = (
      local.deploy_target_cluster == true &&
      length(module.target_cluster_prep) == 1 &&
      length(module.target_cluster_registration) == 1 &&
      length(module.protect_cluster.protection_group_ids) == 0 &&
      length(terraform_data.wait_for_backup) == 0 &&
      length(terraform_data.recovery_trigger) == 0
    )
    error_message = "Expected connected_component mode with policies = null to pass validation without crashing and suppress protection groups/recovery."
  }
}

run "default_endpoint_type_selects_public_when_available" {
  command = plan

  assert {
    condition = (
      var.source_cluster_config_endpoint_type == "default" &&
      var.target_cluster_config_endpoint_type == "default" &&
      local.source_cluster_endpoint == "https://c100.us-south.containers.cloud.ibm.com:30000" &&
      local.source_cluster_registration_endpoint == "https://c100.private.us-south.containers.cloud.ibm.com:30000"
    )
    error_message = "Expected DA default endpoint type to resolve public endpoint for kubectl and private endpoint for BRS registration."
  }
}

run "cross_cluster_default_endpoint_decouples_registration_from_kubectl" {
  command = plan

  variables {
    deployment_mode                  = "full_backup_recovery"
    recovery_type                    = "cross-cluster"
    target_cluster_id                = "mock-target-cluster-id"
    target_cluster_resource_group_id = "mock-resource-group-id"
  }

  assert {
    condition = (
      local.source_cluster_endpoint == "https://c100.us-south.containers.cloud.ibm.com:30000" &&
      local.source_cluster_registration_endpoint == "https://c100.private.us-south.containers.cloud.ibm.com:30000" &&
      local.target_cluster_endpoint == "https://c200.us-east.containers.cloud.ibm.com:30000" &&
      local.target_cluster_registration_endpoint == "https://c200.private.us-east.containers.cloud.ibm.com:30000"
    )
    error_message = "Expected cross-cluster DA default mode to use public endpoints for kubectl and private endpoints for BRS registration on both source and target."
  }
}

run "registration_endpoint_falls_back_to_public_when_private_disabled" {
  command = plan

  override_data {
    target = data.ibm_container_vpc_cluster.vpc_cluster
    values = {
      id                           = "mock-cluster-id"
      crn                          = "crn:v1:bluemix:public:containers-kubernetes:us-south:a/0123456789abcdef0123456789abcdef:mock-cluster-id::"
      public_service_endpoint_url  = "https://c100.us-south.containers.cloud.ibm.com:30000"
      private_service_endpoint_url = ""
      private_service_endpoint     = false
      worker_pools = [
        {
          name = "default"
          zones = [
            {
              name = "us-south-1"
              subnets = [
                { id = "0717-mock-subnet-1" }
              ]
            }
          ]
        }
      ]
    }
  }

  assert {
    condition     = local.source_cluster_registration_endpoint == "https://c100.us-south.containers.cloud.ibm.com:30000"
    error_message = "Expected source_cluster_registration_endpoint to fall back to public_service_endpoint_url when private_service_endpoint is disabled."
  }
}

run "default_endpoint_type_falls_back_to_private_on_private_only_cluster" {
  command = plan

  override_data {
    target = data.ibm_container_vpc_cluster.vpc_cluster
    values = {
      id                           = "mock-cluster-id"
      crn                          = "crn:v1:bluemix:public:containers-kubernetes:us-south:a/0123456789abcdef0123456789abcdef:mock-cluster-id::"
      public_service_endpoint_url  = ""
      private_service_endpoint_url = "https://c100.private.us-south.containers.cloud.ibm.com:30000"
      private_service_endpoint     = true
      worker_pools = [
        {
          name = "default"
          zones = [
            {
              name = "us-south-1"
              subnets = [
                { id = "0717-mock-subnet-1" }
              ]
            }
          ]
        }
      ]
    }
  }

  assert {
    condition     = local.source_cluster_endpoint == "https://c100.private.us-south.containers.cloud.ibm.com:30000"
    error_message = "Expected DA default endpoint type to fall back to private_service_endpoint_url on private-only clusters."
  }

  assert {
    condition     = data.ibm_container_cluster_config.cluster_config.endpoint_type == "private"
    error_message = "Expected DA data.ibm_container_cluster_config.cluster_config to pass endpoint_type = 'private' when public_service_endpoint_url is empty."
  }
}

run "empty_existing_brs_crn_requires_name_and_region" {
  command = plan

  variables {
    existing_brs_instance_crn = ""
    brs_instance_name         = null
    region                    = null
  }

  expect_failures = [
    var.brs_instance_name,
    var.region,
  ]
}

run "existing_brs_crn_with_null_region_resolves_cluster_regions" {
  command = plan

  variables {
    region                    = null
    source_cluster_region     = null
    target_cluster_region     = null
    existing_brs_instance_crn = "crn:v1:bluemix:public:backup-recovery:au-syd:a/0123456789abcdef0123456789abcdef:11111111-2222-3333-4444-555555555555::"
  }

  assert {
    condition = (
      local.region == "au-syd" &&
      local.source_cluster_region_resolved == "au-syd" &&
      local.target_cluster_region_resolved == "au-syd" &&
      terraform_data.brs_vpe[0].triggers_replace.region == "au-syd"
    )
    error_message = "Expected region = null with existing_brs_instance_crn to resolve cluster and VPE regions from CRN (au-syd)."
  }
}

run "existing_brs_crn_with_explicit_region_uses_region_for_vpe" {
  command = plan

  variables {
    region                    = "ca-tor"
    source_cluster_region     = null
    target_cluster_region     = null
    existing_brs_instance_crn = "crn:v1:bluemix:public:backup-recovery:au-syd:a/0123456789abcdef0123456789abcdef:11111111-2222-3333-4444-555555555555::"
  }

  assert {
    condition = (
      local.region == "au-syd" &&
      local.source_cluster_region_resolved == "ca-tor" &&
      local.target_cluster_region_resolved == "ca-tor" &&
      terraform_data.brs_vpe[0].triggers_replace.region == "ca-tor"
    )
    error_message = "Expected explicit region (ca-tor) to take precedence over existing_brs_instance_crn region (au-syd) for cluster and VPE region resolution, while local.region remains au-syd."
  }
}

run "classic_target_connection_env_type_fails" {
  command = plan

  variables {
    deployment_mode                  = "connected_component"
    target_cluster_id                = "mock-target-cluster-id"
    target_cluster_resource_group_id = "mock-resource-group-id"
    target_connection_env_type       = "kIksClassic"
  }

  expect_failures = [var.target_connection_env_type]
}

run "classic_source_cross_cluster_without_explicit_vpc_target_fails" {
  command = plan

  variables {
    deployment_mode                  = "full_backup_recovery"
    recovery_type                    = "cross-cluster"
    source_connection_env_type       = "kRoksClassic"
    target_connection_env_type       = null
    target_cluster_id                = "mock-target-cluster-id"
    target_cluster_resource_group_id = "mock-resource-group-id"
  }

  expect_failures = [var.target_connection_env_type]
}

run "classic_same_cluster_recovery_omits_storage_class_mapping" {
  command = plan

  variables {
    deployment_mode            = "full_backup_recovery"
    recovery_type              = "same-cluster"
    source_connection_env_type = "kRoksClassic"
  }

  assert {
    condition     = terraform_data.recovery_trigger[0].input.storage_class_mapping_json == "[]"
    error_message = "Expected Classic same-cluster recovery not to apply Classic->VPC default storage_class_mapping."
  }
}

run "target_s2s_auth_created_for_classic_to_vpc_cross_account" {
  command = plan

  override_data {
    target = data.ibm_iam_auth_token.target_cluster_account
    values = {
      # Payload decodes to {"account":{"bss":"99999999"}} (different from BRS account "00000000")
      iam_access_token = "hdr.eyJhY2NvdW50Ijp7ImJzcyI6Ijk5OTk5OTk5In19.sig"
    }
  }

  variables {
    deployment_mode                       = "connected_component"
    source_connection_env_type            = "kRoksClassic"
    target_connection_env_type            = "kRoksVpc"
    target_cluster_id                     = "mock-target-cluster-id"
    target_cluster_resource_group_id      = "mock-resource-group-id"
    create_target_cluster_brs_vpe_gateway = true
  }

  assert {
    condition     = length(module.brs_s2s_auth) == 0 && length(module.target_brs_s2s_auth) == 1
    error_message = "Expected target_brs_s2s_auth to be created for Classic->VPC cross-account target VPE."
  }
}

run "target_s2s_auth_not_duplicated_when_source_and_target_share_account" {
  command = plan

  override_data {
    target = data.ibm_iam_auth_token.cluster_account
    values = {
      # Payload decodes to {"account":{"bss":"99999999"}}
      iam_access_token = "hdr.eyJhY2NvdW50Ijp7ImJzcyI6Ijk5OTk5OTk5In19.sig"
    }
  }

  override_data {
    target = data.ibm_iam_auth_token.target_cluster_account
    values = {
      # Same non-BRS account "99999999"
      iam_access_token = "hdr.eyJhY2NvdW50Ijp7ImJzcyI6Ijk5OTk5OTk5In19.sig"
    }
  }

  variables {
    deployment_mode                       = "connected_component"
    source_connection_env_type            = "kRoksVpc"
    target_connection_env_type            = "kRoksVpc"
    target_cluster_id                     = "mock-target-cluster-id"
    target_cluster_resource_group_id      = "mock-resource-group-id"
    create_source_cluster_brs_vpe_gateway = true
    create_target_cluster_brs_vpe_gateway = true
  }

  assert {
    condition     = length(module.brs_s2s_auth) == 1 && length(module.target_brs_s2s_auth) == 0
    error_message = "Expected target_brs_s2s_auth NOT to duplicate brs_s2s_auth when source and target share the same non-BRS account."
  }
}

run "da_non_empty_exclude_pvcs_fails_validation" {
  command = plan

  variables {
    enable_auto_protect = false
    protection_groups = [
      {
        name        = "bad-da-exclude-pvcs"
        policy_name = "Basic"
        objects = [
          {
            name = "default"
            exclude_pvcs = [
              { name = "temp-pvc" }
            ]
          }
        ]
      }
    ]
  }

  expect_failures = [var.protection_groups]
}

run "auto_protect_invalid_policy_name_fails" {
  command = plan

  variables {
    deployment_mode          = "backup_only"
    enable_auto_protect      = true
    auto_protect_policy_name = "NonExistentPolicy"
    policies = [
      {
        name              = "Basic"
        create_new_policy = false
      }
    ]
  }

  expect_failures = [var.auto_protect_policy_name]
}

run "cross_account_disables_cluster_brs_tags_automatically" {
  command = plan

  override_data {
    target = data.ibm_iam_auth_token.cluster_account
    values = {
      # Payload decodes to {"account":{"bss":"99999999"}} (different from BRS account "00000000")
      iam_access_token = "hdr.eyJhY2NvdW50Ijp7ImJzcyI6Ijk5OTk5OTk5In19.sig"
    }
  }

  variables {
    source_ibmcloud_api_key   = "different-source-account-key" # pragma: allowlist secret
    add_cluster_tags          = true
    install_required_binaries = false
  }

  assert {
    condition     = local.is_cross_account == true && var.install_required_binaries == false
    error_message = "Expected cross-account mode to detect is_cross_account = true (gating add_cluster_tags off) and accept install_required_binaries = false."
  }
}

run "da_pg_label_names_and_label_ids_conflict_fails" {
  command = plan

  variables {
    enable_auto_protect = false
    protection_groups = [
      {
        name        = "da-conflict-labels-pg"
        policy_name = "Basic"
        label_names = [["app:web"]]
        label_ids   = [[101]]
      }
    ]
  }

  expect_failures = [var.protection_groups]
}

run "da_pg_granular_selection_without_selected_resources_fails" {
  command = plan

  variables {
    enable_auto_protect = false
    protection_groups = [
      {
        name                                     = "da-granular-empty-pg"
        policy_name                              = "Basic"
        cluster_scoped_resource_inclusion_policy = "kGranularSelection"
      }
    ]
  }

  expect_failures = [var.protection_groups]
}

run "target_kubernetes_component_upgrade_message_output" {
  command = plan

  override_module {
    target = module.target_cluster_registration
    outputs = {
      source_registration_id               = "tenant/::99002"
      connection_id                        = "123456"
      kubernetes_component_upgrade_message = "Approved target upgrade"
    }
  }

  variables {
    deployment_mode                      = "connected_component"
    target_cluster_id                    = "mock-target-cluster-id"
    target_cluster_resource_group_id     = "mock-resource-group-id"
    upgrade_mode                         = "kAlwaysAsk"
    approve_kubernetes_component_upgrade = true
  }

  assert {
    condition     = output.target_kubernetes_component_upgrade_message == "Approved target upgrade"
    error_message = "Expected target_kubernetes_component_upgrade_message to forward target_cluster_registration output."
  }
}

run "target_kubernetes_component_upgrade_message_null_without_target" {
  command = plan

  assert {
    condition     = output.target_kubernetes_component_upgrade_message == null
    error_message = "Expected target_kubernetes_component_upgrade_message to be null when no target cluster is deployed."
  }
}
