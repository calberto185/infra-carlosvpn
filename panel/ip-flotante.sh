#!/usr/bin/env bash
# ============================================================================
# Carlos VPN — IP flotante de ENTRADA del VPS principal (panel, backend, webs)
# ----------------------------------------------------------------------------
# Los dominios principales (vpn, mivpn, vpnshop, panelvpn .carlosvm.me) apuntan a
# una IP flotante de UpCloud. Si Rusia la bloquea, se pasa a otra IP con UN comando:
# el script la configura en el servidor, comprueba que las webs responden por ella
# y cambia los registros DNS en GoDaddy. Nada de editar netplan ni el DNS a mano.
#
# Lo que el servidor envía hacia afuera (Brevo, Telegram…) sigue saliendo por la IP
# principal del VPS: este script solo añade IPs que RECIBEN visitas.
#
# Uso (como root, en el VPS):
#   ./ip-flotante.sh estado                 IPs configuradas, a dónde apunta cada dominio y si responde
#   ./ip-flotante.sh agregar <IP>           configura la IP en el servidor y prueba las webs (sin tocar DNS)
#   ./ip-flotante.sh dns <IP>               apunta los dominios principales a esa IP (GoDaddy)
#   ./ip-flotante.sh cambiar <IP_NUEVA>     agregar + probar + dns, todo junto (la IP vieja se mantiene)
#   ./ip-flotante.sh quitar <IP>            deja de usar una IP (cuando ya nadie entra por ella)
#   ./ip-flotante.sh probar <IP>            solo comprueba que las webs responden por esa IP
# Interno (lo usan systemd y el timer): ./ip-flotante.sh aplicar
#
# Las IPs se ponen directamente en la interfaz (ip addr) y un servicio de systemd las
# vuelve a poner al arrancar y cada 2 minutos si faltan. No se usa netplan: en este VPS
# la interfaz la gestiona un archivo de red de dracut y netplan no se aplica.
#
# Antes de "agregar": crea la Floating IP en UpCloud y asígnala a ESTE servidor
# (Network → Floating IPs). Configuración en /etc/carlosvpn/ip-flotante.conf
# (se crea sola la primera vez; ahí van las claves de la API de GoDaddy).
# ============================================================================
set -euo pipefail

CONF_DIR=/etc/carlosvpn
CONF="$CONF_DIR/ip-flotante.conf"
LIST="$CONF_DIR/ip-flotante.ips"          # IPs flotantes configuradas (una por línea)
OLD_NETPLAN=/etc/netplan/99-floating-ip.yaml  # versión anterior del script (se borra)
INSTALL_PATH=/usr/local/sbin/ip-flotante
UNIT=carlosvpn-ip-flotante

log() { echo "[ip-flotante] $*"; command -v logger >/dev/null 2>&1 && logger -t carlosvpn-ip-flotante -- "$*" || true; }
die() { echo "[ip-flotante] ERROR: $*" >&2; exit 1; }
es_ipv4() { [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] && for o in "${BASH_REMATCH[@]:1}"; do ((o <= 255)) || return 1; done; }
requiere_root() { [ "$(id -u)" -eq 0 ] || die "ejecuta como root (sudo)"; }
requiere_cmds() { for c in ip curl; do command -v "$c" >/dev/null || die "falta el comando $c"; done; }

# ---- Configuración ----
crear_conf() {
  mkdir -p "$CONF_DIR"; umask 077
  cat > "$CONF" <<'EOF'
# Carlos VPN — IP flotante de entrada (ip-flotante.sh). Archivo privado (chmod 600).
# Interfaz pública del VPS (la de la IP principal). Vacío = se detecta sola.
IFACE=
# Dominios que siguen a la IP flotante: "dominio:nombre" separados por espacio.
# Los de respaldo (.xyz, extra.vimacositas.shop…) y service.carlosvm.me NO van aquí: se quedan en la IP principal.
DNS_RECORDS="carlosvm.me:vpn carlosvm.me:mivpn carlosvm.me:vpnshop carlosvm.me:panelvpn"
# TTL de esos registros en segundos (GoDaddy acepta desde 600).
DNS_TTL=600
# API de GoDaddy: Personal Access Token (developer.godaddy.com → API Tokens) con permiso de DNS de "Domains & DNS".
# Sin token, el cambio de DNS se hace a mano. (GODADDY_KEY/SECRET = clave clásica antigua, solo si aún la usas.)
GODADDY_TOKEN=
GODADDY_KEY=
GODADDY_SECRET=
EOF
  chmod 600 "$CONF"
}
cargar_conf() {
  [ -f "$CONF" ] || { crear_conf; log "creado $CONF (pon ahí el token de GoDaddy para cambiar el DNS solo)"; }
  # shellcheck disable=SC1090
  . "$CONF"
  [ -n "${IFACE:-}" ] || IFACE=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1)
  PRINCIPAL=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([^ ]*\).*/\1/p' | head -1)
  [ -n "$IFACE" ] && [ -n "$PRINCIPAL" ] || die "no pude detectar la interfaz pública (ip route get 1.1.1.1)"
  DNS_TTL=${DNS_TTL:-600}
  # salida-ip.sh es para los NODOS (cambia la IP de salida); en este VPS no debe estar.
  [ ! -f "$CONF_DIR/salida-ip.conf" ] || die "salida-ip.sh está instalado aquí (es para los nodos). Quítalo primero: bash salida-ip.sh quitar"
}
ips() { [ -f "$LIST" ] && grep -E '^[0-9.]+$' "$LIST" || true; }
dominios() { local r; for r in $DNS_RECORDS; do echo "${r#*:}.${r%%:*}"; done; }

