terraform {
  required_version = ">= 1.6.0"

  required_providers {
    azapi = {
      source  = "Azure/azapi"
      version = "~> 2.5"
    }

    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }

    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.79"
    }

    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "azurerm" {
  features {}
}

provider "azapi" {}

variable "location" {
  description = "Azure region for the resource group, custom location, and pipeline group."
  type        = string
  default     = "eastus"
}

variable "resource_name_prefix" {
  description = "Prefix used for resource names."
  type        = string
  default     = "acctest-monitor-pipeline"
}

resource "random_string" "resource_suffix" {
  length  = 6
  special = false
  upper   = false
}

data "azurerm_client_config" "current" {}

resource "azurerm_resource_group" "this" {
  name     = "rg-${local.resource_name}"
  location = var.location
}

locals {
  resource_name             = "${var.resource_name_prefix}-${random_string.resource_suffix.result}"
  custom_location_namespace = "monitoring"
  arc_cluster_name          = "${local.resource_name}-arc-cluster"
  aks_cluster_name          = "aks-${local.resource_name}"
  kubeconfig_path           = "${path.module}/.terraform/${local.resource_name}-kubeconfig"
  sse_service_account       = "ampipeline-akv-sa"

  dcr_definitions = {
    custom_table = {
      name        = "dcr-${local.resource_name}-custom-table"
      stream_name = "Custom-MyTableRawData_CL"
      table_name  = "MyTableRawData_CL"
      columns = [
        { name = "Body", dcr_type = "string", table_type = "string" },
        { name = "BodyUpdated", dcr_type = "string", table_type = "string" },
        { name = "SeverityText", dcr_type = "string", table_type = "string" },
        { name = "TimeGenerated", dcr_type = "datetime", table_type = "dateTime" },
      ]
    }
    otlp_custom_table = {
      name        = "dcr-${local.resource_name}-otlp-custom"
      stream_name = "Custom-OTLPTable_CL"
      table_name  = "OTLPTable_CL"
      columns = [
        { name = "FooColumn", dcr_type = "string", table_type = "string" },
        { name = "Body", dcr_type = "string", table_type = "string" },
        { name = "TimeGenerated", dcr_type = "datetime", table_type = "dateTime" },
        { name = "ResourceColumnUpd", dcr_type = "string", table_type = "string" },
        { name = "ScopeColumnUpd", dcr_type = "string", table_type = "string" },
        { name = "ResourceColumnUpdV2", dcr_type = "string", table_type = "string" },
        { name = "ScopeColumnUpdV2", dcr_type = "string", table_type = "string" },
      ]
    }
    custom_cef_table = {
      name        = "dcr-${local.resource_name}-cef-custom"
      stream_name = "Custom-CommonSecurityLogTable_CL"
      table_name  = "CommonSecurityLogTable_CL"
      columns = [
        { name = "TimeGenerated", dcr_type = "datetime", table_type = "dateTime" },
        { name = "DeviceVendor", dcr_type = "string", table_type = "string" },
        { name = "FooColumn", dcr_type = "string", table_type = "string" },
      ]
    }
    custom_syslog_table = {
      name        = "dcr-${local.resource_name}-syslog-custom-managed"
      stream_name = "Custom-SyslogTable_CL"
      table_name  = "SyslogTable_CL"
      columns = [
        { name = "TimeGenerated", dcr_type = "datetime", table_type = "dateTime" },
        { name = "Facility", dcr_type = "string", table_type = "string" },
        { name = "FooColumn", dcr_type = "string", table_type = "string" },
      ]
    }
    secure_production = {
      name        = "dcr-${local.resource_name}-secure-prod"
      stream_name = "Custom-SecureProductionLogs_CL"
      table_name  = "SecureProductionLogs_CL"
      columns = [
        { name = "SeverityText", dcr_type = "string", table_type = "string" },
        { name = "Body", dcr_type = "string", table_type = "string" },
        { name = "TimeGenerated", dcr_type = "datetime", table_type = "dateTime" },
        { name = "ServiceName", dcr_type = "string", table_type = "string" },
        { name = "SecurityLevel", dcr_type = "string", table_type = "string" },
        { name = "CertificateSource", dcr_type = "string", table_type = "string" },
      ]
    }
  }

  tags = {
    environment = "test"
    workload    = "all-parameters"
  }
}

# Arc agent key pair, generated entirely in Terraform so `terraform apply` is
# self-contained. tls_private_key.private_key_pem is already PKCS#1
# ("-----BEGIN RSA PRIVATE KEY-----"), which is what the Arc agent requires.
resource "tls_private_key" "arc_agent" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

locals {
  # tls only exposes the SPKI public key (public_key_pem). Azure Arc needs the
  # PKCS#1 (RSAPublicKey) form. For an RSA key >= 2048 bits the SPKI DER has a
  # fixed 24-byte prefix before the embedded PKCS#1; 24 bytes == 32 base64
  # chars, so stripping the first 32 chars of the base64 body yields PKCS#1.
  arc_agent_public_key_spki_b64 = replace(replace(replace(tls_private_key.arc_agent.public_key_pem, "-----BEGIN PUBLIC KEY-----\n", ""), "\n-----END PUBLIC KEY-----\n", ""), "\n", "")
  arc_agent_public_key_pkcs1    = substr(local.arc_agent_public_key_spki_b64, 32, -1)
}

resource "azurerm_kubernetes_cluster" "this" {
  name                = local.aks_cluster_name
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  dns_prefix          = substr(replace(local.aks_cluster_name, "_", "-"), 0, 54)

  local_account_disabled            = false
  oidc_issuer_enabled               = true
  workload_identity_enabled         = true
  role_based_access_control_enabled = true

  default_node_pool {
    name       = "system"
    node_count = 2
    vm_size    = "Standard_D4s_v3"
  }

  identity {
    type = "SystemAssigned"
  }

  lifecycle {
    ignore_changes = [default_node_pool[0].upgrade_settings]
  }

  provisioner "local-exec" {
    command = "az aks get-credentials --admin --overwrite-existing --file ${local.kubeconfig_path} --resource-group ${azurerm_resource_group.this.name} --name ${azurerm_kubernetes_cluster.this.name}"
  }

  tags = local.tags
}

