#!/usr/bin/env bash
# ============================================================================
# Carlos VPN — IP de salida separada para un nodo
# ----------------------------------------------------------------------------
# Los clientes se conectan a la IP de ENTRADA (la del subdominio srv-...),
# pero el tráfico de los usuarios sale a internet por otra IP (SALIDA).
# Si una app rusa reporta "la IP del VPN", reporta la de SALIDA: esa puede
# quemarse y se cambia sin tocar DNS, panel ni suscripciones.
#
# Cómo funciona: la IP de salida se agrega como alias /32 en la interfaz
# pública y una regla SNAT (iptables, tabla nat) reescribe el origen SOLO de
# las conexiones NUEVAS que el servidor abre hacia afuera. Las respuestas a
# los clientes (TCP y UDP, incluido Hysteria2) siguen saliendo desde la IP de
# entrada porque pertenecen a conexiones que abrió el cliente.
# No depende del panel ni de la configuración de Xray.
#
# Uso (como root, en el nodo):
#   ./salida-ip.sh instalar <IP_SALIDA>   configura, prueba y deja servicio + vigilancia
#   ./salida-ip.sh estado                 muestra entrada, salida y si el SNAT está activo
#   ./salida-ip.sh cambiar <IP_NUEVA>     cambia la IP de salida (la anterior se quemó)
#   ./salida-ip.sh quitar                 vuelve a salir por la IP de entrada
# Internos (los usan systemd y el timer):
#   ./salida-ip.sh aplicar | vigilar
#
# UpCloud: crea una Floating IP y asígnala a este servidor (Network → Floating IP).
# NO uses "nueva interfaz pública": esa IP vive en otra interfaz y el SNAT por
# eth0 sería descartado.
# Ejecutar DESPUÉS de los scripts del nodo: varios usan api.ipify.org para ver
# "la IP de este servidor" y, con la salida activa, verían la IP de salida.
# ============================================================================
set -euo pipefail

CONF_DIR=/etc/carlosvpn
CONF="$CONF_DIR/salida-ip.conf"
STATE="$CONF_DIR/salida-ip.fallos"
INSTALL_PATH=/usr/local/sbin/carlosvpn-salida-ip
CHAIN=CVPN_SALIDA
UNIT=carlosvpn-salida-ip
FALLOS_MAX=3
PROBE_URLS=${SALIDA_PROBE_URLS:-"https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com"}

log() { echo "[salida-ip] $*"; command -v logger >/dev/null 2>&1 && logger -t carlosvpn-salida-ip -- "$*" || true; }
die() { echo "[salida-ip] ERROR: $*" >&2; exit 1; }
es_ipv4() { [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] && for o in "${BASH_REMATCH[@]:1}"; do ((o <= 255)) || return 1; done; }
requiere_root() { [ "$(id -u)" -eq 0 ] || die "ejecuta como root"; }
requiere_cmds() { for c in ip iptables curl; do command -v "$c" >/dev/null || die "falta el comando $c"; done; }

cargar_conf() { [ -f "$CONF" ] || return 1; # shellcheck disable=SC1090
  . "$CONF"; [ -n "${SALIDA_IP:-}" ] && [ -n "${ENTRADA_IP:-}" ] && [ -n "${IFACE:-}" ]; }

guardar_conf() { mkdir -p "$CONF_DIR"; umask 077
  printf 'SALIDA_IP=%s\nENTRADA_IP=%s\nIFACE=%s\n' "$SALIDA_IP" "$ENTRADA_IP" "$IFACE" > "$CONF"; }

# Interfaz y dirección por las que sale hoy el tráfico (la IP de entrada).
detectar_red() {
  local r; r=$(ip -4 route get 1.1.1.1 2>/dev/null | head -1) || true
  IFACE=$(sed -n 's/.* dev \([^ ]*\).*/\1/p' <<<"$r")
  ENTRADA_IP=$(sed -n 's/.* src \([^ ]*\).*/\1/p' <<<"$r")
  [ -n "$IFACE" ] && [ -n "$ENTRADA_IP" ] || die "no pude detectar la interfaz pública (ip route get 1.1.1.1)"
}

