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
   scp -i ~/.ssh/carlosvpn_deploy infra/docker-compose.yml infra/Caddyfile infra/backup.sh infra/restore.sh infra/backup-lib.sh infra/.env.example deploy@94.237.115.71:/opt/carlosvpn/
   ssh -i ~/.ssh/carlosvpn_deploy deploy@94.237.115.71
   cd /opt/carlosvpn && mv .env.example .env && chmod 600 .env && chmod +x backup.sh restore.sh
   # rellena .env: MONGO_ROOT_PASSWORD (openssl rand -hex 24) y ENCRYPTION_KEY (openssl rand -hex 32)
   ```
   Guarda `ENCRYPTION_KEY` en un lugar seguro: sin ella no se pueden descifrar los tokens de los paneles.
5. **GitHub, repo `backend-carlosvpn`:**
   - Settings → Secrets and variables → Actions: `VPS_HOST` = `94.237.115.71`, `VPS_USER` = `deploy`, `VPS_SSH_KEY` = contenido de la llave privada.
   - Settings → Actions → General → Workflow permissions: activar "Allow GitHub Actions to create and approve pull requests".
6. **Rama prod-VPN (una vez):** `git push origin master:prod-VPN`
7. **Workflows:** la lógica vive aquí, en `.github/workflows/` de este repo (reutilizable). Cada repo solo copia una plantilla de `templates/` (ver "Checklist para un repo nuevo"). El push a master abre un PR `master → prod-VPN`. Al hacer merge se ejecutan pruebas, se construye la imagen en GHCR y se despliega.
8. **Comprobar:** `https://vpn.carlosvm.me/health` debe responder `{"ok":true,...}`.

## Probar la alcanzabilidad desde Rusia
Esta IP es del rango 94.237.x.x, el mismo donde cayeron nodos anteriores. Antes de dar enlaces a clientes, prueba TCP 443 (no ping) desde nodos rusos en check-host.net y abre `/health` con `curl`. Si se bloquea, el agregador es un contenedor independiente y se puede mover a otro VPS o dominio.

## Checklist para un repo nuevo (frontend, bot Telegram, bot WhatsApp)
1. Crear el repo en GitHub con ramas `master` y `prod-VPN` (`git push origin master:prod-VPN`).
2. Settings → Secrets and variables → Actions: `VPS_HOST`, `VPS_USER`, `VPS_SSH_KEY` (mismos valores que el backend).
3. Settings → Actions → General → Workflow permissions → activar **Allow GitHub Actions to create and approve pull requests** y pulsar Save.
4. Copiar `templates/promote.yml` a `.github/workflows/promote.yml`, y crear `deploy.yml` a partir de `templates/deploy-backend.yml` cambiando `service`, `tag_var` y `health_url` (y `test_command` si no usa `npm test`).
5. Descomentar el servicio en `docker-compose.yml` de este repo y copiar el compose al VPS.
6. Primer push a master → PR → merge → despliegue.

Este repo (`infra-carlosvpn`) debe permitir que los demás lo usen: Settings → Actions → General → **Access** → "Accessible from repositories owned by calberto185". Los repos llaman a los workflows con la etiqueta `@v1`; al cambiarlos se publica una versión nueva (`v1` se mueve solo para cambios compatibles).

## Copia de seguridad en Cloudflare R2
Cada noche (03:15) `backup.sh` hace un volcado de MongoDB, lo guarda 7 días en el VPS, lo **cifra con `BACKUP_PASSPHRASE`**, lo sube a R2 (30 días) y comprueba que el tamaño coincide. Si faltan las variables `R2_*`, la copia local se hace igual y el log avisa de que no hay copia externa.