resource "azurerm_storage_account" "pipeline" {
  name                     = "stamp${random_string.resource_suffix.result}"
  resource_group_name      = azurerm_resource_group.this.name
  location                 = azurerm_resource_group.this.location
  account_tier             = "Standard"
  account_replication_type = "LRS"
}

resource "azurerm_storage_share" "pipeline" {
  name               = "pipeline"
  storage_account_id = azurerm_storage_account.pipeline.id
  quota              = 5
}

resource "azapi_resource" "this" {
  type      = "Microsoft.Kubernetes/connectedClusters@2025-12-01-preview"
  name      = local.arc_cluster_name
  parent_id = azurerm_resource_group.this.id
  location  = var.location

  identity {
    type = "SystemAssigned"
  }

  body = {
    properties = {
      agentPublicKeyCertificate = local.arc_agent_public_key_pkcs1
      # Match the agent-reported values so azapi doesn't churn/re-detect them.
      distribution   = "aks"
      infrastructure = "azure"
      # Enable workload identity federation so the Key Vault Secret Store
      # extension can authenticate to Azure Key Vault (declarative equivalent of
      # `az connectedk8s connect --enable-oidc-issuer --enable-workload-identity`).
      oidcIssuerProfile = {
        enabled = true
      }
      securityProfile = {
        workloadIdentity = {
          enabled = true
        }
      }
    }
  }

  tags = {
    environment = "production"
    workload    = "all-parameters"
  }

  # Azure-hosted OIDC issuer URL the agent provisions (used by the federated
  # identity credential below).
  response_export_values = ["properties.oidcIssuerProfile.issuerUrl"]

  timeouts {
    create = "2h"
  }

  lifecycle {
    replace_triggered_by = [azurerm_kubernetes_cluster.this.id]
  }

  provisioner "local-exec" {
    command = "python3 ${path.module}/scripts/install_agent.py --subscriptionId ${data.azurerm_client_config.current.subscription_id} --resourceGroupName ${azurerm_resource_group.this.name} --clusterName ${local.arc_cluster_name} --location ${azurerm_resource_group.this.location} --tenantId ${data.azurerm_client_config.current.tenant_id} --privatePemEnvironmentVariable ARC_PRIVATE_PEM --customLocationsOid $(az ad sp show --id bc313c14-388c-4e7d-a58e-70017303ee3b --query id --output tsv)"

    environment = {
      KUBECONFIG      = local.kubeconfig_path
      ARC_PRIVATE_PEM = tls_private_key.arc_agent.private_key_pem
    }
  }

  depends_on = [azurerm_kubernetes_cluster.this]
}

# cert-manager (+ trust-manager) for Arc. Required by the pipeline controller's
# dependent diagnostics extension, which creates cert-manager ClusterIssuer /
# trust Bundle resources. Must be installed before the pipeline extension.
#
# Also creates the Azure Files-backed "my-pv" PersistentVolume required by the
# pipeline service. AKS provides its OIDC issuer and workload identity natively.
resource "azurerm_arc_kubernetes_cluster_extension" "cert_manager" {
  name           = "${local.resource_name}-certmanager-ext"
  cluster_id     = azapi_resource.this.id
  extension_type = "microsoft.certmanagement"
  release_train  = "preview"

  identity {
    type = "SystemAssigned"
  }

  provisioner "local-exec" {
    command = "bash ${path.module}/scripts/configure_cluster_prereqs.sh.tftpl"

    environment = {
      KUBECONFIG          = local.kubeconfig_path
      PIPELINE_NAMESPACE  = local.custom_location_namespace
      RESOURCE_GROUP      = azurerm_resource_group.this.name
      STORAGE_ACCOUNT     = azurerm_storage_account.pipeline.name
      STORAGE_ACCOUNT_KEY = azurerm_storage_account.pipeline.primary_access_key
      STORAGE_SHARE       = azurerm_storage_share.pipeline.name
    }
  }
}

resource "azurerm_arc_kubernetes_cluster_extension" "this" {
  # Keep this short: the pipeline operator chart derives a Kubernetes Service
  # name as "<name>-pipeline-operator-metrics-service" (adds 34 chars), which
  # must stay within the 63-char DNS label limit.
  name              = "ampipeline"
  cluster_id        = azapi_resource.this.id
  extension_type    = "microsoft.monitor.pipelinecontroller"
  release_train     = "Preview"
  release_namespace = local.custom_location_namespace

  identity {
    type = "SystemAssigned"
  }

  depends_on = [azurerm_arc_kubernetes_cluster_extension.cert_manager]
}

# ---------------------------------------------------------------------------
# Azure Key Vault Secret Store (SSE) path.
# Provides the akv-synced-* secrets consumed by the pipeline's akv-mtls-config
# by syncing certs from Key Vault into the cluster via the SSE extension.
# ---------------------------------------------------------------------------

resource "azurerm_key_vault" "this" {
  name                       = "kv-${substr(replace(lower(var.resource_name_prefix), "_", "-"), 0, 14)}-${random_string.resource_suffix.result}"
  location                   = var.location
  resource_group_name        = azurerm_resource_group.this.name
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = true
}

# Allow the deployer to write the cert secrets into the vault.
resource "azurerm_role_assignment" "kv_deployer_officer" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

# Self-signed cert used as the AKV-synced mTLS material.
resource "tls_private_key" "akv" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "akv" {
  private_key_pem       = tls_private_key.akv.private_key_pem
  validity_period_hours = 87600
  is_ca_certificate     = true
  allowed_uses          = ["cert_signing", "key_encipherment", "digital_signature", "server_auth", "client_auth"]

  subject {
    common_name = "ampipeline-akv"
  }
}

