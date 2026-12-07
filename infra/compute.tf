# Cómputo del laboratorio: una EC2 de aplicación y una de datos, ambas en
# subredes privadas y sin IP pública. El acceso es por SSM Session Manager.

data "aws_ssm_parameter" "al2023" {
  count = var.enable_compute && var.ami_id == "" ? 1 : 0

  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

locals {
  selected_ami = var.ami_id != "" ? var.ami_id : (var.enable_compute ? data.aws_ssm_parameter.al2023[0].value : "")
}

# --- Rol IAM que permite el acceso por SSM sin abrir SSH ---

resource "aws_iam_role" "ec2_ssm" {
  count = var.enable_compute ? 1 : 0

  name_prefix = "finops-ssm-"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm" {
  count = var.enable_compute ? 1 : 0

  role       = aws_iam_role.ec2_ssm[0].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# --- Permisos para el scheduler del area 5 (apagado/encendido automatico) ---
#
# Los CronJobs de k8s/80-cronjob-scheduler.yaml ejecutan el aws-cli DENTRO del
# clúster y toman las credenciales del rol de esta EC2 por IMDS (de ahi el
# hop_limit = 2 de mas abajo). No hay claves de acceso en ninguna parte.
#
# Minimo privilegio: apagar y encender solo se permite sobre instancias que
# lleven LOS DOS tags. La EC2 del k3s recibe Project=finops-demo por el
# default_tags de versions.tf, pero NUNCA Schedule=office-hours, asi que este
# rol no puede apagarse a si mismo ni aunque el filtro del CronJob falle.
#
# La instancia que SI lleva los dos tags es aws_instance.scheduler_demo, mas
# abajo, que existe precisamente para darle un objetivo real al scheduler.
resource "aws_iam_role_policy" "ec2_scheduler" {
  count = var.enable_compute ? 1 : 0

  name_prefix = "finops-scheduler-"
  role        = aws_iam_role.ec2_ssm[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "VerInstancias"
        Effect = "Allow"
        Action = "ec2:DescribeInstances"
        # DescribeInstances no admite permisos por recurso: solo "*". El
        # filtrado por tags lo hace la consulta del CronJob.
        Resource = "*"
      },
      {
        Sid      = "ApagarYEncenderSoloLasDelHorario"
        Effect   = "Allow"
        Action   = ["ec2:StopInstances", "ec2:StartInstances"]
        Resource = "*"
        Condition = {
          StringEquals = {
            "aws:ResourceTag/Project"  = "finops-demo"
            "aws:ResourceTag/Schedule" = "office-hours"
          }
        }
      }
    ]
  })
}

resource "aws_iam_instance_profile" "ec2" {
  count = var.enable_compute ? 1 : 0

  name_prefix = "finops-ec2-"
  role        = aws_iam_role.ec2_ssm[0].name
}

# --- Instancia unica: el nodo de k3s ---
#
# El APF2 usaba dos EC2 (app y data) con Docker Compose. El APF3 corre k3s de
# un solo nodo, asi que aqui hay una sola instancia: elimina el join entre
# nodos, que era el punto mas fragil, y cuesta lo mismo que las dos t3.small
# anteriores.
#
# Va en la subred privada de APP porque su SG no tiene ingress y si egress
# completo: SSM solo necesita salida, y k3s se descarga por el NAT. La subred
# y el SG de DATA siguen definidos en network.tf y security.tf, que son la
# evidencia de red del APF2, pero ya no alojan una instancia propia.

resource "aws_instance" "k3s" {
  count = var.enable_compute ? 1 : 0

  ami                         = local.selected_ami
  instance_type               = var.instance_type
  subnet_id                   = aws_subnet.app[0].id
  vpc_security_group_ids      = [aws_security_group.app[0].id]
  iam_instance_profile        = aws_iam_instance_profile.ec2[0].name
  associate_public_ip_address = false

  # Monta el EBS en /mnt/pgdata y deja la instancia lista para k3s
  user_data                   = file("${path.module}/user_data_k3s.sh")
  user_data_replace_on_change = true

  metadata_options {
    http_tokens = "required"

    # 2 saltos, no el default de 1. Un proceso del host alcanza IMDS en un
    # salto, pero un POD sale por la red del contenedor y consume uno extra:
    # con el default, el aws-cli de los CronJobs del area 5
    # (k8s/80-cronjob-scheduler.yaml) no obtiene credenciales y falla incluso
    # en modo DRY_RUN. http_tokens sigue en "required" (IMDSv2).
    http_put_response_hop_limit = 2
  }

  root_block_device {
    volume_size = var.root_volume_gb
    volume_type = "gp3"
    encrypted   = true
  }

  lifecycle {
    precondition {
      condition     = var.enable_network && var.enable_nat
      error_message = "La EC2 privada necesita enable_network y enable_nat para SSM, paquetes del SO y la descarga de k3s."
    }
  }

  tags = {
    Name = "finops-k3s"
    Role = "k3s-server"
  }
}

# --- Instancia objetivo del scheduler del area 5 (criterio 3) ---
#
# Existe para que los CronJobs de k8s/80-cronjob-scheduler.yaml tengan algo que
# apagar. Sin ella 'describe-instances' con el filtro Schedule=office-hours no
# devuelve nada: los Jobs terminan en exito y no demuestran nada.
#
# Por que no se etiqueta el propio nodo de k3s en su lugar: el CronJob de las
# 20:00 corre DENTRO del cluster, asi que apagaria el host que lo ejecuta, y el
# de las 08:00 desapareceria junto con el cluster. El apagado del nodo de
# control tendria que venir de fuera (EventBridge Scheduler); el scheduler del
# area 5 gobierna instancias de carga, que es lo que esta representa.
#
# No lleva instance profile ni user_data: no necesita hacer nada, solo existir,
# estar etiquetada y cambiar de estado. Tampoco necesita el NAT.
resource "aws_instance" "scheduler_demo" {
  count = var.enable_compute && var.enable_scheduler_demo ? 1 : 0

  ami           = local.selected_ami
  instance_type = "t3.micro" # fijo: es un objetivo inerte, no corre carga

  subnet_id                   = aws_subnet.app[0].id
  vpc_security_group_ids      = [aws_security_group.app[0].id]
  associate_public_ip_address = false

  metadata_options {
    http_tokens = "required" # IMDSv2
  }

  root_block_device {
    volume_size = 8
    volume_type = "gp3"
    encrypted   = true
  }

  tags = {
    Name = "finops-scheduler-demo"
    Role = "scheduler-target"

    # El tag que la hace elegible para el apagado automatico. Es la unica
    # instancia del proyecto que lo lleva.
    Schedule = "office-hours"
  }
}

# --- Disco de datos de PostgreSQL (persistencia tras reinicio) ---

resource "aws_ebs_volume" "postgres" {
  count = var.enable_compute ? 1 : 0

  # Misma AZ que la instancia: un EBS solo se adjunta dentro de su AZ.
  availability_zone = aws_subnet.app[0].availability_zone
  size              = var.data_volume_gb
  type              = "gp3"
  encrypted         = true

  tags = { Name = "finops-postgres-data" }
}

resource "aws_volume_attachment" "postgres" {
  count = var.enable_compute ? 1 : 0

  device_name                    = "/dev/sdf"
  volume_id                      = aws_ebs_volume.postgres[0].id
  instance_id                    = aws_instance.k3s[0].id
  stop_instance_before_detaching = true
}
