#!/bin/bash
# Copia diaria de MongoDB. Se instala en cron con bootstrap-vps.sh.
set -euo pipefail
cd /opt/carlosvpn
mkdir -p backups
F="backups/mongo-$(date +%Y%m%d-%H%M).archive.gz"
docker compose exec -T mongo sh -c 'mongodump -u root -p "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin --archive --gzip' > "$F"
find backups -name 'mongo-*.archive.gz' -mtime +7 -delete
echo "OK $F ($(du -h "$F" | cut -f1))"
# PENDIENTE: copiar $F fuera del VPS (rclone/S3/otro servidor). Una copia en el mismo disco no es respaldo suficiente.