# IP pública que ve internet. Con $1 = IP, fuerza esa IP de origen (prueba la salida sin el SNAT).
ip_publica() {
  local u r extra=()
  [ -n "${1:-}" ] && extra=(--interface "$1")
  for u in $PROBE_URLS; do
    r=$(curl -4 -s --max-time 8 "${extra[@]}" "$u" 2>/dev/null | tr -d '[:space:]') || true
    es_ipv4 "${r:-x}" && { echo "$r"; return 0; }
  done
  return 1
}

snat_activo() { iptables -t nat -C POSTROUTING -j "$CHAIN" 2>/dev/null; }

poner_alias() { ip -4 addr show dev "$IFACE" | grep -q " $SALIDA_IP/" || ip addr add "$SALIDA_IP/32" dev "$IFACE"; }
quitar_alias() { ip -4 addr show dev "$IFACE" | grep -q " $1/" && ip addr del "$1/32" dev "$IFACE" || true; }

poner_snat() {
  iptables -t nat -N "$CHAIN" 2>/dev/null || true
  iptables -t nat -F "$CHAIN"
  # Solo lo que el servidor origina desde la IP de entrada; la tabla nat solo ve conexiones NUEVAS.
  iptables -t nat -A "$CHAIN" -o "$IFACE" -s "$ENTRADA_IP" -j SNAT --to-source "$SALIDA_IP"
  snat_activo || iptables -t nat -I POSTROUTING 1 -j "$CHAIN"
}

quitar_snat() {
  while iptables -t nat -D POSTROUTING -j "$CHAIN" 2>/dev/null; do :; done
  iptables -t nat -F "$CHAIN" 2>/dev/null || true
  iptables -t nat -X "$CHAIN" 2>/dev/null || true
}

aplicar() { cargar_conf || die "sin configuración ($CONF)"; poner_alias; poner_snat; rm -f "$STATE"; log "salida por $SALIDA_IP (entrada $ENTRADA_IP, $IFACE)"; }

instalar_systemd() {
  { command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; } || { log "sin systemd: no se instala el servicio (aplica a mano con: $0 aplicar)"; return 0; }
  install -m 0755 "$(readlink -f "$0")" "$INSTALL_PATH"
  cat > /etc/systemd/system/$UNIT.service <<EOF
[Unit]
Description=Carlos VPN: IP de salida separada
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$INSTALL_PATH aplicar

[Install]
WantedBy=multi-user.target
EOF
  cat > /etc/systemd/system/$UNIT-vigilar.service <<EOF
[Unit]
Description=Carlos VPN: vigila la IP de salida (si falla, vuelve a la de entrada)

[Service]
Type=oneshot
ExecStart=$INSTALL_PATH vigilar
EOF
  cat > /etc/systemd/system/$UNIT-vigilar.timer <<EOF
[Unit]
Description=Carlos VPN: vigilancia de la IP de salida cada 2 minutos

[Timer]
OnBootSec=3min
OnUnitActiveSec=2min

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now $UNIT.service >/dev/null
  systemctl enable --now $UNIT-vigilar.timer >/dev/null
}

cmd_instalar() {
  local nueva=${1:-}; es_ipv4 "$nueva" || die "uso: $0 instalar <IP_SALIDA>"
  requiere_root; requiere_cmds
  if cargar_conf; then die "ya hay una IP de salida ($SALIDA_IP). Usa: $0 cambiar $nueva"; fi
  detectar_red
  [ "$nueva" != "$ENTRADA_IP" ] || die "la IP de salida debe ser distinta de la de entrada ($ENTRADA_IP)"
  SALIDA_IP=$nueva
  log "entrada $ENTRADA_IP ($IFACE) → salida $SALIDA_IP"
  poner_alias
  local vista; vista=$(ip_publica "$SALIDA_IP") || true
  if [ "${vista:-}" != "$SALIDA_IP" ]; then
    quitar_alias "$SALIDA_IP"
    die "internet no responde por $SALIDA_IP (vi: ${vista:-nada}). ¿La IP está asignada a ESTE servidor? No se cambió nada."
  fi
  guardar_conf; poner_snat
  vista=$(ip_publica) || true
  if [ "${vista:-}" != "$SALIDA_IP" ]; then
    quitar_snat; quitar_alias "$SALIDA_IP"; rm -f "$CONF"
    die "con el SNAT activo internet ve ${vista:-nada} y no $SALIDA_IP. Deshecho; el nodo sigue como antes."
  fi
  instalar_systemd
  log "listo: los usuarios salen por $SALIDA_IP; los clientes siguen conectando a $ENTRADA_IP"
}