# ---- Red: las IPs de la lista se ponen en la interfaz; systemd las mantiene ----
tiene_ip() { ip -4 addr show dev "$IFACE" | grep -q " $1/"; }
poner_ip() { tiene_ip "$1" || ip addr add "$1/32" dev "$IFACE"; }
sacar_ip() { if tiene_ip "$1"; then ip addr del "$1/32" dev "$IFACE"; fi; }
aplicar() { local i; for i in $(ips); do poner_ip "$i"; done; }
# Servicio al arrancar + revisión cada 2 min (si algo quita una IP, vuelve a ponerla).
instalar_systemd() {
  { command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; } || { log "sin systemd: tras reiniciar ejecuta '$0 aplicar'"; return 0; }
  [ "$(readlink -f "$0")" = "$INSTALL_PATH" ] || install -m 0755 "$(readlink -f "$0")" "$INSTALL_PATH"
  cat > /etc/systemd/system/$UNIT.service <<UNITEOF
[Unit]
Description=Carlos VPN: IPs flotantes de entrada
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$INSTALL_PATH aplicar
UNITEOF
  cat > /etc/systemd/system/$UNIT.timer <<UNITEOF
[Unit]
Description=Carlos VPN: revisa las IPs flotantes cada 2 minutos

[Timer]
OnBootSec=20s
OnUnitActiveSec=2min

[Install]
WantedBy=timers.target
UNITEOF
  systemctl daemon-reload
  systemctl enable --now $UNIT.timer >/dev/null
}
# La versión anterior usaba netplan (que aquí no se aplica): se retira ese archivo.
limpiar_netplan_viejo() { if [ -f "$OLD_NETPLAN" ]; then rm -f "$OLD_NETPLAN"; log "retirado $OLD_NETPLAN (ya no se usa)"; fi; }

# ---- Pruebas: cada web por esa IP (desde el propio servidor, sin depender del DNS) ----
probar_ip() {
  local ip=$1 d code ok=0 mal=0
  for d in $(dominios); do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$d:443:$ip" "https://$d/" || true)
    if [[ $code =~ ^(2|3) ]]; then echo "  ✓ $d por $ip → HTTP $code"; ok=$((ok + 1))
    else echo "  ✗ $d por $ip → ${code:-sin respuesta}"; mal=$((mal + 1)); fi
  done
  [ "$mal" -eq 0 ]
}

