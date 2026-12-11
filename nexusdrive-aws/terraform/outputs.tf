output "efs_file_system_id" {
  value = aws_efs_file_system.this.id
}

output "efs_access_point_id" {
  value = aws_efs_access_point.app.id
}

output "rds_address" {
  description = "DB hostname (no port)"
  value       = aws_db_instance.this.address
}

output "rds_port" {
  value = aws_db_instance.this.port
}

output "rds_secret_arn" {
  description = "Secrets Manager secret holding the DB master password"
  value       = aws_db_instance.this.master_user_secret[0].secret_arn
}

output "private_subnets_used" {
  value = data.aws_subnets.private.ids
}

output "ssm_interface_endpoint_ids" {
  description = "Private Systems Manager interface endpoint IDs, keyed by service."
  value       = { for service, endpoint in aws_vpc_endpoint.ssm : service => endpoint.id }
}

output "ssm_endpoint_security_group_id" {
  description = "Security group protecting the private Systems Manager endpoints."
  value       = aws_security_group.ssm_endpoints.id
}
