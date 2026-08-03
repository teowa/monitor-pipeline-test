# Monitor Pipeline Terraform

This directory creates an Azure Monitor pipeline group with the provided sample configuration and creates the supporting Azure resources for Arc, custom location, Log Analytics, data collection endpoint, custom tables, and data collection rules.

The Arc-enabled Kubernetes cluster now follows the `azurerm_arc_kubernetes_cluster` provider acceptance test pattern: Terraform creates a Linux VM, copies the upstream helper files in [scripts/install_agent.sh.tftpl](scripts/install_agent.sh.tftpl), [scripts/install_agent.py](scripts/install_agent.py), and [scripts/kind.yaml](scripts/kind.yaml), bootstraps a local Kind cluster on the VM, and then installs the Arc agent from that host. These helper files are adapted from the official [`examples/arckubernetes`](https://github.com/hashicorp/terraform-provider-azurerm/tree/main/examples/arckubernetes) example in the `hashicorp/terraform-provider-azurerm` repository.

## What Terraform creates

- An Azure resource group.
- An `azurerm_virtual_network`, subnet, public IP, NIC, NSG, and Linux VM for the Arc bootstrap host.
- An `azurerm_arc_kubernetes_cluster` resource and a cluster extension.
- An `azurerm_extended_location_custom_location` resource.
- An `azurerm_log_analytics_workspace` resource.
- An `azurerm_monitor_data_collection_endpoint` resource.
- Multiple `azurerm_monitor_data_collection_rule` resources.
- Custom Log Analytics tables via `azapi_resource`.
- An `azapi_resource` for `Microsoft.Monitor/pipelineGroups@2026-04-01`.

## Prerequisites

Only two Terraform inputs exist, both with defaults defined in [main.tf](main.tf):

- `resource_name_prefix` (default `acctest-monitor-pipeline`)
- `location` (default `eastus`)

All other values are embedded in [main.tf](main.tf), including derived names for the resource group, Arc cluster, custom location, workspace, DCE, and DCRs.

The helper scripts and remote-exec flow require outbound package and registry access from the VM during `terraform apply`.

## Usage

```bash
terraform init
terraform plan
terraform apply
```

Override `resource_name_prefix` or `location` with `-var` flags if the defaults don't suit your environment, e.g. `terraform apply -var="resource_name_prefix=my-pipeline" -var="location=westus2"`.