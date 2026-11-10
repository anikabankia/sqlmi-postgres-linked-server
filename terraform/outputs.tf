output "resource_group" {
  description = "Resource group containing the lab."
  value       = azurerm_resource_group.lab.name
}

output "managed_instance_fqdn" {
  description = "SQL Managed Instance VNet-local endpoint (reachable from inside the VNet only)."
  value       = azurerm_mssql_managed_instance.lab.fqdn
}

output "gateway_vm" {
  description = "SQL Server gateway VM name (RDP via Bastion)."
  value       = module.gateway.name
}

output "gateway_private_ip" {
  description = "Gateway VM private IP; the MI linked server's data source."
  value       = local.gateway_ip
}

output "postgres_fqdn" {
  description = "PostgreSQL Flexible Server FQDN (private DNS)."
  value       = azurerm_postgresql_flexible_server.lab.fqdn
}

output "logins" {
  description = "Usernames for each component. All share admin_password."
  value = {
    gateway_vm_rdp     = var.admin_username
    gateway_sql_admin  = local.sql_admin
    mi_admin           = local.mi_admin
    postgres_admin     = local.pg_admin
    mi_to_gateway_link = local.link_login
  }
}

output "admin_password" {
  description = "Generated password shared by every credential in the lab."
  value       = random_password.admin.result
  sensitive   = true
}

output "next_steps" {
  description = "How to reach the lab and run the demo."
  value       = <<-EOT
    1. Azure portal -> ${module.gateway.name} -> Connect -> Bastion
         User     : ${var.admin_username}
         Password : terraform output -raw admin_password

    2. On the VM, connect SSMS (or sqlcmd) to the Managed Instance:
         Server   : ${azurerm_mssql_managed_instance.lab.fqdn}
         Login    : ${local.mi_admin}  (SQL authentication, same password)

    3. Open sql/demo_queries.sql from this repo and run it
       against database ${local.mi_database}.

    In-guest logs on the VM: C:\sqlmi-pg-demo\gateway_setup.log, C:\sqlmi-pg-demo\mi_link.log
  EOT
}
