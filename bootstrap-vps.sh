#!/bin/bash
# Prepara el VPS de Carlos VPN (Ubuntu/Debian). Ejecutar como root, una sola vez:
#   bash bootstrap-vps.sh "ssh-ed25519 AAAA... deploy-github"
# El argumento es la CLAVE PÚBLICA con la que GitHub Actions entrará como usuario "deploy".
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Ejecuta como root"; exit 1; }
PUB="${1:-}"
[[ "$PUB" == ssh-* ]] || { echo "Uso: bash bootstrap-vps.sh \"ssh-ed25519 AAAA... comentario\""; exit 1; }
DIR=/opt/carlosvpn

echo "== [1/6] Paquetes y actualizaciones automáticas =="
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq && apt-get -y -qq install curl ufw unattended-upgrades ca-certificates >/dev/null

echo "== [2/6] Docker =="
command -v docker >/dev/null || curl -fsSL https://get.docker.com | sh
systemctl enable --now docker

echo "== [3/6] Usuario deploy =="
id deploy &>/dev/null || adduser --disabled-password --gecos "" deploy
usermod -aG docker deploy
install -d -m 700 -o deploy -g deploy /home/deploy/.ssh
grep -qxF "$PUB" /home/deploy/.ssh/authorized_keys 2>/dev/null || echo "$PUB" >> /home/deploy/.ssh/authorized_keys
chown deploy:deploy /home/deploy/.ssh/authorized_keys; chmod 600 /home/deploy/.ssh/authorized_keys

echo "== [4/6] Carpeta del proyecto =="
install -d -m 750 -o deploy -g deploy $DIR $DIR/backups

echo "== [5/6] Firewall (SSH 22, 80, 443) =="
ufw default deny incoming >/dev/null; ufw default allow outgoing >/dev/null
ufw allow 22/tcp >/dev/null; ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null
ufw --force enable >/dev/null
# Nota: Docker publica puertos saltándose ufw. Por eso el compose solo publica 80 y 443 (Caddy).

echo "== [6/6] Copia diaria de MongoDB (03:15) =="
cat > /etc/cron.d/carlosvpn-backup <<CRON
15 3 * * * deploy cd $DIR && ./backup.sh >> $DIR/backups/backup.log 2>&1
CRON

echo
echo "LISTO. Siguientes pasos:"
echo " 1. Copia docker-compose.yml, Caddyfile, backup.sh, restore.sh, backup-lib.sh y .env a $DIR (como usuario deploy)."
echo " 2. chmod +x $DIR/backup.sh $DIR/restore.sh  y rellena $DIR/.env (ver .env.example)."
echo " 3. DNS: registro A  vpn.carlosvm.me -> $(curl -s https://api.ipify.org || echo esta-IP)"
echo " 4. Prueba la llave:  ssh deploy@$(curl -s https://api.ipify.org || echo IP)"
echo " Recomendado después: mover SSH a un puerto alto y desactivar contraseñas (hazlo tú, para no quedarte fuera)."