# ca.pem = the CA/cert; tls.pem = cert + private key (what the pipeline expects).
resource "azurerm_key_vault_secret" "akv_client_ca" {
  name         = "akv-client-ca-pem"
  key_vault_id = azurerm_key_vault.this.id
  value        = tls_self_signed_cert.akv.cert_pem
  content_type = "application/x-pem-file"

  depends_on = [azurerm_role_assignment.kv_deployer_officer]
}

resource "azurerm_key_vault_secret" "akv_tls_cert" {
  name         = "akv-tls-pem"
  key_vault_id = azurerm_key_vault.this.id
  value        = "${tls_self_signed_cert.akv.cert_pem}${tls_private_key.akv.private_key_pem}"
  content_type = "application/x-pem-file"

  depends_on = [azurerm_role_assignment.kv_deployer_officer]
}

# User-assigned identity the SSE uses (via workload identity federation) to read
# the vault.
resource "azurerm_user_assigned_identity" "sse" {
  name                = "id-${local.resource_name}-sse"
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
}

resource "azurerm_role_assignment" "sse_kv_reader" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Reader"
  principal_id         = azurerm_user_assigned_identity.sse.principal_id
}

resource "azurerm_role_assignment" "sse_kv_secrets_user" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.sse.principal_id
}

# ---------------------------------------------------------------------------
# Plain (non-AKV) TLS material the pipeline's byoc-mtls-config and
# server-only-tls-config tlsConfigurations expect to find as Kubernetes
# secrets "client-ca-bundle", "pipeline-tls-cert" and "server-tls-cert" in the
# "monitoring" namespace. Self-signed; only the schema/wiring is under test.
# ---------------------------------------------------------------------------

resource "tls_private_key" "client_ca" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "client_ca" {
  private_key_pem       = tls_private_key.client_ca.private_key_pem
  validity_period_hours = 87600
  is_ca_certificate     = true
  allowed_uses          = ["cert_signing", "key_encipherment", "digital_signature", "server_auth", "client_auth"]

  subject {
    common_name = "${local.resource_name}-client-ca"
  }
}

resource "tls_private_key" "pipeline_tls" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "pipeline_tls" {
  private_key_pem       = tls_private_key.pipeline_tls.private_key_pem
  validity_period_hours = 87600
  allowed_uses          = ["key_encipherment", "digital_signature", "server_auth", "client_auth"]

  subject {
    common_name = "${local.resource_name}-pipeline-tls"
  }
}

resource "tls_private_key" "server_tls" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "server_tls" {
  private_key_pem       = tls_private_key.server_tls.private_key_pem
  validity_period_hours = 87600
  allowed_uses          = ["key_encipherment", "digital_signature", "server_auth"]

  subject {
    common_name = "${local.resource_name}-server-tls"
  }
}

# Creates the Kubernetes prerequisites the pipeline group's tlsConfigurations
# and akv-mtls-config need once the pipeline and SSE extensions exist.
resource "terraform_data" "cluster_secrets" {
  triggers_replace = {
    cluster_id            = azurerm_kubernetes_cluster.this.id
    prerequisites_version = "6"
  }

  provisioner "local-exec" {
    command = <<-EOT
      set -e
      bash ${path.module}/scripts/configure_cluster_prereqs.sh.tftpl
      kubectl label nodes --all high-memory=true node-type=dedicated --overwrite
      kubectl wait --for=condition=Ready certificate/arc-amp-root-ca -n cert-manager --timeout=180s
      kubectl wait --for=condition=Ready certificate/arc-amp-client-root-ca -n cert-manager --timeout=180s
      for pair in 'arc-amp-root-ca arc-amp-root-ca-current' 'arc-amp-client-root-ca arc-amp-client-root-ca-current'; do
        set -- $pair
        kubectl get secret -n cert-manager "$1" -o json | python3 -c "import json,sys; data=json.load(sys.stdin); data['metadata']={'name':'$2','namespace':'cert-manager'}; print(json.dumps(data))" | kubectl apply -f -
        kubectl label secret -n cert-manager "$2" microsoft-certmanagement.clusterextensions.azure.com/ac-rotation-active="$1" --overwrite
      done
      kubectl wait --for=condition=Synced bundle/arc-amp-client-trust-bundle --timeout=180s
      kubectl wait --for=condition=Synced bundle/arc-amp-trust-bundle --timeout=180s
      kubectl create namespace "$PIPELINE_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -
      kubectl create secret generic client-ca-bundle -n "$PIPELINE_NAMESPACE" --from-literal=ca.crt="$CLIENT_CA" --dry-run=client -o yaml | kubectl apply -f -
      kubectl create secret generic pipeline-tls-cert -n "$PIPELINE_NAMESPACE" --from-literal=tls.crt="$PIPELINE_TLS_CERT" --from-literal=tls.key="$PIPELINE_TLS_KEY" --dry-run=client -o yaml | kubectl apply -f -
      kubectl create secret generic server-tls-cert -n "$PIPELINE_NAMESPACE" --from-literal=tls.crt="$SERVER_TLS_CERT" --from-literal=tls.key="$SERVER_TLS_KEY" --dry-run=client -o yaml | kubectl apply -f -
      kubectl create secret generic server-tls-key-updated -n "$PIPELINE_NAMESPACE" --from-literal=tls-updated.key="$SERVER_TLS_KEY" --dry-run=client -o yaml | kubectl apply -f -
      kubectl create configmap server-tls-cert-updated -n "$PIPELINE_NAMESPACE" --from-literal=tls-updated.crt="$SERVER_TLS_CERT" --dry-run=client -o yaml | kubectl apply -f -
      printf '%s' "$AKVSYNC_YAML" | kubectl apply -f -
      for secret in akv-synced-client-ca akv-synced-tls-cert; do
        kubectl wait --for=create secret/"$secret" -n "$PIPELINE_NAMESPACE" --timeout=300s
      done
    EOT

    environment = {
      KUBECONFIG          = local.kubeconfig_path
      PIPELINE_NAMESPACE  = local.custom_location_namespace
      CLIENT_CA           = tls_self_signed_cert.client_ca.cert_pem
      PIPELINE_TLS_CERT   = tls_self_signed_cert.pipeline_tls.cert_pem
      PIPELINE_TLS_KEY    = tls_private_key.pipeline_tls.private_key_pem
      SERVER_TLS_CERT     = tls_self_signed_cert.server_tls.cert_pem
      SERVER_TLS_KEY      = tls_private_key.server_tls.private_key_pem
      RESOURCE_GROUP      = azurerm_resource_group.this.name
      STORAGE_ACCOUNT     = azurerm_storage_account.pipeline.name
      STORAGE_ACCOUNT_KEY = azurerm_storage_account.pipeline.primary_access_key
      STORAGE_SHARE       = azurerm_storage_share.pipeline.name
      AKVSYNC_YAML = templatefile("${path.module}/scripts/akvsync.yaml.tftpl", {
        namespace            = local.custom_location_namespace
        service_account_name = local.sse_service_account
        client_id            = azurerm_user_assigned_identity.sse.client_id
        tenant_id            = data.azurerm_client_config.current.tenant_id
        keyvault_name        = azurerm_key_vault.this.name
        client_ca_secret     = azurerm_key_vault_secret.akv_client_ca.name
        tls_secret           = azurerm_key_vault_secret.akv_tls_cert.name
      })
    }
  }

  depends_on = [
    azurerm_arc_kubernetes_cluster_extension.this,
    azurerm_arc_kubernetes_cluster_extension.secret_store,
    azurerm_key_vault_secret.akv_client_ca,
    azurerm_key_vault_secret.akv_tls_cert,
    azurerm_federated_identity_credential.sse,
  ]
}

