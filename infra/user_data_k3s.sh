#!/bin/bash
# Arranque del nodo de k3s del APF3.
#
# Hace DOS cosas:
#   1. Monta el EBS en /mnt/pgdata (logica heredada de user_data_data.sh del
#      APF2, que ya estaba probada).
#   2. Deja la instancia lista para instalar k3s.
#
# La instalacion de k3s NO esta aqui todavia a proposito: el reparto manda
# instalarlo primero a mano por SSM, anotar los comandos que funcionaron, y
# recien entonces pegarlos en la seccion marcada al final. Escribirlo a ciegas
# es la forma mas rapida de perder una tarde depurando un arranque.
#
# Todo queda en /var/log/user-data.log para poder revisarlo por SSM.
exec > >(tee -a /var/log/user-data.log) 2>&1
set -x

dnf update -y

# Docker NO se instala: k3s trae su propio containerd embebido y dos runtimes
# en una t3.medium solo gastan disco y confunden.

# --- Volumen de datos para PostgreSQL ---
# En instancias Nitro el disco real es /dev/nvmeXn1; Amazon Linux crea el
# symlink /dev/sdf. El attachment puede tardar en completarse tras el boot.
DISPOSITIVO=/dev/sdf
PUNTO_MONTAJE=/mnt/pgdata

for _ in $(seq 1 60); do
  [ -e "$DISPOSITIVO" ] && break
  sleep 3
done

if [ ! -e "$DISPOSITIVO" ]; then
  echo "ERROR: el volumen $DISPOSITIVO nunca aparecio. Nada que montar."
  exit 0
fi

REAL=$(readlink -f "$DISPOSITIVO")

# Formatear SOLO si no tiene sistema de archivos. Nunca se reformatea un disco
# con datos: asi un reinicio o un re-apply no borra la base de datos.
if ! blkid "$REAL" >/dev/null 2>&1; then
  echo "Volumen vacio, creando sistema de archivos XFS"
  mkfs -t xfs "$REAL"
else
  echo "El volumen ya tiene sistema de archivos, se conserva"
fi

mkdir -p "$PUNTO_MONTAJE"

# Montaje por UUID: sobrevive a cambios de nombre de dispositivo.
# 'nofail' evita que un volumen ausente impida arrancar la instancia.
UUID=$(blkid -s UUID -o value "$REAL")
if ! grep -q "$UUID" /etc/fstab; then
  echo "UUID=$UUID $PUNTO_MONTAJE xfs defaults,nofail 0 2" >> /etc/fstab
fi
mount -a

# Directorio donde el provisioner local-path de k3s guardara los volumenes.
# Sin esto, local-path usa /var/lib/rancher/k3s/storage, que esta en el DISCO
# RAIZ: el PVC de PostgreSQL acabaria ahi y este EBS se quedaria vacio sin que
# nadie lo note. Reapuntarlo es parte de la configuracion de k3s (area 1).
mkdir -p "$PUNTO_MONTAJE/storage"

echo "Volumen listo en $PUNTO_MONTAJE:"
df -h "$PUNTO_MONTAJE"

# ===================================================================
# k3s — PENDIENTE
#
# Pegar aqui los comandos verificados a mano por SSM. Guion de la sesion:
#
#   1. sudo dnf install -y iptables   (k3s lo necesita en AL2023)
#   2. curl -sfL https://get.k3s.io | sh -
#   3. sudo kubectl get nodes          (debe salir Ready)
#   4. Reapuntar local-path a /mnt/pgdata/storage editando el ConfigMap
#      local-path-config en kube-system, y reiniciar su deployment.
#   5. sudo cat /etc/rancher/k3s/k3s.yaml   -> kubeconfig para el tunel SSM
#
# Anotar la salida de cada paso antes de pegarlo aqui.
# ===================================================================
