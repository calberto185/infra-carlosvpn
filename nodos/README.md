# Nodos — IP de salida separada (`salida-ip.sh`)

**Problema:** en nuestros nodos el cliente entra y sale por la misma IP. Cualquier app rusa que el cliente abre con el VPN encendido puede ver y reportar esa IP, y a las 12–24 h la bloquean.

**Solución:** los clientes siguen conectando a la IP de **entrada** (la del subdominio `srv-…`), pero el tráfico de los usuarios sale a internet por otra IP de **salida**. Si una app reporta "la IP del VPN", reporta la de salida. Esa IP puede quemarse y se cambia en un minuto sin tocar DNS, panel ni suscripciones.

No depende del panel, de la versión de Xray ni del generador: funciona sobre cualquier nodo ya instalado.

## Cómo funciona

- La IP de salida se agrega como alias `/32` en la interfaz pública.
- Una regla SNAT (iptables, cadena `CVPN_SALIDA`) reescribe el origen **solo de las conexiones nuevas** que el servidor abre hacia afuera, es decir, el tráfico de los usuarios.
- Las respuestas a los clientes (TCP y UDP, incluido Hysteria2) siguen saliendo por la IP de entrada.
- El servicio systemd `carlosvpn-salida-ip` la reaplica al reiniciar.
- El timer `carlosvpn-salida-ip-vigilar` comprueba cada 2 minutos que la salida funciona. Si falla 3 veces seguidas, quita el SNAT para no dejar a los usuarios sin internet y lo deja registrado en `journalctl -t carlosvpn-salida-ip`. Cuando la salida vuelve a responder, lo reactiva solo.

## Pasos (UpCloud)

1. Panel de UpCloud → **Network → Floating IPs** → crear una IPv4 en la misma zona y **asignarla a este servidor**. No uses "Create interface → Public network interface": esa IP queda en otra interfaz y el SNAT por `eth0` se descartaría.
2. Instalar, **después** de los scripts del nodo (prep, certificado, decoy, SSH, verificación):
   ```
   scp infra/nodos/salida-ip.sh root@<IP_ENTRADA>:/root/
   ssh root@<IP_ENTRADA> 'bash /root/salida-ip.sh instalar <IP_SALIDA>'
   ```
   El script primero prueba que internet responde por la IP de salida. Si no, no cambia nada. Después activa el SNAT y comprueba que internet ve la IP de salida; si no la ve, deshace todo.
3. Comprobar: `carlosvpn-salida-ip estado` → Entrada, Salida, `SNAT: activo` e `Internet ve: <IP_SALIDA>`.
4. Desde un cliente con el VPN encendido, `ifconfig.me` debe mostrar la **IP de salida**.

## Operación

- **La IP de salida se quemó:** crear otra Floating IP, asignarla al servidor y ejecutar `carlosvpn-salida-ip cambiar <IP_NUEVA>`. Luego borrar la vieja en UpCloud.
- **Volver a como estaba:** `carlosvpn-salida-ip quitar`.
- Con la salida activa, `curl api.ipify.org` en el nodo muestra la IP de **salida**. Los scripts de verificación que usan ipify mostrarán esa IP; es lo esperado.

## Probado

Se probó en una red simulada con espacios de nombres de Linux:
- La salida se ve con la IP 2.
- TCP entrante a la IP 1 responde.
- Un cliente UDP conectado a la IP 1 recibe la respuesta desde la IP 1, que es el caso de Hysteria2.
- Una IP que no llega a internet se rechaza sin cambiar nada.
- La vigilancia quita y reactiva el SNAT cuando corresponde.
- `cambiar` y `quitar` funcionan.

**Falta:** probarlo en un servidor real de UpCloud con una Floating IP.

---

# Nodos — rotación automática de IPs (`rotar-ip.sh`)

Requiere `salida-ip.sh` ya instalado. Funciona con **UpCloud** y con **Cherry Servers** (`PROVEEDOR=upcloud|cherry` en la conf). Hace dos cosas solo, con la API del proveedor:

