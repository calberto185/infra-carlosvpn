# Infraestructura de Carlos VPN — VPS 94.237.115.71

Un solo VPS con Docker: Caddy (TLS), MongoDB y el backend (que incluye el agregador). El frontend y los bots se añaden después descomentando sus bloques en `docker-compose.yml`.

## Puesta en marcha (una vez)

1. **DNS (GoDaddy):** registro A `vpn` → `94.237.115.71`. Si había uno antiguo (`web` o `vpn` hacia 5.22.221.8), reemplázalo. TTL bajo (300) al principio.
2. **Llave de despliegue (en tu Mac):**
   ```
   ssh-keygen -t ed25519 -f ~/.ssh/carlosvpn_deploy -C deploy-github -N ""
   ```
   - `carlosvpn_deploy.pub` → se entrega al VPS.
   - `carlosvpn_deploy` (privada) → va al secreto `VPS_SSH_KEY` de GitHub. Nunca a un repo ni a un chat.
3. **Preparar el VPS (como root):**
   ```
   scp infra/bootstrap-vps.sh root@94.237.115.71:/root/
   ssh root@94.237.115.71 'bash /root/bootstrap-vps.sh "$(cat)"' < ~/.ssh/carlosvpn_deploy.pub
   ```
4. **Subir la configuración (como usuario deploy):**
   ```
   scp -i ~/.ssh/carlosvpn_deploy infra/docker-compose.yml infra/Caddyfile infra/backup.sh infra/.env.example deploy@94.237.115.71:/opt/carlosvpn/
   ssh -i ~/.ssh/carlosvpn_deploy deploy@94.237.115.71
   cd /opt/carlosvpn && mv .env.example .env && chmod 600 .env && chmod +x backup.sh
   # rellena .env: MONGO_ROOT_PASSWORD (openssl rand -hex 24) y ENCRYPTION_KEY (openssl rand -hex 32)
   ```
   Guarda `ENCRYPTION_KEY` en un lugar seguro: sin ella no se pueden descifrar los tokens de los paneles.
5. **GitHub, repo `backend-carlosvpn`:**
   - Settings → Secrets and variables → Actions: `VPS_HOST` = `94.237.115.71`, `VPS_USER` = `deploy`, `VPS_SSH_KEY` = contenido de la llave privada.
   - Settings → Actions → General → Workflow permissions: activar "Allow GitHub Actions to create and approve pull requests".
6. **Rama prod-VPN (una vez):** `git push origin master:prod-VPN`
7. **Subir los workflows:** copia `.github/workflows/` al repo, `git add`, `git commit`, `git push`. El push a master abre un PR `master → prod-VPN`. Al hacer merge se ejecutan pruebas, se construye la imagen en GHCR y se despliega.
8. **Comprobar:** `https://vpn.carlosvm.me/health` debe responder `{"ok":true,...}`.

## Probar la alcanzabilidad desde Rusia
Esta IP es del rango 94.237.x.x, el mismo donde cayeron nodos anteriores. Antes de dar enlaces a clientes, prueba TCP 443 (no ping) desde nodos rusos en check-host.net y abre `/health` con `curl`. Si se bloquea, el agregador es un contenedor independiente y se puede mover a otro VPS o dominio.

## Mantenimiento
- Copia de MongoDB: diaria a las 03:15 en `/opt/carlosvpn/backups` (7 días). **Falta enviarla fuera del VPS.**
- Revertir una versión: `BACKEND_TAG=<sha-anterior> docker compose up -d backend`.
- Logs: `docker compose logs -f backend`.
- Docker publica puertos sin pasar por ufw; por eso solo Caddy publica puertos (80 y 443).
# infra-carlosvpn