# Federate the SSE user-assigned identity to the k8s service account that the
# SecretSync/SecretProviderClass run as, via AKS's native OIDC issuer.
resource "azurerm_federated_identity_credential" "sse" {
  name                      = "fic-${local.resource_name}-sse"
  user_assigned_identity_id = azurerm_user_assigned_identity.sse.id
  audience                  = ["api://AzureADTokenExchange"]
  issuer                    = azurerm_kubernetes_cluster.this.oidc_issuer_url
  subject                   = "system:serviceaccount:${local.custom_location_namespace}:${local.sse_service_account}"
}

# Azure Key Vault Secret Store extension (syncs KV -> k8s secrets offline).
resource "azurerm_arc_kubernetes_cluster_extension" "secret_store" {
  name           = "ssestore"
  cluster_id     = azapi_resource.this.id
  extension_type = "microsoft.azure.secretstore"

  identity {
    type = "SystemAssigned"
  }

  depends_on = [azurerm_arc_kubernetes_cluster_extension.cert_manager]
}

resource "azurerm_log_analytics_workspace" "this" {
  name                       = substr(replace("law-${local.resource_name}", "_", "-"), 0, 63)
  location                   = var.location
  resource_group_name        = azurerm_resource_group.this.name
  sku                        = "PerGB2018"
  retention_in_days          = 30
  daily_quota_gb             = -1
  internet_ingestion_enabled = true
  internet_query_enabled     = true

  tags = local.tags
}

resource "azapi_resource" "custom_tables" {
  for_each = {
    for key, definition in local.dcr_definitions : key => definition
    if definition.table_name != null
  }

  type      = "Microsoft.OperationalInsights/workspaces/tables@2022-10-01"
  parent_id = azurerm_log_analytics_workspace.this.id
  name      = each.value.table_name

  body = {
    properties = {
      plan                 = "Analytics"
      retentionInDays      = 30
      totalRetentionInDays = 30
      schema = {
        name = each.value.table_name
        columns = [
          for column in each.value.columns : {
            name = column.name
            type = column.table_type
          }
        ]
      }
    }
  }

  schema_validation_enabled = false
  response_export_values    = ["*"]
}

resource "azurerm_monitor_data_collection_endpoint" "this" {
  name                = substr(replace("dce-${local.resource_name}", "_", "-"), 0, 63)
  resource_group_name = azurerm_resource_group.this.name
  location            = var.location
  description         = "Logs ingestion endpoint for ${local.resource_name}"

  lifecycle {
    create_before_destroy = true
  }

  tags = local.tags
}

resource "azurerm_monitor_data_collection_endpoint" "updated" {
  name                = substr(replace("dce-${local.resource_name}-updated", "_", "-"), 0, 63)
  resource_group_name = azurerm_resource_group.this.name
  location            = var.location
  description         = "Updated logs ingestion endpoint for ${local.resource_name}"

  lifecycle {
    create_before_destroy = true
  }

  tags = local.tags
}

resource "azapi_resource" "exporters" {
  for_each = local.dcr_definitions

  type      = "Microsoft.Insights/dataCollectionRules@2024-03-11"
  parent_id = azurerm_resource_group.this.id
  name      = each.value.name
  location  = var.location

  body = {
    properties = {
      dataCollectionEndpointId = azurerm_monitor_data_collection_endpoint.this.id
      description              = "Data collection rule for ${each.key}"
      destinations = {
        logAnalytics = [
          {
            workspaceResourceId = azurerm_log_analytics_workspace.this.id
            name                = "logAnalyticsDestination"
          }
        ]
      }
      dataFlows = [
        merge(
          {
            streams      = [each.value.stream_name]
            destinations = ["logAnalyticsDestination"]
          },
          endswith(each.value.stream_name, "-FullyFormed") ? {
            outputStream = replace(each.value.stream_name, "-FullyFormed", "")
          } : {}
        )
      ]
      streamDeclarations = each.value.table_name == null ? {} : {
        (each.value.stream_name) = {
          columns = [
            for column in each.value.columns : {
              name = column.name
              type = column.dcr_type
            }
          ]
        }
      }
    }
  }

  tags = local.tags

  schema_validation_enabled = false
  response_export_values = {
    immutable_id = "properties.immutableId"
  }

  depends_on = [azapi_resource.custom_tables]
}

