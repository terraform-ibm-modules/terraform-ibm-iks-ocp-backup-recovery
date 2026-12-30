# Backup and Recovery with VPE (Same-Account) Example

<!-- BEGIN SCHEMATICS DEPLOY HOOK -->
<p>
  <a href="https://cloud.ibm.com/schematics/workspaces/create?workspace_name=iks-ocp-backup-recovery-backup-recovery-with-vpe-example&repository=https://github.com/terraform-ibm-modules/terraform-ibm-iks-ocp-backup-recovery/tree/main/examples/backup-recovery-with-vpe">
    <img src="https://img.shields.io/badge/Deploy%20with%20IBM%20Cloud%20Schematics-0f62fe?style=flat&logo=ibm&logoColor=white&labelColor=0f62fe" alt="Deploy with IBM Cloud Schematics">
  </a><br>
  ℹ️ Ctrl/Cmd+Click or right-click on the Schematics deploy button to open in a new tab.
</p>
<!-- END SCHEMATICS DEPLOY HOOK -->


This example demonstrates end-to-end IBM Cloud Backup and Recovery Service (BRS) protection for an IKS VPC cluster with Virtual Private Endpoint (VPE) gateway connectivity within a single IBM Cloud account.

## What This Example Provisions

- Resource group (new or existing)
- VPC, subnet, public gateway, and an IKS VPC cluster with `vpc-block-csi-driver` (when `cluster_name_id` is `null`), or attaches to an existing IKS VPC cluster
- BRS instance (new or existing), data-source connection, and daily retention policy via `terraform-ibm-modules/backup-recovery/ibm`
- VPE Gateway (`ibm_is_virtual_endpoint_gateway.brs_vpe`) in the cluster VPC routing Data Source Connector (DSC) traffic over the IBM Cloud private backbone
- Multi-namespace test workloads (`app`, `pvc`, `excl`) protected by advanced, PVC-only, and exclusion protection groups

<!-- BEGINNING OF PRE-COMMIT-TERRAFORM DOCS HOOK -->
### Requirements

