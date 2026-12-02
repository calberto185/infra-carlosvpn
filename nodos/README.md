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