resource "azurerm_extended_location_custom_location" "this" {
  name                  = "cl-${local.resource_name}"
  resource_group_name   = azurerm_resource_group.this.name
  location              = var.location
  namespace             = local.custom_location_namespace
  cluster_extension_ids = [azurerm_arc_kubernetes_cluster_extension.this.id]
  host_resource_id      = azapi_resource.this.id
  display_name          = title(replace(local.resource_name, "-", " "))

}

resource "azapi_resource" "pipeline_group" {
  type      = "Microsoft.Monitor/pipelineGroups@2026-04-01"
  parent_id = azurerm_resource_group.this.id
  name      = local.resource_name
  location  = var.location

  timeouts {
    create = "2h"
    update = "2h"
    delete = "1h"
  }

  depends_on = [terraform_data.cluster_secrets]

  body = {
    extendedLocation = {
      name = azurerm_extended_location_custom_location.this.id
      type = "CustomLocation"
    }
    properties = {
      executionPlacement = {
        # constraints = [
        #   {
        #     capability = "gpu-enabled"
        #     operator   = "Exists"
        #   },
        #   {
        #     capability = "node-type"
        #     operator   = "In"
        #     values     = ["high-cpu", "dedicated"]
        #   },
        # ]
        distribution = {
          maxInstancesPerHost = 1
        }
      }
      exporters = [
        {
          azureMonitorWorkspaceLogs = {
            api = {
              dataCollectionEndpointUrl = azurerm_monitor_data_collection_endpoint.updated.logs_ingestion_endpoint
              dataCollectionRule        = azapi_resource.exporters["otlp_custom_table"].output.immutable_id
              schema = {
                recordMap = [
                  { from = "body", to = "Body" },
                  { from = "severity_text", to = "SeverityText" },
                  { from = "time_unix_nano", to = "TimeGenerated" },
                ]
              }
              stream = "Custom-OTLPTable_CL"
            }
            persistence = {
              maxStorageUsage = 100
              retentionPeriod = 10
            }
          }
          name = "custom-table-exporter"
          type = "AzureMonitorWorkspaceLogs"
        },
        {
          azureMonitorWorkspaceLogs = {
            api = {
              dataCollectionEndpointUrl = azurerm_monitor_data_collection_endpoint.this.logs_ingestion_endpoint
              dataCollectionRule        = azapi_resource.exporters["otlp_custom_table"].output.immutable_id
              schema = {
                recordMap = [
                  { from = "attributes.FooColumn", to = "FooColumn" },
                  { from = "body", to = "Body" },
                  { from = "time_unix_nano", to = "TimeGenerated" },
                ]
                resourceMap = [
                  { from = "ResourceColumn", to = "ResourceColumnUpd" },
                ]
                scopeMap = [
                  { from = "ScopeColumn", to = "ScopeColumnUpd" },
                ]
              }
              stream = "Custom-OTLPTable_CL"
            }
          }
          name = "otlp-custom-table-exporter"
          type = "AzureMonitorWorkspaceLogs"
        },
        {
          azureMonitorWorkspaceLogs = {
            api = {
              dataCollectionEndpointUrl = azurerm_monitor_data_collection_endpoint.this.logs_ingestion_endpoint
              dataCollectionRule        = azapi_resource.exporters["custom_cef_table"].output.immutable_id
              schema = {
                recordMap = [
                  { from = "attributes.TimeGenerated", to = "TimeGenerated" },
                  { from = "attributes.DeviceVendor", to = "DeviceVendor" },
                  { from = "attributes.FooColumn", to = "FooColumn" },
                ]
              }
              stream = "Custom-CommonSecurityLogTable_CL"
            }
          }
          name = "custom-cef-table-exporter"
          type = "AzureMonitorWorkspaceLogs"
        },
        {
          azureMonitorWorkspaceLogs = {
            api = {
              dataCollectionEndpointUrl = azurerm_monitor_data_collection_endpoint.this.logs_ingestion_endpoint
              dataCollectionRule        = azapi_resource.exporters["custom_syslog_table"].output.immutable_id
              schema = {
                recordMap = [
                  { from = "attributes.TimeGenerated", to = "TimeGenerated" },
                  { from = "attributes.Facility", to = "Facility" },
                  { from = "attributes.FooColumn", to = "FooColumn" },
                ]
              }
              stream = "Custom-SyslogTable_CL"
            }
          }
          name = "custom-syslog-table-exporter"
          type = "AzureMonitorWorkspaceLogs"
        },
        {
          azureMonitorWorkspaceLogs = {
            api = {
              dataCollectionEndpointUrl = azurerm_monitor_data_collection_endpoint.this.logs_ingestion_endpoint
              dataCollectionRule        = azapi_resource.exporters["secure_production"].output.immutable_id
              schema = {
                recordMap = [
                  { from = "severity_text", to = "SeverityText" },
                  { from = "body", to = "Body" },
                  { from = "time_unix_nano", to = "TimeGenerated" },
                  { from = "attributes.ServiceName", to = "ServiceName" },
                  { from = "attributes.SecurityLevel", to = "SecurityLevel" },
                  { from = "attributes.CertificateSource", to = "CertificateSource" },
                ]
              }
              stream = "Custom-SecureProductionLogs_CL"
            }
          }
          name = "secure-production-exporter"
          type = "AzureMonitorWorkspaceLogs"
        },
      ]
      processors = [
        {
          batch = {
            timeout   = 300000
            batchSize = 8192
          }
          name = "batch-processor1"
          type = "Batch"
        },
        {
          name = "transform-language1"
          transformLanguage = {
            transformStatement = "source | extend FooColumn = 'bar'"
          }
          type = "TransformLanguage"
        },
        {
          name = "microsoft-cef-transform1"
          type = "MicrosoftCommonSecurityLog"
        },
        {
          name = "cef-additional-transform1"
          transformLanguage = {
            transformStatement = "source | where DeviceVendor == 'myVendor' | extend FooColumn = 'bar'"
          }
          type = "TransformLanguage"
        },
        {
          name = "microsoft-syslog-transform1"
          type = "MicrosoftSyslog"
        },
        {
          name = "syslog-additional-transform1"
          transformLanguage = {
            transformStatement = "source | where Facility == 'daemon'"
          }
          type = "TransformLanguage"
        },
      ]
      receivers = [
        {
          name = "syslog-receiver-udp"
          syslog = {
            allowSkipPriHeader = false
            allowedFormats = [
              "syslogRfc3164",
              "syslogRfc5424",
              "cefRfc3164",
              "cefRfc5424",
              "rawCef",
            ]
            endpoint          = "0.0.0.0:514"
            transportProtocol = "udp"
          }
          type = "Syslog"
        },
        {
          name = "otlp-receiver-mtls"
          otlp = {
            endpoint = "0.0.0.0:4317"
          }
          tlsConfiguration = "byoc-mtls-config"
          type             = "OTLP"
        },
        {
          name = "otlp-receiver-server-tls"
          otlp = {
            endpoint = "0.0.0.0:4318"
          }
          tlsConfiguration = "server-only-tls-config"
          type             = "OTLP"
        },
        {
          name = "otlp-receiver-no-tls"
          otlp = {
            endpoint = "0.0.0.0:4319"
          }
          tlsConfiguration = "dev-disabled-tls"
          type             = "OTLP"
        },
        {
          name = "otlp-receiver-akv"
          otlp = {
            endpoint = "0.0.0.0:4320"
          }
          tlsConfiguration = "akv-mtls-config"
          type             = "OTLP"
        },
      ]
      # maxInstancesPerHost = 1 (in executionPlacement.distribution above)
      # enforces one replica per node via pod anti-affinity. This test
      # cluster currently has one AKS node, so replicas beyond 1 can never
      # schedule and stay Pending forever (documented common issue, fix is to
      # reduce replicas to the number of eligible nodes):
      # https://github.com/MicrosoftDocs/azure-monitor-docs/blob/main/articles/azure-monitor/data-collection/pipeline-pod-placement.md#common-issues
      replicas = 1
      service = {
        persistence = {
          persistentVolumeName = "my-pv"
        }
        pipelines = [
          {
            exporters  = ["custom-table-exporter"]
            name       = "SyslogRawPipeline"
            processors = ["batch-processor1"]
            receivers  = ["syslog-receiver-udp"]
            type       = "Logs"
          },
          {
            exporters  = ["custom-cef-table-exporter"]
            name       = "SyslogCEFStandardPipeline"
            processors = ["microsoft-cef-transform1"]
            receivers  = ["syslog-receiver-udp"]
            type       = "Logs"
          },
          {
            exporters  = ["custom-syslog-table-exporter"]
            name       = "SyslogStandardPipeline"
            processors = ["microsoft-syslog-transform1", "syslog-additional-transform1"]
            receivers  = ["syslog-receiver-udp"]
            type       = "Logs"
          },
          {
            exporters  = ["otlp-custom-table-exporter"]
            name       = "OTLPWithTransformPipeline"
            processors = ["transform-language1"]
            receivers  = ["otlp-receiver-mtls"]
            type       = "Logs"
          },
          {
            exporters  = ["secure-production-exporter"]
            name       = "OTLPServerTLSPipeline"
            processors = ["batch-processor1"]
            receivers  = ["otlp-receiver-server-tls"]
            type       = "Logs"
          },
          {
            exporters  = ["otlp-custom-table-exporter"]
            name       = "OTLPNoTLSPipeline"
            processors = ["batch-processor1"]
            receivers  = ["otlp-receiver-no-tls"]
            type       = "Logs"
          },
          {
            exporters  = ["secure-production-exporter"]
            name       = "OTLPAkvPipeline"
            processors = ["batch-processor1"]
            receivers  = ["otlp-receiver-akv"]
            type       = "Logs"
          },
        ]
      }
      tlsConfigurations = [
        {
          clientCa = {
            location    = "client-ca-bundle"
            subLocation = "ca.crt"
            type        = "kubernetesSecret"
          }
          mode = "mutualTls"
          name = "byoc-mtls-config"
          tlsCertificate = {
            certificate = {
              location    = "pipeline-tls-cert"
              subLocation = "tls.crt"
              type        = "kubernetesSecret"
            }
            privateKey = {
              location    = "pipeline-tls-cert"
              subLocation = "tls.key"
              type        = "kubernetesSecret"
            }
          }
        },
        {
          mode = "serverOnly"
          name = "server-only-tls-config"
          tlsCertificate = {
            certificate = {
              location    = "server-tls-cert"
              subLocation = "tls.crt"
              type        = "kubernetesSecret"
            }
            privateKey = {
              location    = "server-tls-cert"
              subLocation = "tls.key"
              type        = "kubernetesSecret"
            }
          }
        },
        {
          mode = "disabled"
          name = "dev-disabled-tls"
        },
        {
          clientCa = {
            location    = "akv-synced-client-ca"
            subLocation = "ca.pem"
            type        = "kubernetesSecret"
          }
          mode = "mutualTls"
          name = "akv-mtls-config"
          tlsCertificate = {
            certificate = {
              location    = "akv-synced-tls-cert"
              subLocation = "tls.pem"
              type        = "kubernetesSecret"
            }
            privateKey = {
              location    = "akv-synced-tls-cert"
              subLocation = "tls.pem"
              type        = "kubernetesSecret"
            }
          }
        },
      ]
    }
    tags = local.tags
  }

  schema_validation_enabled = false
  ignore_casing             = false
  ignore_missing_property   = false

  lifecycle {
    ignore_changes = [body, tags]
  }
}

