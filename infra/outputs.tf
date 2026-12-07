output "vpc_id" {
  description = "ID de la VPC del laboratorio."
  value       = try(aws_vpc.finops[0].id, null)
}

output "app_subnet_id" {
  description = "Subred privada de APP. Es la que debe usar src/seed.py."
  value       = try(aws_subnet.app[0].id, null)
}

output "data_subnet_id" {
  description = "Subred privada de DATA. Definida por la red del APF2; el APF3 no aloja una instancia aqui."
  value       = try(aws_subnet.data[0].id, null)
}

output "public_subnet_ids" {
  description = "Subredes publicas (alojan el NAT Gateway)."
  value       = compact([try(aws_subnet.public_a[0].id, ""), try(aws_subnet.public_b[0].id, "")])
}

output "app_security_group_id" {
  description = "SG de APP. Es el unico origen permitido hacia PostgreSQL."
  value       = try(aws_security_group.app[0].id, null)
}

output "k3s_instance_id" {
  description = "ID de la EC2 que corre k3s. Es el destino del tunel SSM."
  value       = try(aws_instance.k3s[0].id, null)
}

output "scheduler_demo_instance_id" {
  description = "ID de la instancia que apagan y encienden los CronJobs del area 5. null si enable_scheduler_demo = false."
  value       = try(aws_instance.scheduler_demo[0].id, null)
}

output "postgres_ebs_id" {
  description = "ID del volumen EBS de datos de PostgreSQL."
  value       = try(aws_ebs_volume.postgres[0].id, null)
}

output "nat_gateway_id" {
  description = "ID del NAT Gateway. Si no es null, se esta facturando por hora."
  value       = try(aws_nat_gateway.nat[0].id, null)
}
