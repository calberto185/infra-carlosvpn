#!/usr/bin/env bash
# ============================================================================
# Carlos VPN — Rotación automática de IPs flotantes de UpCloud en un nodo
# ----------------------------------------------------------------------------
# SALIDA (la IP que ven las apps rusas, ver salida-ip.sh): cada día se pide a UpCloud
#   una IP flotante NUEVA, se asigna a este servidor, se cambia la salida a ella
#   (carlosvpn-salida-ip cambiar, que primero comprueba que funciona) y se LIBERA la vieja.
#   Los clientes no notan nada: no cambia el DNS ni su enlace.
# ENTRADA (la del subdominio srv-…): cada 30 min se comprueba desde nodos de Rusia
#   (check-host.net) que el puerto 443 responde. Si 2 revisiones seguidas dicen que
#   está bloqueada (y desde fuera de Rusia sí responde), se pide otra IP flotante,
#   se pone como nueva entrada y el backend cambia el DNS del subdominio de este nodo.
#   La IP vieja de entrada se mantiene unas horas (hasta que el DNS se actualice) y se libera.
#
# Uso (como root):
#   carlosvpn-rotar-ip instalar          configuración + temporizadores (la 1ª vez)
#   carlosvpn-rotar-ip probar            comprueba el token de UpCloud y el backend
#   carlosvpn-rotar-ip estado            IPs actuales, próximas ejecuciones y últimos eventos
#   carlosvpn-rotar-ip salida            rota la IP de salida ahora
#   carlosvpn-rotar-ip revisar           revisa la entrada desde Rusia (y la cambia si está bloqueada)
#   carlosvpn-rotar-ip entrada           cambia la IP de entrada ahora (aunque no esté bloqueada)
#   carlosvpn-rotar-ip liberar <IP>      libera en UpCloud una IP de este servidor que ya no se usa
#
# Configuración: /etc/carlosvpn/rotar-ip.conf (chmod 600). Nunca compartas el token.
# Requiere: salida-ip.sh instalado (carlosvpn-salida-ip), curl y python3.
# ============================================================================
set -euo pipefail

CONF_DIR=/etc/carlosvpn
CONF="$CONF_DIR/rotar-ip.conf"
USED="$CONF_DIR/ips-usadas"            # IPs que ya pasaron por este nodo: nunca se reutilizan
ENTRY_LIST="$CONF_DIR/entrada-ips"     # IPs de entrada extra (flotantes) puestas por este script
BLOCK_STATE="$CONF_DIR/entrada-bloqueo"
INSTALL_PATH=/usr/local/sbin/carlosvpn-rotar-ip
API=https://api.upcloud.com/1.3
UNIT=carlosvpn-rotar-ip

