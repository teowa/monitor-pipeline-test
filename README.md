# Monitor Pipeline Terraform

This directory creates an Azure Monitor pipeline group with the provided sample configuration and creates the supporting Azure resources for AKS, Arc, custom location, Log Analytics, data collection endpoint, custom tables, and data collection rules.

Terraform creates an AKS cluster with OIDC and workload identity enabled, connects that cluster to Azure Arc, and installs the Arc extensions required by the custom location and monitor pipeline. Arc is retained because the custom location and pipeline controller extensions use the connected-cluster resource. The Arc agent installer in [scripts/install_agent.py](scripts/install_agent.py) is adapted from the official [`examples/arckubernetes`](https://github.com/hashicorp/terraform-provider-azurerm/tree/main/examples/arckubernetes) example.

## What Terraform creates

- An Azure resource group.
- An `azurerm_kubernetes_cluster` with one `Standard_D4s_v3` node.
- An Azure Storage account, file share, and static Azure Files CSI persistent volume.
- A `Microsoft.Kubernetes/connectedClusters` Arc resource and the cert-manager, pipeline controller, and secret store extensions.
- An `azurerm_extended_location_custom_location` resource.
- An `azurerm_log_analytics_workspace` resource.
- An `azurerm_monitor_data_collection_endpoint` resource.
- Multiple `azurerm_monitor_data_collection_rule` resources.
- Custom Log Analytics tables via `azapi_resource`.
- An `azapi_resource` for `Microsoft.Monitor/pipelineGroups@2026-04-01`.

## Prerequisites

The Terraform host must have `az`, `kubectl`, and Python 3 installed. Azure CLI must be authenticated to the same subscription used by Terraform. The host also needs outbound access to Azure, the Kubernetes API server, and the Arc Helm registry during `terraform apply`.

Two Terraform inputs define the deployment names and region, both with defaults in [main.tf](main.tf):

- `resource_name_prefix` (default `acctest-monitor-pipeline`)
- `location` (default `eastus`)

All other values are embedded in [main.tf](main.tf), including derived names for the resource group, Arc cluster, custom location, workspace, DCE, and DCRs.

## Usage

```bash
terraform init
terraform plan
terraform apply
```

Override `resource_name_prefix` or `location` with `-var` flags if the defaults don't suit your environment, e.g. `terraform apply -var="resource_name_prefix=my-pipeline" -var="location=westus2"`.