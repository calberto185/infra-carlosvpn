# Remnawave — plantillas de suscripción con ruteo

Objetivo: que el cliente mande **lo ruso directo** (las apps rusas no ven la IP de nuestros nodos), **lo bloqueado en Rusia por el VPN**, y que pueda **cambiar solo de nodo** cuando uno cae. Es lo mismo que hace Panda VPN con su suscripción JSON.

Listas de dominios e IPs: **RoscomVPN** (`github.com/hydraponique/roscomvpn-geosite` y `roscomvpn-geoip`). Se actualizan solas. Etiquetas usadas: `category-ru`, `whitelist`, `category-geoblock-ru`, `youtube`, `telegram`, `google-play`, `github`, `geoip:direct`, entre otras.

| Archivo | Tipo en Remnawave | Para quién |
|---|---|---|
| `plantillas/xray-json-por-servidor.json` | XRAY_JSON (plantilla por defecto) | Happ, INCY: cada servidor de la lista |
| `plantillas/xray-json-auto.json` | XRAY_JSON (asignada a un host virtual "⚡ Auto") | Happ, INCY: un servidor que elige el más rápido y cambia si uno cae |
| `plantillas/mihomo.yaml` | MIHOMO (plantilla por defecto) | FlClashX y clientes Mihomo (grupo `VPN` con `AUTO`) |
| `reglas/reglas-respuesta.json` | Response Rules | Happ/INCY → JSON, Mihomo → YAML, resto como antes |

El perfil de ruteo que Happ necesita (archivos geo + DNS) lo envía el **backend** en la cabecera `routing` (`backend-carlosvpn/src/aggregator/happ-routing.json`). Sin esa cabecera, Happ no tendría las listas `geosite:category-ru` y el JSON fallaría al cargar.

## Qué va por dónde

1. IPs y dominios privados → directo.
2. Publicidad (`category-ads`, `win-spy`) → bloqueado.
3. QUIC (UDP 443) → bloqueado: los navegadores pasan a TCP, que va mejor por Reality.
4. Bloqueado o geobloqueado en Rusia (`category-geoblock-ru`, YouTube, Telegram, Google Play, GitHub, DeepMind, anuncios de Twitch) → VPN.
5. Ruso (`category-ru`, `whitelist`, `geoip:direct`) y servicios pesados (Apple, Microsoft, Steam, juegos, Twitch, torrents) → directo.
6. Todo lo demás → VPN.

DNS: los dominios rusos se resuelven con Yandex (77.88.8.8) en directo; el resto con Google (8.8.8.8) por el túnel.

## ⚠️ Orden obligatorio

**Primero las plantillas en el panel, después el backend.** El backend manda a Happ los archivos geo de RoscomVPN, que **no tienen** `geoip:ru` ni `geosite:ru`: traen `geoip:direct`, `geoip:whitelist` y `geoip:private`. Una plantilla vieja con `geoip:ru` hace que Happ diga *"geoip.dat missing section: RU"* y no conecte (pasó el 2 de diciembre de 2026). Antes de desplegar, comprueba que ninguna plantilla XRAY_JSON del panel ni de un host tenga `geoip:ru`:

```
curl -s -A "Happ/3.0" "https://vpn.carlosvm.me/s/<token>" | grep -oE '"geo(ip|site):[^"]+"' | sort | uniq -c
```

En las plantillas, los dominios rusos se escriben como `domain:ru`, `domain:xn--p1ai` (.рф), `domain:xn--p1acf` (.рус) y `domain:xn--p1ag` (.дети), no con `regexp`.

## Aplicar en el panel (una vez)

1. **Templates → XRAY_JSON:** crear `CarlosVPN por servidor` con `xray-json-por-servidor.json` y marcarla por defecto.
2. **⚡ Auto:** se hace desde el panel admin (ver la sección siguiente); no hace falta crear la plantilla a mano.
3. **Templates → MIHOMO:** crear `CarlosVPN Mihomo` con `mihomo.yaml` y marcarla por defecto.
4. **Hosts:** todos los inbounds del pool deben estar en el squad de los usuarios (si no, Remnawave los salta).
5. **Response Rules:** reemplazar por `reglas/reglas-respuesta.json` (conserva las dos reglas "System critical").
6. **Backend:** desplegar la versión con la cabecera `routing` y `SUB_UPDATE_INTERVAL_HOURS=1`.

## ⚡ Auto desde el panel admin

**panelvpn.carlosvm.me → Servidores → ⚡ Auto** (en cada panel Remnawave):

1. Activar **En el pool** en los hosts sanos (pone la etiqueta `POOL`; conserva las demás). Recomendado: los VLESS Reality (raw y XHTTP).
2. Pulsar **Aplicar**. El backend, por la API del panel:
   - crea o actualiza la plantilla XRAY_JSON `CarlosVPN Auto` con `backend-carlosvpn/src/admin/remna-templates/xray-json-auto.json` (esa es la copia que se aplica; `plantillas/xray-json-auto.json` de aquí debe ser igual);
   - crea el host **⚡ Auto** clonando el primer host del pool, con etiqueta `AUTO`, esa plantilla, visible y excluido de las suscripciones que no son JSON de Xray (Mihomo ya tiene su grupo `AUTO`; v2rayNG y similares no entienden el balanceador);
   - lo pone primero en la lista.
3. Se puede pulsar **Aplicar** las veces que haga falta: solo corrige lo que falte (p. ej. tras cambiar la plantilla).

Cuando se bloquea un nodo, basta con quitarlo del pool (o desactivar su host): el ⚡ Auto deja de usarlo en la siguiente actualización de la suscripción (1 h) y, mientras tanto, pasa solo a otro porque el nodo caído no responde a la medición.

## Comprobar

- Pedir la suscripción con `curl -s -A "Happ/3.0" https://vpn.carlosvm.me/s/<token> | head -c 400` → debe ser un JSON (`[...]`), y `curl -sI -A "Happ/3.0" ...` debe mostrar `routing: happ://routing/onadd/...`.
- Happ: Settings → Routing debe mostrar el perfil **Carlos VPN** con geosite/geoip de RoscomVPN, como en Panda.
- FlClashX: deben aparecer los grupos `VPN` y `AUTO`.
- Con el VPN encendido, `2ip.ru` (ruso) debe mostrar la IP real del cliente y `ifconfig.me` la IP del nodo.

## Notas

- El host "⚡ Auto" mide la latencia de los nodos del pool cada 5 minutos (3 muestras, `gstatic.com/generate_204`). Si todos fallan, usa el primero del pool.
- Las plantillas se validaron con Xray 26.11.9 y Mihomo 1.19.34 (`-test`). También se comprobó con Xray qué destinos salen directo y cuáles por el VPN. Un dominio ruso que no esté en las listas sale directo por su IP (`geoip:direct`) cuando el DNS lo resuelve.
- Cambiar las listas: editar las tres plantillas y `happ-routing.json` del backend a la vez, para que todos los clientes se comporten igual.