log() { echo "[rotar-ip] $*"; command -v logger >/dev/null 2>&1 && logger -t carlosvpn-rotar-ip -- "$*" || true; }
die() { echo "[rotar-ip] ERROR: $*" >&2; command -v logger >/dev/null 2>&1 && logger -t carlosvpn-rotar-ip -- "ERROR: $*" || true; exit 1; }
es_ipv4() { [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; }
requiere_root() { [ "$(id -u)" -eq 0 ] || die "ejecuta como root"; }
requiere_cmds() { for c in curl python3 ip flock; do command -v "$c" >/dev/null || die "falta el comando $c"; done; }

crear_conf() {
  mkdir -p "$CONF_DIR"; umask 077
  cat > "$CONF" <<'CFG'
# Carlos VPN — rotación de IPs flotantes (rotar-ip.sh). Archivo privado (chmod 600).
# Token de la API de UpCloud (ucat_…). Créalo en una SUBCUENTA que solo tenga acceso a este servidor,
# con "IP permitida" = la IP PRINCIPAL de este nodo (el script llama a UpCloud por ella). Nunca lo compartas.
UPCLOUD_TOKEN=
# Backend: URL del panel y la clave de ESTE nodo (Panel → Rotación de IPs → Agregar nodo).
PANEL_URL=https://panelvpn.carlosvm.me
NODE_KEY=
# Rotar la salida a diario (1) o no (0).
ROTAR_SALIDA=1
# Revisar la entrada desde Rusia y cambiarla sola si está bloqueada (1), solo avisar (0).
CAMBIAR_ENTRADA=1
# Puerto que se revisa desde Rusia.
PUERTO=443
# Horas que la IP de entrada vieja sigue funcionando después del cambio (para quien aún tenga el DNS viejo).
HORAS_ENTRADA_VIEJA=6
# Nodos de check-host.net en Rusia a usar (vacío = se eligen solos).
NODOS_RU=
CFG
  chmod 600 "$CONF"
}
cargar_conf() { [ -f "$CONF" ] || die "no hay configuración: ejecuta '$0 instalar'"; # shellcheck disable=SC1090
  . "$CONF"; [ -n "${UPCLOUD_TOKEN:-}" ] || die "falta UPCLOUD_TOKEN en $CONF"; }

# ---- API de UpCloud ----
# Con salida-ip.sh activo, todo lo que sale del nodo usa la IP de salida (que cambia a diario). Para que el token
# de UpCloud pueda limitarse a la IP PRINCIPAL del nodo, las llamadas a la API salen por ella (excepción en el SNAT).
bypass_api() {
  command -v iptables >/dev/null && iptables -t nat -L CVPN_SALIDA -n >/dev/null 2>&1 || return 0
  local a; for a in $(getent ahostsv4 api.upcloud.com | awk '{print $1}' | sort -u); do
    iptables -t nat -C CVPN_SALIDA -d "$a" -j RETURN 2>/dev/null || iptables -t nat -I CVPN_SALIDA 1 -d "$a" -j RETURN
  done
}
up() { # up METODO RUTA [JSON]  → imprime el cuerpo; falla si el código no es 2xx
  local m=$1 p=$2 d=${3:-} out code
  bypass_api
  # -4: siempre por IPv4 (si el nodo tiene IPv6, curl la preferiría y UpCloud la rechazaría: el token solo permite la IPv4 principal).
  out=$(curl -4 -sS --max-time 30 -X "$m" "$API$p" -H "Authorization: Bearer $UPCLOUD_TOKEN" -H "Content-Type: application/json" ${d:+--data "$d"} -w '\n%{http_code}') || return 1
  code=${out##*$'\n'}; out=${out%$'\n'*}
  [[ $code =~ ^2 ]] || { echo "$out" >&2; [[ $out == *UNAUTHORIZED_ADDRESS* ]] && echo "[rotar-ip] UpCloud ve otra IP de origen: el token debe permitir la IP principal de ESTE nodo ($(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([^ ]*\).*/\1/p'))" >&2; return 1; }
  printf '%s' "$out"
}
pyj() { python3 -c "import json,sys; d=json.load(sys.stdin); $1"; }

# Datos de este servidor según UpCloud: UUID, MAC de la interfaz pública, zona, IP principal y sus flotantes.
cargar_servidor() {
  local r; r=$(ip -4 route get 1.1.1.1 2>/dev/null | head -1) || true
  IFACE=$(sed -n 's/.* dev \([^ ]*\).*/\1/p' <<<"$r")
  MAIN_IP=$(ip -4 -o addr show dev "$IFACE" | awk '{print $4}' | cut -d/ -f1 | head -1)
  [ -n "$IFACE" ] && [ -n "$MAIN_IP" ] || die "no pude detectar la interfaz pública"
  local all; all=$(up GET /ip_address) || die "UpCloud rechazó el token (o no hay conexión con api.upcloud.com)"
  read -r SERVER MAC ZONE < <(pyj "a=[x for x in d['ip_addresses']['ip_address'] if x.get('address')=='$MAIN_IP']; x=a[0] if a else {}; print(x.get('server','-'), x.get('mac','-'), x.get('zone','-'))" <<<"$all")
  [ "$SERVER" != "-" ] || die "la IP $MAIN_IP no aparece en esta cuenta de UpCloud (¿token de otra cuenta o subcuenta sin acceso a este servidor?)"
  FLOATING=$(pyj "print(' '.join(x['address'] for x in d['ip_addresses']['ip_address'] if x.get('server')=='$SERVER' and x.get('floating')=='yes' and x.get('family')=='IPv4'))" <<<"$all")
}
usada() { grep -qx "$1" "$USED" 2>/dev/null; }
marcar_usada() { mkdir -p "$CONF_DIR"; grep -qx "$1" "$USED" 2>/dev/null || echo "$1" >> "$USED"; }

# Pide una IP flotante nueva (nunca una ya usada) y la asigna a este servidor. Imprime la IP.
# nueva_flotante [IP...] → además evita el mismo rango /24 que esas IPs (la entrada y la salida no deben compartir rango:
# si Rusia bloquea por rango, caerían juntas). Si UpCloud solo ofrece ese rango, se usa igual y se avisa.
rango() { echo "${1%.*}"; }
# (Dentro de esta función los mensajes van a stderr: lo que imprime en stdout es solo la IP.)
nueva_flotante() {
  local i ipn evitar="" x ultima=""
  for x in "$@"; do [ -n "$x" ] && evitar+=" $(rango "$x")"; done
  for i in 1 2 3 4 5 6 7 8; do
    ipn=$(up POST /ip_address "{\"ip_address\":{\"family\":\"IPv4\",\"floating\":\"yes\",\"zone\":\"$ZONE\"}}" | pyj "print(d['ip_address']['address'])") || die "UpCloud no creó la IP flotante (¿saldo o límite de IPs?)"
    if usada "$ipn"; then log "UpCloud devolvió $ipn, que ya se usó: se libera y se pide otra" >&2; up DELETE "/ip_address/$ipn" >/dev/null || true; continue; fi
    if [[ " $evitar " == *" $(rango "$ipn") "* ]] && [ "$i" -lt 8 ]; then
      log "UpCloud devolvió $ipn, en el mismo rango $(rango "$ipn").x que la entrada/salida: se devuelve y se pide otra" >&2
      up DELETE "/ip_address/$ipn" >/dev/null || true; sleep 2; continue
    fi
    if [[ " $evitar " == *" $(rango "$ipn") "* ]]; then
      log "AVISO: UpCloud solo ofrece IPs del rango $(rango "$ipn").x en $ZONE; se usa $ipn aunque comparte rango" >&2
      evento same_range "La IP $ipn comparte el rango $(rango "$ipn").x con la entrada/salida (la zona $ZONE no ofreció otro)"
    fi
    up PATCH "/ip_address/$ipn" "{\"ip_address\":{\"mac\":\"$MAC\"}}" >/dev/null || { up DELETE "/ip_address/$ipn" >/dev/null || true; die "no se pudo asignar $ipn a este servidor"; }
    sleep 5; echo "$ipn"; return 0
  done
  die "UpCloud solo devolvió IPs ya usadas; inténtalo más tarde"
}
# UpCloud no deja borrar una IP flotante mientras está asignada a un servidor encendido (SERVER_STATE_ILLEGAL):
# primero se desasigna (mac vacía) y luego se borra. Se reintenta unos segundos mientras UpCloud aplica el cambio.
liberar() { local ipx=$1 i; [ "$ipx" != "$MAIN_IP" ] || die "no se libera la IP principal del servidor"
  ip addr del "$ipx/32" dev "$IFACE" 2>/dev/null || true
  up PATCH "/ip_address/$ipx" '{"ip_address":{"mac":""}}' >/dev/null 2>&1 || true
  for i in 1 2 3 4 5 6; do
    if up DELETE "/ip_address/$ipx" >/dev/null 2>&1; then log "liberada en UpCloud: $ipx"; marcar_usada "$ipx"; return 0; fi
    sleep 5
  done
  log "no se pudo liberar $ipx (revísalo en el panel de UpCloud: Network → Floating IPs)"; marcar_usada "$ipx"; }

# ---- Aviso al backend ----
evento() { # evento TIPO DETALLE
  [ -n "${NODE_KEY:-}" ] && [ -n "${PANEL_URL:-}" ] || return 0
  local body; body=$(python3 -c 'import json,sys; print(json.dumps({"type":sys.argv[1],"detail":sys.argv[2],"exit_ip":sys.argv[3],"entry_ip":sys.argv[4]}))' "$1" "$2" "${SALIDA_IP:-}" "${ENTRADA_ACTUAL:-}")
  curl -sS --max-time 15 -X POST "$PANEL_URL/api/node/event" -H "X-Node-Key: $NODE_KEY" -H "Content-Type: application/json" --data "$body" >/dev/null 2>&1 || true
}
salida_actual() { SALIDA_IP=""; [ -f "$CONF_DIR/salida-ip.conf" ] && SALIDA_IP=$(sed -n 's/^SALIDA_IP=//p' "$CONF_DIR/salida-ip.conf"); }
entrada_actual() { ENTRADA_ACTUAL=$(tail -1 "$ENTRY_LIST" 2>/dev/null || true); [ -n "$ENTRADA_ACTUAL" ] || ENTRADA_ACTUAL=$MAIN_IP; }

# ---- SALIDA ----
cmd_salida() {
  requiere_root; requiere_cmds; cargar_conf; cargar_servidor; salida_actual; entrada_actual
  command -v carlosvpn-salida-ip >/dev/null || die "salida-ip.sh no está instalado en este nodo"
  [ -n "$SALIDA_IP" ] || die "este nodo aún no tiene IP de salida (instala salida-ip.sh primero)"
  local vieja=$SALIDA_IP nueva
  nueva=$(nueva_flotante "$ENTRADA_ACTUAL" "$MAIN_IP")
  log "salida: $vieja → $nueva"
  if ! carlosvpn-salida-ip cambiar "$nueva"; then
    up PATCH "/ip_address/$nueva" '{"ip_address":{"mac":""}}' >/dev/null || true; up DELETE "/ip_address/$nueva" >/dev/null || true
    SALIDA_IP=$vieja; evento exit_failed "La IP nueva $nueva no salió a internet; se mantiene $vieja"; die "la IP nueva no funcionó; se mantiene $vieja"
  fi
  SALIDA_IP=$nueva
  # La vieja se libera (si era flotante de este servidor y no es la de entrada).
  if [[ " $FLOATING " == *" $vieja "* ]] && [ "$vieja" != "$ENTRADA_ACTUAL" ]; then liberar "$vieja"; else marcar_usada "$vieja"; fi
  evento exit_rotated "Salida $vieja → $nueva"
  log "listo: salida $nueva"
}

# ---- ENTRADA: revisión desde Rusia ----
checkhost() { # checkhost IP:PUERTO NODOS... → imprime "ok fallos" de esos nodos
  local target=$1; shift; local q="" n id res
  for n in "$@"; do q+="&node=$n"; done
  id=$(curl -sS --max-time 20 -H 'Accept: application/json' "https://check-host.net/check-tcp?host=$target$q" | pyj "print(d.get('request_id',''))") || return 1
  [ -n "$id" ] || return 1
  sleep 12
  res=$(curl -sS --max-time 20 -H 'Accept: application/json' "https://check-host.net/check-result/$id") || return 1
  pyj "ok=0; bad=0
for k,v in d.items():
  if v is None: continue
  r=v[0] if isinstance(v,list) and v else v
  if isinstance(r,dict) and 'time' in r: ok+=1
  else: bad+=1
print(ok, bad)" <<<"$res"
}
nodos_pais() { # nodos_pais RU → ids de nodos de ese país
  curl -sS --max-time 20 -H 'Accept: application/json' https://check-host.net/nodes/hosts | pyj "import random
n=[k for k,v in d.get('nodes',{}).items() if (v.get('location') or [''])[0].upper()=='$1']
random.shuffle(n); print(' '.join(n[:${2:-5}]))"
}
cmd_revisar() {
  requiere_root; requiere_cmds; cargar_conf; cargar_servidor; salida_actual; entrada_actual
  local ru="${NODOS_RU:-}" fuera ok bad cok cbad
  [ -n "$ru" ] || ru=$(nodos_pais RU 5)
  fuera=$(nodos_pais DE 1) ; fuera+=" $(nodos_pais FI 1)"
  [ -n "$ru" ] || { log "check-host.net no respondió; se revisa en la próxima vuelta"; return 0; }
  # shellcheck disable=SC2086
  read -r ok bad < <(checkhost "$ENTRADA_ACTUAL:${PUERTO:-443}" $ru) || { log "check-host.net no respondió"; return 0; }
  # shellcheck disable=SC2086
  read -r cok cbad < <(checkhost "$ENTRADA_ACTUAL:${PUERTO:-443}" $fuera) || { cok=1; cbad=0; }
  log "entrada $ENTRADA_ACTUAL desde Rusia: $ok responden, $bad no · desde fuera: $cok responden"
  if [ $((ok + bad)) -ge 2 ] && [ "$ok" -eq 0 ] && [ "${cok:-0}" -ge 1 ]; then
    local n; n=$(( $(cat "$BLOCK_STATE" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$BLOCK_STATE"
    if [ "$n" -lt 2 ]; then log "posible bloqueo (1/2): se confirma en la próxima revisión"; return 0; fi
    evento entry_blocked "Desde Rusia no responde $ENTRADA_ACTUAL:${PUERTO:-443} (2 revisiones seguidas); desde fuera sí"
    rm -f "$BLOCK_STATE"
    if [ "${CAMBIAR_ENTRADA:-1}" = "1" ]; then cmd_entrada_interno; else log "CAMBIAR_ENTRADA=0: solo se avisó"; fi
  else
    if [ -f "$BLOCK_STATE" ]; then rm -f "$BLOCK_STATE"; evento entry_ok "La entrada $ENTRADA_ACTUAL vuelve a responder desde Rusia"; fi
  fi
}

# ---- ENTRADA: cambio ----
persistir_entradas() { # vuelve a poner las IPs de entrada extra al arrancar
  cat > /etc/systemd/system/$UNIT-entrada.service <<UNITF
[Unit]
Description=Carlos VPN — IPs de entrada flotantes
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'for i in \$(cat $ENTRY_LIST 2>/dev/null); do ip addr add \$i/32 dev $IFACE 2>/dev/null || true; done'
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
UNITF
  systemctl daemon-reload; systemctl enable -q $UNIT-entrada.service
}
dominio_nodo() { curl -sS --max-time 15 -X POST "$PANEL_URL/api/node/ping" -H "X-Node-Key: $NODE_KEY" | pyj "print((d.get('record','')+'.'+d.get('domain','')) if d.get('record') else '')"; }
cmd_entrada_interno() {
  [ -n "${NODE_KEY:-}" ] || die "falta NODE_KEY: sin ella el backend no puede cambiar el DNS"
  local fqdn vieja=$ENTRADA_ACTUAL nueva
  fqdn=$(dominio_nodo) || true
  [ -n "$fqdn" ] || die "el backend no devolvió el subdominio de este nodo (¿NODE_KEY correcta? ¿subdominio puesto en el panel?)"
  nueva=$(nueva_flotante "${SALIDA_IP:-}")
  ip addr add "$nueva/32" dev "$IFACE" 2>/dev/null || true
  # ¿Responde el nodo por la IP nueva? (la web señuelo del propio dominio por 443)
  if ! curl -sk --max-time 10 --resolve "$fqdn:${PUERTO:-443}:$nueva" "https://$fqdn:${PUERTO:-443}/" -o /dev/null; then
    ip addr del "$nueva/32" dev "$IFACE" 2>/dev/null || true; up PATCH "/ip_address/$nueva" '{"ip_address":{"mac":""}}' >/dev/null || true; up DELETE "/ip_address/$nueva" >/dev/null || true
    evento entry_failed "La IP nueva $nueva no respondió en $fqdn:${PUERTO:-443}"; die "el nodo no responde por $nueva; no se cambió nada"
  fi
  echo "$nueva" >> "$ENTRY_LIST"; persistir_entradas
  local r; r=$(curl -sS --max-time 40 -X POST "$PANEL_URL/api/node/dns" -H "X-Node-Key: $NODE_KEY" -H "Content-Type: application/json" --data "{\"ip\":\"$nueva\"}" -w '\n%{http_code}') || true
  if [[ "${r##*$'\n'}" != 2* ]]; then evento entry_failed "IP $nueva lista en el nodo, pero el DNS de $fqdn no se pudo cambiar: ${r%$'\n'*}"; die "no se pudo cambiar el DNS (la IP $nueva quedó puesta; reintenta '$0 entrada' o cambia el DNS a mano)"; fi
  ENTRADA_ACTUAL=$nueva
  evento entry_rotated "Entrada $vieja → $nueva ($fqdn). La vieja se libera en ${HORAS_ENTRADA_VIEJA:-6} h"
  log "entrada: $vieja → $nueva ($fqdn)"
  # La vieja sigue unas horas (quien tenga el DNS viejo en caché) y luego se quita y se libera. La principal nunca se libera.
  if [ "$vieja" != "$MAIN_IP" ]; then
    systemd-run --quiet --unit "$UNIT-liberar-${vieja//./-}" --on-active="${HORAS_ENTRADA_VIEJA:-6}h" "$INSTALL_PATH" liberar "$vieja" || log "no se pudo programar la liberación de $vieja"
  fi
}
cmd_entrada() { requiere_root; requiere_cmds; cargar_conf; cargar_servidor; salida_actual; entrada_actual; cmd_entrada_interno; }
cmd_liberar() {
  local ipx=${1:-}; es_ipv4 "$ipx" || die "uso: $0 liberar <IP>"
  requiere_root; requiere_cmds; cargar_conf; cargar_servidor; salida_actual
  [ "$ipx" != "${SALIDA_IP:-}" ] || die "$ipx es la salida actual"
  [ "$ipx" != "$(tail -1 "$ENTRY_LIST" 2>/dev/null || true)" ] || die "$ipx es la entrada actual"
  ip addr del "$ipx/32" dev "$IFACE" 2>/dev/null || true
  sed -i "/^${ipx//./\\.}$/d" "$ENTRY_LIST" 2>/dev/null || true
  [[ " $FLOATING " == *" $ipx "* ]] && liberar "$ipx" || { marcar_usada "$ipx"; log "$ipx no es flotante de este servidor: solo se quitó del nodo"; }
}

cmd_probar() {
  requiere_root; requiere_cmds; cargar_conf; cargar_servidor; salida_actual; entrada_actual
  echo "UpCloud: OK · servidor $SERVER · zona $ZONE · interfaz $IFACE ($MAC)"
  echo "IP principal: $MAIN_IP · entrada: $ENTRADA_ACTUAL · salida: ${SALIDA_IP:-(sin salida-ip.sh)}"
  echo "Flotantes de este servidor: ${FLOATING:-ninguna}"
  if [ -n "${NODE_KEY:-}" ]; then echo "Backend: $(curl -sS --max-time 15 -X POST "$PANEL_URL/api/node/ping" -H "X-Node-Key: $NODE_KEY" || echo 'sin respuesta')"; else echo "Backend: sin NODE_KEY (no habrá avisos ni cambio de DNS)"; fi
}
cmd_estado() {
  cmd_probar || true
  systemctl list-timers "$UNIT-*" --no-pager 2>/dev/null || true
  journalctl -t carlosvpn-rotar-ip -n 15 --no-pager 2>/dev/null || true
}
cmd_instalar() {
  requiere_root; requiere_cmds
  install -m 755 "$(readlink -f "$0")" "$INSTALL_PATH"
  [ -f "$CONF" ] || { crear_conf; echo "Rellena $CONF (UPCLOUD_TOKEN y NODE_KEY) y ejecuta: carlosvpn-rotar-ip probar"; }
  cat > /etc/systemd/system/$UNIT-salida.service <<UNITF
[Unit]
Description=Carlos VPN — rotar la IP de salida
After=network-online.target
[Service]
Type=oneshot
ExecStart=/bin/sh -c '. $CONF; [ "\$ROTAR_SALIDA" = "1" ] || exit 0; exec flock -n /run/$UNIT.lock $INSTALL_PATH salida'
UNITF
  cat > /etc/systemd/system/$UNIT-salida.timer <<UNITF
[Unit]
Description=Carlos VPN — rotar la IP de salida cada día (de madrugada en Rusia)
[Timer]
OnCalendar=*-*-* 00:30:00 UTC
RandomizedDelaySec=90min
Persistent=true
[Install]
WantedBy=timers.target
UNITF
  cat > /etc/systemd/system/$UNIT-revisar.service <<UNITF
[Unit]
Description=Carlos VPN — revisar la IP de entrada desde Rusia
After=network-online.target
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'exec flock -n /run/$UNIT.lock $INSTALL_PATH revisar'
UNITF
  cat > /etc/systemd/system/$UNIT-revisar.timer <<UNITF
[Unit]
Description=Carlos VPN — revisar la entrada cada 30 min
[Timer]
OnBootSec=10min
OnUnitActiveSec=30min
RandomizedDelaySec=5min
[Install]
WantedBy=timers.target
UNITF
  systemctl daemon-reload
  systemctl enable --now -q $UNIT-salida.timer $UNIT-revisar.timer
  log "instalado: salida a diario (~00:30–02:00 UTC) y revisión de la entrada cada 30 min"
}

case "${1:-}" in
  instalar) cmd_instalar ;;
  probar)   cmd_probar ;;
  estado)   cmd_estado ;;
  salida)   cmd_salida ;;
  revisar)  cmd_revisar ;;
  entrada)  cmd_entrada ;;
  liberar)  cmd_liberar "${2:-}" ;;
  *) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
