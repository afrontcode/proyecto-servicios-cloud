variable "aws_region" {
  description = "Región de AWS. La SCP de la organización solo permite us-east-2."
  type        = string
  default     = "us-east-2"
}

variable "enable_network" {
  description = "Crea VPC, subredes, IGW y tablas de rutas. Sin costo por sí mismo."
  type        = bool
  default     = false
}

variable "enable_nat" {
  description = "Crea NAT Gateway y su Elastic IP. CUESTA ~0.045 USD/hora aunque las EC2 estén detenidas."
  type        = bool
  default     = false
}

variable "enable_compute" {
  description = "Crea las EC2, el rol IAM y el EBS de datos. Requiere enable_network y enable_nat."
  type        = bool
  default     = false
}

variable "instance_type" {
  description = <<-EOT
    Tipo de instancia de las EC2 del laboratorio.

    El APF3 corre k3s de un solo nodo, que no cabe en t3.micro: necesita
    t3.medium (2 vCPU, 4 GB). Cuesta lo mismo que las dos t3.small del APF2,
    porque ahora es una sola instancia en vez de dos.
  EOT
  type        = string
  default     = "t3.micro"

  validation {
    # Guardarraíl de costo del proyecto: nada por encima de t3.medium, que es
    # el mínimo para k3s. t3.large cuesta el doble y no hace falta.
    condition     = contains(["t3.nano", "t3.micro", "t3.small", "t3.medium"], var.instance_type)
    error_message = "Solo se permiten t3.nano, t3.micro, t3.small y t3.medium."
  }
}

variable "ami_id" {
  description = "AMI fija opcional. Vacío = Amazon Linux 2023 resuelta por SSM."
  type        = string
  default     = ""
}

variable "root_volume_gb" {
  description = "Tamaño del disco raíz de cada EC2, en GB."
  type        = number
  default     = 12
}

variable "data_volume_gb" {
  description = "Tamaño del EBS adicional para los datos de PostgreSQL, en GB."
  type        = number
  default     = 8
}

variable "enable_scheduler_demo" {
  description = <<-EOT
    Crea una t3.micro etiquetada Schedule=office-hours para que los CronJobs
    del área 5 tengan una instancia real que apagar y encender.

    Por qué existe: el nodo de k3s NUNCA lleva ese tag (ver compute.tf), así
    que sin esta instancia 'describe-instances' no devuelve nada y los
    CronJobs terminan en éxito sin haber hecho nada — no hay evidencia del
    criterio 3. Tampoco puede ser el propio nodo: el CronJob de las 20:00
    apagaría el host que lo ejecuta y el de las 08:00 ya no existiría para
    encenderlo.

    Costo: ~0.0104 USD/hora mientras está encendida y ~0.64 USD/mes de disco
    mientras está apagada. Déjala en false salvo durante la demo.
  EOT
  type        = bool
  default     = false
}

variable "budget_limit_usd" {
  description = "Solo informativo: no crea ninguna alarma de presupuesto."
  type        = number
  default     = 10
}