cmd_cambiar() {
  local nueva=${1:-}; es_ipv4 "$nueva" || die "uso: $0 cambiar <IP_NUEVA>"
  requiere_root; requiere_cmds
  cargar_conf || die "no hay IP de salida instalada; usa: $0 instalar $nueva"
  [ "$nueva" != "$ENTRADA_IP" ] || die "la IP de salida debe ser distinta de la de entrada"
  local vieja=$SALIDA_IP; SALIDA_IP=$nueva
  poner_alias
  local vista; vista=$(ip_publica "$SALIDA_IP") || true
  [ "${vista:-}" = "$SALIDA_IP" ] || { quitar_alias "$SALIDA_IP"; die "internet no responde por $SALIDA_IP (vi: ${vista:-nada}); se mantiene $vieja"; }
  guardar_conf; poner_snat; rm -f "$STATE"
  [ "$vieja" != "$SALIDA_IP" ] && quitar_alias "$vieja"
  log "salida cambiada: $vieja → $SALIDA_IP"
}

cmd_quitar() {
  requiere_root
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl disable --now $UNIT-vigilar.timer $UNIT.service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/$UNIT.service /etc/systemd/system/$UNIT-vigilar.service /etc/systemd/system/$UNIT-vigilar.timer
    systemctl daemon-reload || true
  fi
  quitar_snat
  if cargar_conf; then quitar_alias "$SALIDA_IP"; fi
  rm -f "$CONF" "$STATE"
  log "quitado: el nodo vuelve a salir por su IP de entrada"
}

# Si la salida deja de funcionar (p. ej. la Floating IP se movió), se quita el SNAT
# para no cortar a los usuarios; cuando vuelve a responder, se reactiva sola.
cmd_vigilar() {
  cargar_conf || exit 0
  if snat_activo; then
    if [ "$(ip_publica || true)" = "$SALIDA_IP" ]; then rm -f "$STATE"; exit 0; fi
    local n; n=$(( $(cat "$STATE" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STATE"
    if (( n >= FALLOS_MAX )); then quitar_snat; log "ALERTA: la salida $SALIDA_IP no responde ($n pruebas). Los usuarios salen por la entrada $ENTRADA_IP hasta que vuelva."; fi
  else
    poner_alias
    if [ "$(ip_publica "$SALIDA_IP" || true)" = "$SALIDA_IP" ]; then poner_snat; rm -f "$STATE"; log "salida $SALIDA_IP responde de nuevo: reactivada"; fi
  fi
}

cmd_estado() {
  if ! cargar_conf; then echo "IP de salida: no instalada"; echo "IP pública actual: $(ip_publica || echo '?')"; return 0; fi
  echo "Interfaz:      $IFACE"
  echo "Entrada:       $ENTRADA_IP   (a esta se conectan los clientes)"
  echo "Salida:        $SALIDA_IP"
  if snat_activo; then echo "SNAT:          activo"; else echo "SNAT:          INACTIVO (la vigilancia lo quitó o falta aplicar)"; fi
  echo "Internet ve:   $(ip_publica || echo 'sin respuesta')"
}

case "${1:-}" in
  instalar) cmd_instalar "${2:-}" ;;
  cambiar)  cmd_cambiar "${2:-}" ;;
  quitar)   cmd_quitar ;;
  aplicar)  requiere_root; aplicar ;;
  vigilar)  requiere_root; cmd_vigilar ;;
  estado)   cmd_estado ;;
  *) sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