resource "terraform_data" "original_pipeline_properties" {
  input = azapi_resource.pipeline_group.body.properties
}

# Exercise the same in-place mutations as TestAccMonitorPipelineGroup_update.
# Keeping this as a separate resource makes a single apply perform both the
# initial create and the subsequent update against the same ARM resource ID.
resource "azapi_update_resource" "pipeline_group" {
  type        = "Microsoft.Monitor/pipelineGroups@2026-04-01"
  resource_id = azapi_resource.pipeline_group.id

  timeouts {
    create = "2h"
    update = "2h"
  }

  body = {
    tags = {
      environment = "staging"
      updated     = "true"
    }
    properties = {
      executionPlacement = {
        constraints = [
          {
            capability = "high-memory"
            operator   = "Exists"
          },
          {
            capability = "node-type"
            operator   = "NotIn"
            values     = ["low-cpu", "shared"]
          },
        ]
        distribution = {
          maxInstancesPerHost = 1
        }
      }
      exporters = [
        {
          azureMonitorWorkspaceLogs = {
            api = {
              dataCollectionEndpointUrl = azurerm_monitor_data_collection_endpoint.this.logs_ingestion_endpoint
              dataCollectionRule        = azapi_resource.exporters["custom_table"].output.immutable_id
              schema = {
                recordMap = [
                  { from = "body", to = "BodyUpdated" },
                  { from = "severity_text", to = "SeverityText" },
                  { from = "time_unix_nano", to = "TimeGenerated" },
                ]
              }
              stream = "Custom-MyTableRawData_CL"
            }
            persistence = {
              maxStorageUsage = 200
              retentionPeriod = 20
            }
          }
          name = "custom-table-exporter"
          type = "AzureMonitorWorkspaceLogs"
        },
        {
          azureMonitorWorkspaceLogs = {
            api = {
              dataCollectionEndpointUrl = azurerm_monitor_data_collection_endpoint.this.logs_ingestion_endpoint
              dataCollectionRule        = azapi_resource.exporters["otlp_custom_table"].output.immutable_id
              schema = {
                recordMap = [
                  { from = "attributes.FooColumn", to = "FooColumn" },
                  { from = "body", to = "Body" },
                  { from = "time_unix_nano", to = "TimeGenerated" },
                ]
                resourceMap = [
                  { from = "ResourceColumn", to = "ResourceColumnUpdV2" },
                ]
                scopeMap = [
                  { from = "ScopeColumn", to = "ScopeColumnUpdV2" },
                ]
              }
              stream = "Custom-OTLPTable_CL"
            }
          }
          name = "otlp-custom-table-exporter"
          type = "AzureMonitorWorkspaceLogs"
        },
        {
          azureMonitorWorkspaceLogs = {
            api = {
              dataCollectionEndpointUrl = azurerm_monitor_data_collection_endpoint.this.logs_ingestion_endpoint
              dataCollectionRule        = azapi_resource.exporters["secure_production"].output.immutable_id
              schema = {
                recordMap = [
                  { from = "severity_text", to = "SeverityText" },
                  { from = "body", to = "Body" },
                  { from = "time_unix_nano", to = "TimeGenerated" },
                  { from = "attributes.ServiceName", to = "ServiceName" },
                  { from = "attributes.SecurityLevel", to = "SecurityLevel" },
                  { from = "attributes.CertificateSource", to = "CertificateSource" },
                ]
              }
              stream = "Custom-SecureProductionLogs_CL"
            }
          }
          name = "secure-production-exporter"
          type = "AzureMonitorWorkspaceLogs"
        },
      ]
      processors = [
        {
          batch = {
            timeout   = 150000
            batchSize = 4096
          }
          name = "batch-processor1"
          type = "Batch"
        },
        {
          name = "transform-language1"
          transformLanguage = {
            transformStatement = "source | extend FooColumn = 'baz'"
          }
          type = "TransformLanguage"
        },
        {
          name = "microsoft-syslog-transform1"
          type = "MicrosoftSyslog"
        },
      ]
      receivers = [
        {
          name = "syslog-receiver-udp"
          syslog = {
            allowSkipPriHeader = false
            allowedFormats     = ["syslogRfc3164"]
            endpoint           = "0.0.0.0:1514"
            transportProtocol  = "udp"
          }
          type = "Syslog"
        },
        {
          name = "otlp-receiver-mtls"
          otlp = {
            endpoint = "0.0.0.0:4321"
          }
          tlsConfiguration = "byoc-mtls-config"
          type             = "OTLP"
        },
        {
          name = "syslog-receiver-secondary"
          syslog = {
            allowedFormats = ["all"]
            endpoint       = "0.0.0.0:6514"
          }
          type = "Syslog"
        },
      ]
      replicas = 2
      service = {
        persistence = {
          persistentVolumeName = "my-pv"
        }
        pipelines = [
          {
            exporters  = ["custom-table-exporter", "otlp-custom-table-exporter"]
            name       = "SyslogUpdatedPipeline"
            processors = ["batch-processor1", "microsoft-syslog-transform1"]
            receivers  = ["syslog-receiver-udp", "syslog-receiver-secondary"]
            type       = "Logs"
          },
          {
            exporters  = ["otlp-custom-table-exporter"]
            name       = "OTLPUpdatedPipeline"
            processors = ["transform-language1"]
            receivers  = ["otlp-receiver-mtls"]
            type       = "Logs"
          },
        ]
      }
      tlsConfigurations = [
        {
          clientCa = {
            location    = "client-ca-bundle"
            subLocation = "ca.crt"
            type        = "kubernetesSecret"
          }
          mode = "mutualTls"
          name = "byoc-mtls-config"
          tlsCertificate = {
            certificate = {
              location    = "pipeline-tls-cert"
              subLocation = "tls.crt"
              type        = "kubernetesSecret"
            }
            privateKey = {
              location    = "pipeline-tls-cert"
              subLocation = "tls.key"
              type        = "kubernetesSecret"
            }
          }
        },
        {
          clientCa = {
            location    = "client-ca-bundle"
            subLocation = "ca.crt"
            type        = "kubernetesSecret"
          }
          mode = "mutualTls"
          name = "server-only-tls-config"
          tlsCertificate = {
            certificate = {
              location    = "server-tls-cert-updated"
              subLocation = "tls-updated.crt"
              type        = "kubernetesConfigMap"
            }
            privateKey = {
              location    = "server-tls-key-updated"
              subLocation = "tls-updated.key"
              type        = "kubernetesSecret"
            }
          }
        },
      ]
    }
  }

  ignore_casing           = false
  ignore_missing_property = false

  depends_on = [terraform_data.cluster_secrets, terraform_data.original_pipeline_properties]

  lifecycle {
    ignore_changes = [body]
  }
}