| Name | Version |
| ---- | ------- |
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | >= 1.9.0 |
| <a name="requirement_helm"></a> [helm](#requirement\_helm) | >= 3.1.0, < 4.0.0 |
| <a name="requirement_ibm"></a> [ibm](#requirement\_ibm) | >= 2.12.0, < 3.0.0 |
| <a name="requirement_kubernetes"></a> [kubernetes](#requirement\_kubernetes) | >= 3.0.1, < 4.0.0 |
| <a name="requirement_time"></a> [time](#requirement\_time) | >= 0.12.1, < 1.0.0 |

### Modules

| Name | Source | Version |
| ---- | ------ | ------- |
| <a name="module_backup_recovery"></a> [backup\_recovery](#module\_backup\_recovery) | ../.. | n/a |
| <a name="module_brs_instance"></a> [brs\_instance](#module\_brs\_instance) | terraform-ibm-modules/backup-recovery/ibm | 2.0.1 |
| <a name="module_resource_group"></a> [resource\_group](#module\_resource\_group) | terraform-ibm-modules/resource-group/ibm | 1.6.1 |

### Resources

| Name | Type |
| ---- | ---- |
| [ibm_container_addons.existing_cluster_vpc_block_csi_addon](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/container_addons) | resource |
| [ibm_container_addons.vpc_cluster_addons](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/container_addons) | resource |
| [ibm_container_vpc_cluster.vpc_cluster](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/container_vpc_cluster) | resource |
| [ibm_is_public_gateway.gateway](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/is_public_gateway) | resource |
| [ibm_is_subnet.subnet_zone_1](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/is_subnet) | resource |
| [ibm_is_subnet_reserved_ip.brs_vpe](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/is_subnet_reserved_ip) | resource |
| [ibm_is_virtual_endpoint_gateway.brs_vpe](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/is_virtual_endpoint_gateway) | resource |
| [ibm_is_virtual_endpoint_gateway_ip.brs_vpe](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/is_virtual_endpoint_gateway_ip) | resource |
| [ibm_is_vpc.vpc](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/resources/is_vpc) | resource |
| [kubernetes_deployment_v1.test_workloads](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/deployment_v1) | resource |
| [kubernetes_namespace_v1.test_namespaces](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/namespace_v1) | resource |
| [kubernetes_persistent_volume_claim_v1.test_pvcs](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/persistent_volume_claim_v1) | resource |
| [time_sleep.wait_for_subnet](https://registry.terraform.io/providers/hashicorp/time/latest/docs/resources/sleep) | resource |
| [time_sleep.wait_operators](https://registry.terraform.io/providers/hashicorp/time/latest/docs/resources/sleep) | resource |
| [ibm_container_cluster_config.cluster_config](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/container_cluster_config) | data source |
| [ibm_container_vpc_cluster.vpc_cluster_data](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/container_vpc_cluster) | data source |
| [ibm_is_security_group.kube_vpeg_sg](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/is_security_group) | data source |
| [ibm_is_subnet.cluster_subnet](https://registry.terraform.io/providers/IBM-Cloud/ibm/latest/docs/data-sources/is_subnet) | data source |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| <a name="input_access_tags"></a> [access\_tags](#input\_access\_tags) | Optional list of access management tags to apply to all provisioned resources. | `list(string)` | `[]` | no |
| <a name="input_cluster_config_endpoint_type"></a> [cluster\_config\_endpoint\_type](#input\_cluster\_config\_endpoint\_type) | Cluster config endpoint type: 'default', 'private', 'vpe', or 'link'. | `string` | `"default"` | no |
| <a name="input_cluster_name_id"></a> [cluster\_name\_id](#input\_cluster\_name\_id) | Name or ID of an existing IKS VPC cluster to protect. Leave null (default) to create a new VPC and cluster. | `string` | `null` | no |
| <a name="input_create_source_cluster_brs_vpe_gateway"></a> [create\_source\_cluster\_brs\_vpe\_gateway](#input\_create\_source\_cluster\_brs\_vpe\_gateway) | Set to true to create the BRS VPE Gateway. | `bool` | `true` | no |
| <a name="input_existing_brs_instance_crn"></a> [existing\_brs\_instance\_crn](#input\_existing\_brs\_instance\_crn) | CRN of an existing BRS instance. If null a new BRS instance is created in var.region. | `string` | `null` | no |
| <a name="input_ibmcloud_api_key"></a> [ibmcloud\_api\_key](#input\_ibmcloud\_api\_key) | IBM Cloud API key. All resources (cluster, VPC, BRS instance, VPEG) are created in this account. | `string` | n/a | yes |
| <a name="input_prefix"></a> [prefix](#input\_prefix) | Prefix applied to all resource names created by this example. | `string` | n/a | yes |
| <a name="input_region"></a> [region](#input\_region) | IBM Cloud region for all resources. | `string` | `"us-south"` | no |
| <a name="input_resource_group"></a> [resource\_group](#input\_resource\_group) | Existing resource group name to use. If null a new resource group is created. | `string` | `null` | no |
| <a name="input_resource_tags"></a> [resource\_tags](#input\_resource\_tags) | Optional list of user tags to attach to all provisioned resources. | `list(string)` | `[]` | no |
| <a name="input_service_type"></a> [service\_type](#input\_service\_type) | The IBM Cloud service name for the Backup and Recovery instance. Use the default `backup-recovery` for production. Set to `backup-recovery-tests` to provision or connect against the test-environment service. | `string` | `"backup-recovery"` | no |
| <a name="input_vpc_id"></a> [vpc\_id](#input\_vpc\_id) | VPC ID for the BRS VPE Gateway. Required only when cluster\_name\_id is set (existing cluster) and create\_source\_cluster\_brs\_vpe\_gateway is true. | `string` | `null` | no |
| <a name="input_vpc_subnets"></a> [vpc\_subnets](#input\_vpc\_subnets) | Subnet list for the BRS VPE Gateway. Required only when cluster\_name\_id is set (existing cluster) and create\_source\_cluster\_brs\_vpe\_gateway is true. | <pre>list(object({<br/>    name = string<br/>    id   = string<br/>    zone = string<br/>  }))</pre> | `[]` | no |
| <a name="input_workload_namespace"></a> [workload\_namespace](#input\_workload\_namespace) | Kubernetes namespace to create for the test workload. Also used as the BRS protection-group object name. | `string` | `"brs-testing-10g"` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| <a name="output_brs_connection_id"></a> [brs\_connection\_id](#output\_brs\_connection\_id) | ID of the BRS data-source connection. |
| <a name="output_brs_instance_crn"></a> [brs\_instance\_crn](#output\_brs\_instance\_crn) | CRN of the Backup and Recovery Service instance. |
| <a name="output_brs_private_hostname"></a> [brs\_private\_hostname](#output\_brs\_private\_hostname) | BRS private hostname that should resolve to the VPEG reserved IP inside the cluster VPC. Run 'getent hosts <value>' from inside a DSC pod to verify VPE routing. |
| <a name="output_brs_vpe_ips"></a> [brs\_vpe\_ips](#output\_brs\_vpe\_ips) | Map of VPEG name to reserved IP list. Each entry contains the private IP addresses bound to each subnet zone. |
| <a name="output_cluster_id"></a> [cluster\_id](#output\_cluster\_id) | ID of the IKS cluster being protected. |
<!-- END OF PRE-COMMIT-TERRAFORM DOCS HOOK -->
