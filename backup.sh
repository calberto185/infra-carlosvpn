#!/bin/bash
# Copia diaria de MongoDB (cron 03:15, instalada por bootstrap-vps.sh).
#  1) Volcado local en backups/ (7 días).
#  2) Si R2 está configurado: se cifra y se sube a Cloudflare R2 (30 días) y se verifica el tamaño.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
# shellcheck source=backup-lib.sh
. ./backup-lib.sh
mkdir -p backups

# Avisa del resultado a la vigilancia del backend (panel → Estado del sistema). Si el backend no responde, no pasa nada.
report() {
  docker compose exec -T -e B_OK="$1" -e B_DETAIL="$2" backend node -e 'fetch("http://127.0.0.1:3000/api/bot/monitor/beat",{method:"POST",headers:{"content-type":"application/json","x-service-key":process.env.BOT_API_KEY},body:JSON.stringify({name:"backup",ok:process.env.B_OK==="1",detail:process.env.B_DETAIL})}).then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))' >/dev/null 2>&1 || true
}
trap 'rc=$?; [ $rc -eq 0 ] || report 0 "backup.sh terminó con error (código $rc); revisa backups/backup.log"' EXIT

TS="$(date +%Y%m%d-%H%M)"
F="backups/mongo-$TS.archive.gz"
docker compose exec -T mongo sh -c 'mongodump -u root -p "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin --archive --gzip' > "$F"
gzip -t "$F" || { echo "ERROR: el volcado $F está corrupto"; rm -f "$F"; exit 1; }
[ "$(stat -c %s "$F")" -gt 100 ] || { echo "ERROR: el volcado $F está vacío"; rm -f "$F"; exit 1; }
find backups -name 'mongo-*.archive.gz' -mtime +7 -delete
echo "OK local $F ($(du -h "$F" | cut -f1))"

if ! r2_enabled; then
  echo "AVISO: copia externa NO configurada (faltan variables R2_* o BACKUP_PASSPHRASE en .env). Esta copia solo existe en este VPS." >&2
  report 0 "Solo copia local: R2 no está configurado"
  exit 0
fi

ENC="$F.enc"
encrypt_file "$F" "$ENC"
NAME="$(basename "$ENC")"
rclone_r2 copyto "/data/$NAME" "R2:$R2_BUCKET/$R2_PREFIX/$NAME"
REMOTE_SIZE="$(rclone_r2 lsf --format s "R2:$R2_BUCKET/$R2_PREFIX/$NAME" | tr -d '[:space:]')"
LOCAL_SIZE="$(stat -c %s "$ENC")"
rm -f "$ENC"
if [ "$REMOTE_SIZE" != "$LOCAL_SIZE" ]; then
  echo "ERROR: la copia en R2 no coincide (local $LOCAL_SIZE bytes, R2 ${REMOTE_SIZE:-nada})" >&2
  exit 1
fi
rclone_r2 delete "R2:$R2_BUCKET/$R2_PREFIX" --min-age 30d
echo "OK R2 $R2_BUCKET/$R2_PREFIX/$NAME ($LOCAL_SIZE bytes, cifrada)"
report 1 "OK R2 $NAME ($((LOCAL_SIZE / 1024)) KB, cifrada)"