- **Salida, a diario** (entre 00:30 y 02:00 UTC, de madrugada en Rusia): pide una IP flotante **nueva**, la asigna a este servidor, cambia la salida (`carlosvpn-salida-ip cambiar`, que primero comprueba que funciona) y **libera** la vieja. Los clientes no notan nada.
- **Entrada, solo si se bloquea**: cada 30 min revisa desde nodos rusos de check-host.net que el puerto 443 de la entrada responde. Si dos revisiones seguidas fallan desde Rusia (y desde fuera sí responde), pide otra IP flotante, la pone como nueva entrada, comprueba que el nodo responde por ella y pide al backend que cambie el DNS de su subdominio. La entrada vieja sigue unas horas (`HORAS_ENTRADA_VIEJA`) y luego se libera (la IP principal del servidor nunca se libera).
- Nunca reutiliza una IP que ya pasó por el nodo (`/etc/carlosvpn/ips-usadas`).
- Avisa al panel de cada evento; los bloqueos y fallos te llegan por Telegram/WhatsApp/correo.

## Pasos (una vez por nodo)

1. **UpCloud → People → Create subaccount** (solo API, acceso solo a este servidor) → en esa subcuenta crea un **API token** con *Allowed IP* = la IP **principal** del nodo. (El script llama a UpCloud por la IP principal, aunque la salida esté activa.) Si la subcuenta no puede crear IPs flotantes, usa un token de la cuenta principal, igualmente limitado a la IP del nodo.
2. **Panel → 🔁 Rotación de IPs**: pega una vez el token de GoDaddy (queda cifrado en el backend) y **Agregar nodo** con su subdominio (p. ej. `srv-finland-16` · `carlosvm.me`). Copia la clave que aparece (se muestra una sola vez).
3. En tu Mac:
   ```
   scp infra/nodos/rotar-ip.sh root@<IP_NODO>:/root/
   ssh root@<IP_NODO> 'bash /root/rotar-ip.sh instalar'
   ssh root@<IP_NODO>
   nano /etc/carlosvpn/rotar-ip.conf      # UPCLOUD_TOKEN=…  NODE_KEY=…
   carlosvpn-rotar-ip probar               # UpCloud OK, IPs, y respuesta del backend
   carlosvpn-rotar-ip salida               # primera rotación a mano para verla funcionar
   ```
4. Comprueba desde un cliente con el VPN encendido que `ifconfig.me` muestra la IP nueva de salida.

### Cherry Servers (en vez del paso 1)

- En Cherry la IP principal del VPS ya es flotante y sin puerta de enlace; las flotantes extra se **asignan al servidor** (misma región y mismo proyecto) y se ponen como `/32` en `eth0`. El script hace las dos cosas.
- **Portal de Cherry → icono de usuario → API keys** → crea una key. Va solo en `/etc/carlosvpn/rotar-ip.conf` del nodo (chmod 600); nunca la pegues en un chat.
- En la conf:
  ```
  PROVEEDOR=cherry
  CHERRY_TOKEN=…
  CHERRY_SERVER_ID=1090648     # número del servidor en el portal (vacío = lo busca solo por la IP)
  NODE_KEY=…
  ```
- `carlosvpn-rotar-ip probar` debe decir `Cherry: OK · servidor … · zona/región … · proyecto …` y listar la flotante de salida actual.
- Cherry cobra las IPs flotantes por hora del **saldo prepagado**: si el saldo llega a 0 no se pueden crear IPs y la rotación falla (avisa y mantiene la salida actual).

## Operación

- `carlosvpn-rotar-ip estado`: IPs, próximas ejecuciones y últimos registros.
- `carlosvpn-rotar-ip entrada`: cambiar la entrada ahora (p. ej. si los clientes reportan caída y check-host no lo ve).
- `CAMBIAR_ENTRADA=0` en la conf: solo avisa del bloqueo, no cambia la entrada.
- `ROTAR_SALIDA=0`: pausa la rotación diaria.
- Costo: UpCloud y Cherry cobran las IPs flotantes por hora; al liberar la vieja, cada nodo mantiene 1 de salida (+1 de entrada si se cambió).
- **Probar Hysteria2 (UDP) después del primer cambio de entrada**: debe responder por la IP flotante nueva. Si no, revisa el nodo antes de dejar `CAMBIAR_ENTRADA=1`.
