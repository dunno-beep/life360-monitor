# Future VPS transport scaffold

This directory is a **documentation-only scaffold** for a future self-hosted
VPS transport. It is not wired into `sync` or `synci` and is not selected by any
app setting.

## Components

- `mosquitto`: TLS MQTT listener on `8883` plus MQTT-over-WebSocket TLS listener
  on `9001`, matching the relay's MQTT-over-WebSocket client path.
- `relay`: the existing `server/server.js` fallback relay running in Node 20.

## Before using it (future work)

1. Put CA/server certificates and keys in `deploy/vps/certs/`.
2. Create `deploy/vps/mosquitto.conf`'s password file as
   `deploy/vps/passwd` and mount it at `/mosquitto/config/passwd` (add the
   bind mount to `docker-compose.yml`).
3. Export `DEVICE_TOKEN`, `VIEWER_TOKEN`, and `CONTROL_TOKEN` in the shell or a
   local `.env` file next to the compose file.
4. Set `MQTT_URL=wss://mosquitto:9001/mqtt` or override it for an external host.
5. Wire an explicit "VPS relay" setting into the apps in a later phase.

No app currently points at these containers. The primary path remains Tailscale
embedded broker; `broker.emqx.io` remains the opt-in external fallback; LAN
NSD discovery remains the same-room fallback.
