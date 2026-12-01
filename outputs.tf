output "eip_address" {
  description = "Public EIP address in front of the NAT gateway (entry point of the deployment)."
  value       = huaweicloud_vpc_eip.eip.address
}

output "ecs_private_ip" {
  description = "Private IP address of the ECS running liteLLM."
  value       = huaweicloud_compute_instance.litellm.network[0].fixed_ip_v4
}

output "ecs_availability_zone" {
  description = "Availability zone where the ECS was deployed."
  value       = local.availability_zone
}

output "ecs_image" {
  description = "Ubuntu public image used by the ECS."
  value       = local.selected_image.name
}

output "nat_gateway_id" {
  description = "ID of the public NAT gateway."
  value       = huaweicloud_nat_gateway.nat.id
}

output "access_info" {
  description = "Endpoints and first steps once the deployment is ready."
  value       = <<-EOT
  Wait ~10 minutes for the bootstrap to complete (log on the ECS: /var/log/litellm-bootstrap.log), then:

  Admin UI:   http://${huaweicloud_vpc_eip.eip.address}:4000/ui
              login with "${var.litellm_ui_username}" and the litellm_ui_password
              from your tfvars (not the master key)
  API:        http://${huaweicloud_vpc_eip.eip.address}:4000/v1/chat/completions
  Health:     http://${huaweicloud_vpc_eip.eip.address}:4000/health/liveliness

  SSH (only from ${var.allowed_source_ip}): ssh root@${huaweicloud_vpc_eip.eip.address}

  Traffic flow:
    client -> EIP ${huaweicloud_vpc_eip.eip.address} -> NAT gateway (DNAT, TCP 4000) -> liteLLM on the ECS
    liteLLM -> NAT gateway (SNAT) -> Huawei Cloud MaaS models -> back the same way

  LiteLLM configuration: /opt/litellm/config.yaml
  Bootstrap log:         /var/log/litellm-bootstrap.log
  EOT
}
