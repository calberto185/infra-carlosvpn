#!/bin/bash
# Funciones compartidas por backup.sh y restore.sh. No se ejecuta directamente.

# Lee CLAVE de .env ignorando comentarios al final de la línea (" # ...").
env_get() { { grep -E "^$1=" .env 2>/dev/null || true; } | head -1 | cut -d= -f2- | sed 's/[[:space:]]\+#.*$//; s/[[:space:]]*$//'; }

R2_ACCOUNT_ID="$(env_get R2_ACCOUNT_ID)"
R2_ACCESS_KEY_ID="$(env_get R2_ACCESS_KEY_ID)"
R2_SECRET_ACCESS_KEY="$(env_get R2_SECRET_ACCESS_KEY)"
R2_BUCKET="$(env_get R2_BUCKET)"
BACKUP_PASSPHRASE="$(env_get BACKUP_PASSPHRASE)"
R2_PREFIX="mongo"
RCLONE_IMAGE="rclone/rclone:1.68.2"

# ¿Está configurada la copia externa? (las cinco variables deben existir)
r2_enabled() {
  [ -n "$R2_ACCOUNT_ID" ] && [ -n "$R2_ACCESS_KEY_ID" ] && [ -n "$R2_SECRET_ACCESS_KEY" ] && [ -n "$R2_BUCKET" ] && [ -n "$BACKUP_PASSPHRASE" ]
}

# rclone dentro de Docker (sin instalar nada en el VPS). Las claves pasan por entorno, no por argumentos.
# Monta ./backups en /data para subir o bajar archivos.
rclone_r2() {
  export RCLONE_CONFIG_R2_TYPE=s3 RCLONE_CONFIG_R2_PROVIDER=Cloudflare RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true
  export RCLONE_CONFIG_R2_ENDPOINT="https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com"
  export RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
  docker run --rm -v "$PWD/backups:/data" \
    -e RCLONE_CONFIG_R2_TYPE -e RCLONE_CONFIG_R2_PROVIDER -e RCLONE_CONFIG_R2_NO_CHECK_BUCKET \
    -e RCLONE_CONFIG_R2_ENDPOINT -e RCLONE_CONFIG_R2_ACCESS_KEY_ID -e RCLONE_CONFIG_R2_SECRET_ACCESS_KEY \
    "$RCLONE_IMAGE" "$@"
}

encrypt_file() { BACKUP_PASSPHRASE="$BACKUP_PASSPHRASE" openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -pass env:BACKUP_PASSPHRASE -in "$1" -out "$2"; }
decrypt_file() { BACKUP_PASSPHRASE="$BACKUP_PASSPHRASE" openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass env:BACKUP_PASSPHRASE -in "$1" -out "$2"; }