# Restore the original create configuration after the forward update. This
# exercises the reverse update path against the same pipeline group without
# duplicating the complete body above.
resource "azapi_update_resource" "pipeline_group_rollback" {
  type        = "Microsoft.Monitor/pipelineGroups@2026-04-01"
  resource_id = azapi_resource.pipeline_group.id

  timeouts {
    create = "2h"
    update = "2h"
  }

  body = {
    tags = local.tags
    properties = merge(terraform_data.original_pipeline_properties.output, {
      tlsConfigurations = [
        for tls_configuration in terraform_data.original_pipeline_properties.output.tlsConfigurations :
        merge(tls_configuration, {
          clientCa = try(tls_configuration.clientCa, null)
        })
      ]
    })
  }

  ignore_casing           = false
  ignore_missing_property = false

  depends_on = [azapi_update_resource.pipeline_group]
}

variable "removal_probe" {
  description = "Optional one-field API removal probe."
  type        = string
  default     = "none"

  validation {
    condition = contains([
      "none",
      "tags",
      "tags_empty",
      "tags_one",
      "tags_null",
      "constraints",
      "exporters",
      "processors",
      "receivers",
      "pipelines",
      "pipelines_empty",
      "tls_configurations",
    ], var.removal_probe)
    error_message = "Unsupported removal probe."
  }
}