Configuración (una vez):
1. Cloudflare → R2 → crear bucket `carlosvpn-backups` (privado).
2. R2 → Manage API tokens → crear token con permiso **Object Read & Write** limitado a ese bucket. Anota Account ID, Access Key ID y Secret.
3. Rellenar en `/opt/carlosvpn/.env`: `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, `R2_BUCKET`, `BACKUP_PASSPHRASE` (`openssl rand -base64 32`, guardada también en un gestor de contraseñas).
4. Probar: `cd /opt/carlosvpn && ./backup.sh` → debe decir `OK R2 ...`.
5. **Probar la restauración antes de necesitarla:** `./restore.sh latest-r2` descarga, descifra y valida sin tocar nada. `./restore.sh latest-r2 --yes` reemplaza los datos actuales.

## Nodos y suscripciones (VPN)
- `remnawave/`: plantillas de suscripción con ruteo (lo ruso directo, lo bloqueado en Rusia por el VPN), servidor "⚡ Auto" con balanceador para Happ y grupo AUTO para FlClashX, y reglas de respuesta. Ver `remnawave/README.md`.
- `nodos/salida-ip.sh`: IP de salida separada por nodo (los clientes entran por una IP y los usuarios salen por otra). Ver `nodos/README.md`.

## Mantenimiento
- Copia de MongoDB: ver la sección de R2. Log: `/opt/carlosvpn/backups/backup.log`.
- Cambios de `docker-compose.yml`, `Caddyfile` o scripts: el despliegue automático solo actualiza la imagen del servicio; esos archivos se copian al VPS a mano (`install -m 644 -o deploy -g deploy docker-compose.yml /opt/carlosvpn/`) y se aplican con `docker compose up -d`.
- Cada deploy guarda en `/opt/carlosvpn/.env` la versión que desplegó (`BACKEND_TAG=<sha>`, `FRONTEND_TAG=<sha>`). Por eso un `docker compose up -d` manual (por ejemplo tras editar el `.env`) mantiene la misma versión. No pongas `latest` a mano: el `latest` guardado en el VPS puede ser viejo.
- Revertir una versión: cambia `BACKEND_TAG=<sha-anterior>` en `.env` y `docker compose up -d backend`.
- Logs: `docker compose logs -f backend`.
- Docker publica puertos sin pasar por ufw; por eso solo Caddy publica puertos (80 y 443).

## Área de clientes — https://mivpn.carlosvm.me

- **DNS**: registros A `mivpn.carlosvm.me` y `mivpn.carlosvm.xyz` → IP del VPS. Caddy saca los dos certificados solo.
- **Acceso**: el cliente pide en el bot *🌐 Mi área web*; recibe un enlace de un solo uso (30 min) para crear su contraseña. Después entra con su correo, @usuario o ID de Telegram + contraseña. En un dispositivo nuevo se le pide además un código de 6 dígitos que llega por Telegram.
- **Seguridad**: bloqueo 15 min tras 5 intentos fallidos, sesión de 2 h sin uso (máx. 7 días), cookies HttpOnly/Secure/SameSite=Strict, aviso por Telegram de cada ingreso y cambio de contraseña. En este dominio solo existe `/api/portal/*`; el resto de la API devuelve 404.
- **Registro desde la web** (`/registro`): nombre, correo, país, idioma y contraseña; la cuenta se crea solo al confirmar el código que llega al correo. Si el correo ya es de un cliente, se le pone esa contraseña (no se duplica). «Olvidé mi contraseña» (`/recuperar`) usa lo mismo. **Necesita SMTP** (`SMTP_HOST`, `SMTP_FROM`…); sin SMTP solo se ofrece «Regístrate con Telegram» (`TELEGRAM_BOT_URL`, abre el bot con `/start web`).
- **Desde el panel**: al crear un cliente (casilla marcada por defecto) o en su ficha → «🔐 Gestionar acceso web»: clave temporal (generada o escrita) o enlace de 24 h, enviada por Telegram, WhatsApp y/o correo. La clave se muestra una sola vez y se borra de la cola al entregarse; el cliente debe cambiarla al entrar.
- **Código de dispositivo nuevo**: por Telegram; si no tiene Telegram, por correo; si no tiene ninguno, entra solo con la contraseña.
- **Si bloquean el principal**: en `.env` pon `PORTAL_URL=https://mivpn.carlosvm.xyz` y ejecuta `docker compose up -d backend bot-telegram`. Los enlaces nuevos salen con el respaldo; la cuenta y la contraseña son las mismas.

## Tienda pública — https://vpnshop.carlosvm.me

- **DNS**: registros A `vpnshop.carlosvm.me` y `vpnshop.carlosvm.xyz` → IP del VPS. En `.env`: `SHOP_FALLBACK_DOMAIN=vpnshop.carlosvm.xyz`.
- **Qué hace**: muestra los planes **visibles y activos** con el precio del país (Planes → precio por país) y las formas de pago de ese país (Métodos de pago). El país se detecta por la zona horaria del dispositivo (o la cabecera `CF-IPCountry` si hay Cloudflare) y se puede cambiar. Solo aparecen los países con método de pago y plan con precio.
- **Compra**: carrito → «Continuar al pago» → área de clientes del mismo dominio (`mivpn…/comprar`). Si no tiene cuenta, entra o se registra y vuelve a su compra. Elige «VPN nueva» o «renovar una suya» y el método; ve los datos de pago y sube su comprobante (JPG/PNG/WEBP o PDF, máx. 5 MB; se valida el contenido real). Las pasarelas cripto se confirman solas.
- **Avisos al admin** al subir el comprobante: panel (aviso en pantalla y contador en Pagos, en tiempo real), Telegram (con la imagen o el PDF y los botones Confirmar / Rechazar), correo (`ADMIN_EMAIL`, con el comprobante adjunto) y WhatsApp (`ADMIN_WHATSAPP`; sale al instante con `CALLMEBOT_APIKEY`, o lo entrega el bot de WhatsApp cuando exista).
- **Alta**: al confirmar el pago (panel o Telegram) se crea o renueva la VPN y el cliente lo ve al momento en su pedido y en «Mi VPN».
- Los comprobantes se guardan en MongoDB (colección `payment_files`, 3 últimos por orden): entran en las copias de seguridad.
- **Ajustes de la tienda** (panel → Tienda, permiso «Tienda»): marca, modo claro/oscuro, colores, bordes, fuente (o una propia .woff2), logo, favicon, imagen para compartir, idiomas activos y el de por defecto, cualquier texto de la tienda por idioma, título/descripción/palabras clave (SEO y vista previa en Telegram/WhatsApp), secciones visibles y qué planes salen, en qué orden y con qué etiqueta. Nombre, descripción, características y precios por país de cada plan se editan en Planes.
- Las páginas de la tienda pasan por el backend (`/api/shop/html`), que pone título, idioma y metadatos antes de enviarlas; los archivos (js, css, imágenes) van directo al contenedor frontend.

## IP flotante de entrada del VPS principal — `panel/ip-flotante.sh`

Los dominios principales (`vpn`, `mivpn`, `vpnshop`, `panelvpn` .carlosvm.me) apuntan a una **IP flotante** de UpCloud; los de respaldo (`.xyz`, `extra.*`) y `service.carlosvm.me` se quedan en la IP principal `94.237.115.71`. Si Rusia bloquea una, la otra sigue funcionando. Lo que el servidor envía hacia fuera (Brevo, Telegram) sale siempre por la IP principal.

- Copiar al VPS: `scp -i ~/.ssh/carlosvpn_deploy infra/panel/ip-flotante.sh deploy@94.237.115.71:/opt/carlosvpn/` y en el VPS `sudo install -m 755 /opt/carlosvpn/ip-flotante.sh /usr/local/sbin/ip-flotante`.
- Primera vez: `sudo ip-flotante agregar <IP>` (crea `/etc/carlosvpn/ip-flotante.conf`; ahí va `GODADDY_TOKEN`, un Personal Access Token de GoDaddy con permiso de DNS).
- **Si bloquean la IP flotante**: crear otra en UpCloud (Network → Floating IPs) asignada a este servidor y `sudo ip-flotante cambiar <IP_NUEVA>` (configura, prueba las webs y cambia el DNS). Horas después: `sudo ip-flotante quitar <IP_VIEJA>` y liberarla en UpCloud.
- `sudo ip-flotante estado` muestra las IPs, a dónde apunta cada dominio y si las webs responden.
- No usar `nodos/salida-ip.sh` en este VPS: es para los nodos (cambia la IP de salida).
- Las IPs se ponen con `ip addr` y las mantiene el timer `carlosvpn-ip-flotante` (al arrancar y cada 2 min). No se usa netplan: en este VPS la interfaz la gestiona un archivo de red de dracut y un archivo de netplan extra no se aplica.

## Bot de WhatsApp (servicio `bot-whatsapp`)

Usa la misma imagen que el backend y se despliega con él. Todo se configura en el panel → **WhatsApp**
(nada de claves en el `.env`; las de Meta se guardan cifradas con `ENCRYPTION_KEY`):

- **WhatsApp vinculado (QR)**: activa el bot, elige el modo QR, guarda, y escanea el QR que aparece en el panel con el
  teléfono del bot (WhatsApp → Dispositivos vinculados). La sesión queda en el volumen `wa_session`.
  Usa un número dedicado; WhatsApp puede bloquear números que envían en masa.
- **API oficial de Meta**: pon Phone number ID, token permanente y App secret. En Meta, webhook =
  `https://vpn.carlosvm.me/api/webhooks/whatsapp` con el token de verificación que muestra el panel (campo `messages`).
  Para avisos fuera de las 24 h crea una plantilla de Utilidad con una sola variable `{{1}}`.

Números de admin: en el panel (y/o `ADMIN_WHATSAPP` en `.env`). Reciben los pagos con su comprobante y pueden
confirmar/rechazar, buscar clientes y chatear, igual que en Telegram. En WhatsApp las opciones se eligen respondiendo
con el número (en una conversación de soporte, con `#número`).

Primera vez en el VPS (el servicio es nuevo): `docker compose up -d bot-whatsapp` y `docker compose logs -f bot-whatsapp`.

## Telegram y correo desde el panel

Panel → **Telegram**: token de @BotFather, IDs de los admins y enlace público del bot. Panel → **Correo**: servidor
SMTP, puerto, seguridad, usuario, contraseña, remitente y correos de los admins. Lo del panel tiene prioridad; cada campo
vacío usa el `.env` (por eso nada se rompe al migrar). Token y contraseña SMTP se guardan cifrados y no se vuelven a
mostrar. Al cambiar el token, el bot de Telegram se reinicia solo. Una vez que funcione desde el panel puedes borrar
`TELEGRAM_BOT_TOKEN`, `SMTP_PASS`, etc. del `.env`.

## Estado del sistema (vigilancia) y agenda

Panel → **Estado del sistema**: cada 5 min el backend revisa paneles Remnawave y nodos, bots de Telegram/WhatsApp,
correo y colas de avisos, la copia de seguridad (backup.sh avisa al terminar), el disco y los certificados HTTPS
(preguntando a Caddy por la red interna). Si algo falla avisa a los admins (Telegram, WhatsApp y correo), repite cada
6 h mientras siga y avisa cuando se resuelve. Si el VPS entero se cae no puede avisar: para eso, un monitor gratis en
UptimeRobot a `https://vpn.carlosvm.me/health`.

Panel → **Agenda**: renovaciones y tareas con aviso N días antes por los mismos canales. Trae cargado lo pendiente
(token de GoDaddy y clave de Brevo el 5-12-2027, pruebas desde Rusia, etc.).

`backup.sh` cambió (avisa a la vigilancia): cópialo al VPS con `install -m 755 -o deploy -g deploy backup.sh /opt/carlosvpn/`.
