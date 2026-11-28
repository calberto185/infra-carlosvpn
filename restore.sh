#!/bin/bash
# Restaura MongoDB desde una copia. Uso:
#   ./restore.sh latest-r2            última copia de R2 (descarga y descifra)
#   ./restore.sh backups/mongo-XXXX.archive.gz     copia local
#   ./restore.sh <archivo>.enc        copia cifrada ya descargada
# Sin --yes solo muestra lo que haría. Con --yes REEMPLAZA los datos actuales (--drop).
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
# shellcheck source=backup-lib.sh
. ./backup-lib.sh
SRC="${1:-}"; YES="${2:-}"
[ -n "$SRC" ] || { sed -n '2,7p' "$0"; exit 1; }
mkdir -p backups
DL=""; DEC=""
cleanup() { rm -f ${DL:+"$DL"} ${DEC:+"$DEC"}; }
trap cleanup EXIT

if [ "$SRC" = "latest-r2" ]; then
  r2_enabled || { echo "R2 no está configurado en .env"; exit 1; }
  NAME="$(rclone_r2 lsf "R2:$R2_BUCKET/$R2_PREFIX" | sort | tail -1)"
  [ -n "$NAME" ] || { echo "No hay copias en R2"; exit 1; }
  echo "Última copia en R2: $NAME"
  rclone_r2 copyto "R2:$R2_BUCKET/$R2_PREFIX/$NAME" "/data/restore-$NAME"
  SRC="backups/restore-$NAME"; DL="$SRC"
fi
[ -f "$SRC" ] || { echo "No existe $SRC"; exit 1; }

FILE="$SRC"
if [[ "$SRC" == *.enc ]]; then
  [ -n "$BACKUP_PASSPHRASE" ] || { echo "Falta BACKUP_PASSPHRASE en .env"; exit 1; }
  FILE="${SRC%.enc}.dec.tmp"; DEC="$FILE"
  decrypt_file "$SRC" "$FILE" || { echo "No se pudo descifrar: ¿BACKUP_PASSPHRASE correcta?"; exit 1; }
fi
gzip -t "$FILE" || { echo "El archivo no es una copia válida"; exit 1; }

if [ "$YES" != "--yes" ]; then
  echo "Copia válida: $FILE ($(du -h "$FILE" | cut -f1))"
  echo "NO se ha restaurado nada. Para reemplazar los datos actuales: $0 $1 --yes"
  exit 0
fi
docker compose exec -T mongo sh -c 'mongorestore -u root -p "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin --archive --gzip --drop' < "$FILE"
echo "Restauración completada. Reinicia el backend: docker compose restart backend"