# ---- DNS (GoDaddy) ----
# Credencial: token personal (Bearer), o la clave clásica si no hay token.
hay_api() { [ -n "${GODADDY_TOKEN:-}" ] || { [ -n "${GODADDY_KEY:-}" ] && [ -n "${GODADDY_SECRET:-}" ]; }; }
auth_header() { if [ -n "${GODADDY_TOKEN:-}" ]; then echo "Authorization: Bearer $GODADDY_TOKEN"; else echo "Authorization: sso-key $GODADDY_KEY:$GODADDY_SECRET"; fi; }
godaddy() {
  local method=$1 path=$2 body=${3:-}
  curl -sS --max-time 20 -X "$method" "https://api.godaddy.com$path" \
    -H "$(auth_header)" -H "Content-Type: application/json" -H "Accept: application/json" \
    ${body:+--data "$body"} -w '\n%{http_code}'
}
dns_a() { # IP del registro A en GoDaddy (fuente de verdad, sin cachés). Si falla, dice por qué.
  local dom=$1 name=$2 out code
  out=$(godaddy GET "/v1/domains/$dom/records/A/$name") || { echo "error: sin conexión con api.godaddy.com"; return 1; }
  code=${out##*$'\n'}
  if [ "$code" != 200 ]; then
    case "$code" in 401) echo "error 401: token mal copiado o caducado";; 403) echo "error 403: al token le falta un permiso";; *) echo "error $code";; esac
    echo "  respuesta: $(head -c 200 <<<"${out%$'\n'*}")" >&2
    return 1
  fi
  sed -n 's/.*"data":"\([0-9.]*\)".*/\1/p' <<<"${out%$'\n'*}" | head -1
}
cmd_dns() {
  local ip=$1 r dom name out code fallos=0
  hay_api || {
    echo "Sin token de GoDaddy en $CONF. Cambia a mano estos registros A a $ip (TTL $DNS_TTL):"; dominios | sed 's/^/  - /'; return 0; }
  for r in $DNS_RECORDS; do
    dom=${r%%:*}; name=${r#*:}
    out=$(godaddy PUT "/v1/domains/$dom/records/A/$name" "[{\"data\":\"$ip\",\"ttl\":$DNS_TTL}]") || { echo "  ✗ $name.$dom: sin conexión con GoDaddy"; fallos=$((fallos + 1)); continue; }
    code=${out##*$'\n'}
    if [ "$code" = 200 ] || [ "$code" = 204 ]; then echo "  ✓ $name.$dom → $ip"
    else echo "  ✗ $name.$dom: GoDaddy respondió $code ${out%$'\n'*}"; fallos=$((fallos + 1)); fi
  done
  [ "$fallos" -eq 0 ] || die "$fallos registro(s) sin cambiar. 401 = token mal copiado o caducado; 403 = al token le falta el permiso de DNS (Domains & DNS)."
  log "DNS de $(dominios | tr '\n' ' ')→ $ip (en internet se nota en ~$((DNS_TTL / 60)) min)"
}

# ---- Comandos ----
cmd_agregar() {
  local ip=$1
  limpiar_netplan_viejo
  if ! ips | grep -qx "$ip"; then echo "$ip" >> "$LIST"; fi
  chmod 600 "$LIST"
  poner_ip "$ip"
  tiene_ip "$ip" || die "no pude poner $ip en $IFACE"
  # ¿Llega tráfico de internet a esa IP? (la respuesta del exterior debe volver por ella)
  local vista; vista=$(curl -4 -s --max-time 8 --interface "$ip" https://api.ipify.org 2>/dev/null || true)
  if [ "$vista" != "$ip" ]; then
    sed -i "/^${ip//./\\.}$/d" "$LIST"; sacar_ip "$ip"
    die "internet no responde por $ip (vi: ${vista:-nada}). ¿Está asignada a ESTE servidor en UpCloud? Deshecho."
  fi
  instalar_systemd
  echo "Probando las webs por $ip:"
  probar_ip "$ip" || die "alguna web no responde por $ip (la IP queda configurada; revisa Caddy y el cortafuegos)"
  log "$ip lista en $IFACE (entrada); la salida sigue por $PRINCIPAL"
}
cmd_quitar() {
  local ip=$1 d actual
  ips | grep -qx "$ip" || die "$ip no está configurada (mira: $0 estado)"
  if hay_api; then
    for r in $DNS_RECORDS; do actual=$(dns_a "${r%%:*}" "${r#*:}" 2>/dev/null || true)
      [ "$actual" != "$ip" ] || die "${r#*:}.${r%%:*} todavía apunta a $ip. Primero: $0 cambiar <IP_NUEVA>"; done
  fi
  sed -i "/^${ip//./\\.}$/d" "$LIST"
  sacar_ip "$ip"
  log "$ip quitada del servidor. Recuerda liberarla en UpCloud (Network → Floating IPs) para no seguir pagándola."
}
cmd_cambiar() {
  local ip=$1
  echo "1) Configurar $ip en el servidor y probar las webs"; cmd_agregar "$ip"
  echo "2) Apuntar los dominios a $ip"; cmd_dns "$ip"
  echo
  echo "Listo. Las IPs anteriores siguen activas para quien aún tenga el DNS viejo en caché."
  echo "Cuando pasen unas horas, quítalas con:  $0 quitar <IP_VIEJA>"
}
cmd_estado() {
  local i d r ip
  echo "Interfaz:        $IFACE"
  echo "IP principal:    $PRINCIPAL   (salida del servidor y dominios de respaldo)"
  echo "IPs flotantes:"
  if [ -z "$(ips)" ]; then echo "  (ninguna)"; fi
  for i in $(ips); do
    if tiene_ip "$i"; then echo "  - $i (configurada)"; else echo "  - $i (FALTA en $IFACE: ejecuta '$0 agregar $i')"; fi
  done
  echo "Dominios:"
  for r in $DNS_RECORDS; do
    d="${r#*:}.${r%%:*}"
    ip=$( hay_api && dns_a "${r%%:*}" "${r#*:}" || true)
    echo "  - $d → GoDaddy: ${ip:-?} · lo que resuelve este servidor: $(getent ahostsv4 "$d" 2>/dev/null | awk 'NR==1{print $1}' || echo '?')"
  done
  for i in $(ips); do echo "Webs por $i:"; probar_ip "$i" || true; done
}

case "${1:-}" in
  estado)  requiere_root; requiere_cmds; cargar_conf; cmd_estado ;;
  aplicar) requiere_root; cargar_conf; aplicar ;;
  agregar|dns|cambiar|quitar|probar)
    requiere_root; requiere_cmds; cargar_conf
    es_ipv4 "${2:-}" || die "uso: $0 $1 <IP>"
    [ "$2" != "$PRINCIPAL" ] || die "$2 es la IP principal del VPS; aquí van solo IPs flotantes"
    case "$1" in agregar) cmd_agregar "$2" ;; dns) cmd_dns "$2" ;; cambiar) cmd_cambiar "$2" ;; quitar) cmd_quitar "$2" ;; probar) probar_ip "$2" ;; esac ;;
 *) sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
