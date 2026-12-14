resource_group_name = "kusitms_mate"
location            = "southeastasia"

vnet_name = "mate-vnet"
vnet_cidr = "10.20.0.0/16"

app_subnet_name = "snet-aks"
app_subnet_cidr = "10.20.1.0/24"

db_subnet_name = "snet-postgres"
db_subnet_cidr = "10.20.2.0/24"

postgres_private_dns_zone_name      = "privatelink.postgres.database.azure.com"
postgres_private_dns_zone_link_name = "mate-postgres-private-dns-link"

postgres_server_name           = "mate-postgres"
postgres_database_name         = "mate"
postgres_admin_username        = "mateadmin"
postgres_version               = "16"
postgres_sku_name              = "B_Standard_B1ms"
postgres_storage_mb            = 32768
postgres_backup_retention_days = 7

storage_account_name   = "matestoragedev"
storage_container_name = "mate-images"

# Key Vault 이름
key_vault_name = "kusitms-mate-keyvault"

# 앱(VM)에 부착할 User-assigned MI 이름 
app_managed_identity_name = "mate-app-identity"

kubernetes_vm_admin_username = "azureuser"
kubernetes_vm_ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHCcRTcz5A5nuzXRwadCiwiTC+5qLDx9e9IxY3Dog2EQ mate-k8s"
kubernetes_control_vm_name   = "mate-k8s-control"
kubernetes_worker_vm_name    = "mate-k8s-worker"

kubernetes_control_vm_size  = "Standard_B2ls_v2"  # Intel, 2 vCPU·4GB (2026-12 A안: 모니터링 Grafana Cloud 이전 후 8GB에서 축소, 월 약 -5.2만 원)
kubernetes_worker_vm_size   = "Standard_B2ls_v2"  # Intel, 2 vCPU·4GB (ARM B2pls_v2 전환은 할당량 보류로 대기)
kubernetes_worker_image_sku = "22_04-lts-gen2"    # ARM 전환 시 22_04-lts-arm64

# NSG: SSH(22) — 출발지 Any (*). 보안상 이후 수정
kubernetes_ssh_allow_source_address_prefixes = ["*"]
# NSG: Kube API(6443) — 출발지 Any (*). 보안상 이후 수정
kubernetes_api_allow_source_address_prefixes = ["*"]

# NSG: Ingress Controller NodePort(30080/30443 포함 30000-32767) — FE/API 외부 접근용.
kubernetes_nodeport_allow_source_address_prefixes = ["*"]