variable "removal_probe_method" {
  description = "HTTP method used by the removal probe."
  type        = string
  default     = "put"

  validation {
    condition     = contains(["put", "patch"], var.removal_probe_method)
    error_message = "Removal probe method must be put or patch."
  }
}

locals {
  removal_probe_bodies = {
    tags = {
      tags = local.tags
    }
    tags_empty = {
      tags = {}
    }
    tags_one = {
      tags = {
        environment = "test"
      }
    }
    tags_null = {
      tags = merge(local.tags, { updated = null })
    }
    constraints = {
      properties = {
        executionPlacement = {
          constraints  = []
          distribution = terraform_data.original_pipeline_properties.output.executionPlacement.distribution
        }
      }
    }
    exporters = {
      properties = merge(terraform_data.original_pipeline_properties.output, {
        exporters = [
          for exporter in terraform_data.original_pipeline_properties.output.exporters : exporter
          if exporter.name != "custom-cef-table-exporter"
        ]
        service = merge(terraform_data.original_pipeline_properties.output.service, {
          pipelines = [
            for pipeline in terraform_data.original_pipeline_properties.output.service.pipelines : pipeline
            if pipeline.name != "SyslogCEFStandardPipeline"
          ]
        })
      })
    }
    processors = {
      properties = merge(terraform_data.original_pipeline_properties.output, {
        processors = [
          for processor in terraform_data.original_pipeline_properties.output.processors : processor
          if processor.name != "cef-additional-transform1"
        ]
      })
    }
    receivers = {
      properties = merge(terraform_data.original_pipeline_properties.output, {
        receivers = [
          for receiver in terraform_data.original_pipeline_properties.output.receivers : receiver
          if receiver.name != "otlp-receiver-no-tls"
        ]
        service = merge(terraform_data.original_pipeline_properties.output.service, {
          pipelines = [
            for pipeline in terraform_data.original_pipeline_properties.output.service.pipelines : pipeline
            if pipeline.name != "OTLPNoTLSPipeline"
          ]
        })
      })
    }
    pipelines = {
      properties = merge(terraform_data.original_pipeline_properties.output, {
        service = merge(terraform_data.original_pipeline_properties.output.service, {
          pipelines = [
            for pipeline in terraform_data.original_pipeline_properties.output.service.pipelines : pipeline
            if pipeline.name != "OTLPAkvPipeline"
          ]
        })
      })
    }
    pipelines_empty = {
      properties = merge(terraform_data.original_pipeline_properties.output, {
        service = merge(terraform_data.original_pipeline_properties.output.service, {
          pipelines = []
        })
      })
    }
    tls_configurations = {
      properties = merge(terraform_data.original_pipeline_properties.output, {
        receivers = [
          for receiver in terraform_data.original_pipeline_properties.output.receivers : receiver
          if receiver.name != "otlp-receiver-no-tls"
        ]
        service = merge(terraform_data.original_pipeline_properties.output.service, {
          pipelines = [
            for pipeline in terraform_data.original_pipeline_properties.output.service.pipelines : pipeline
            if pipeline.name != "OTLPNoTLSPipeline"
          ]
        })
        tlsConfigurations = [
          for tls_configuration in terraform_data.original_pipeline_properties.output.tlsConfigurations : tls_configuration
          if tls_configuration.name != "dev-disabled-tls"
        ]
      })
    }
  }
}

resource "azapi_update_resource" "removal_probe" {
  count = var.removal_probe == "none" || var.removal_probe_method != "put" ? 0 : 1

  type        = "Microsoft.Monitor/pipelineGroups@2026-04-01"
  resource_id = azapi_resource.pipeline_group.id
  body        = local.removal_probe_bodies[var.removal_probe]

  timeouts {
    create = "2h"
    update = "2h"
  }

  ignore_casing           = false
  ignore_missing_property = false

  depends_on = [azapi_update_resource.pipeline_group_rollback]
}

resource "azapi_resource_action" "removal_probe_patch" {
  count = var.removal_probe == "none" || var.removal_probe_method != "patch" ? 0 : 1

  type        = "Microsoft.Monitor/pipelineGroups@2026-04-01"
  resource_id = azapi_resource.pipeline_group.id
  action      = ""
  method      = "PATCH"
  body        = local.removal_probe_bodies[var.removal_probe]

  response_export_values = ["*"]

  timeouts {
    create = "2h"
  }

  depends_on = [azapi_update_resource.pipeline_group_rollback]
}