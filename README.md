# artex-vpn

A self-contained **VPNGate egress sidecar** with **automatic IP rotation** for
tools that run in Docker and occasionally get their outbound IP blocked
(scanners, crawlers, autonomous agents such as ARTEX, etc.).

All VPN logic lives inside **one container**. The host's routing table and your
SSH session are never touched — only the sidecar's traffic goes through the
tunnel. Your tool talks to a small HTTP proxy (`artex-vpn:8888`); when an exit
IP gets blocked, the watchdog swaps to a fresh [VPNGate](https://www.vpngate.net/)
node automatically, while the proxy address your tool uses stays the same.

> ⚠️ **Scope / ethics.** This is meant for legitimate, authorized work (your own
> infrastructure, sanctioned security engagements, research). You are
> responsible for complying with the acceptable-use policy of VPNGate and of any
> system you reach through it. VPNGate relays are **volunteer-run and logged** —
> they are *not* private and *not* suitable for confidential traffic.

---

## How it works

```mermaid
flowchart LR
    subgraph host["VPS host (routing untouched)"]
      A["ARTEX / your tool"]
      B["artex-vpn sidecar"]
      R["rotate.sh / watch.sh"]
    end
    A -->|"HTTP proxy :8888"| B
    B -->|"OpenVPN tunnel"| C["VPNGate node"]
    C --> D["Internet"]
    R -.->|"restart with new node config"| B
```

* **`artex-vpn` container** runs `tinyproxy` (an HTTP/HTTPS proxy on `:8888`) plus
  an `openvpn` client. The proxy's egress flows through the VPN tunnel.
* **`rotate.sh`** pulls the live VPNGate relay list, picks a node, writes its
  config to `config/current.ovpn`, restarts the sidecar, and verifies the exit
  IP actually changed.
* **`watch.sh`** is a watchdog that calls `rotate.sh` automatically when it
  detects a dead tunnel or a burst of block-like responses — with cooldown and
  an hourly cap so it doesn't thrash.

Because only the container is on the VPN, a dropped or misbehaving tunnel can
never lock you out of SSH.

---

## Requirements

* A Linux host with **Docker** + **Docker Compose v2** (`docker compose …`).
* `/dev/net/tun` available and the container allowed `NET_ADMIN` (handled in the
  compose file).
* The tool you want to route (e.g. ARTEX) already running in Docker, so the
  sidecar can share its network.

---

## Project layout

```
artex-vpn/
├── docker-compose.yml        # the sidecar service + network wiring
├── Dockerfile                # debian + openvpn + tinyproxy
├── entrypoint.sh             # starts proxy, then openvpn (or idles if no config)
├── tinyproxy.conf            # HTTP proxy, private-range access only
├── rotate.sh                 # manual rotation: pick a VPNGate node & verify
├── watch.sh                  # auto-rotation watchdog (health + log signals)
├── artex-vpn-watch.service   # systemd unit for the watchdog
└── config/                   # current.ovpn is written here at runtime
```

---

## Setup

### 1. Point the sidecar at your tool's Docker network

```bash
docker network ls
```

Set the network name in `docker-compose.yml` under
`networks.artexnet.name` (commonly `artex_default`):

```yaml
networks:
  artexnet:
    external: true
    name: artex_default   # <- your tool's actual network
```

### 2. Build and start (proxy up, tunnel idle)

```bash
cd artex-vpn
docker compose up -d --build
```

### 3. Bring up a tunnel

```bash
chmod +x rotate.sh watch.sh
./rotate.sh            # any country
./rotate.sh JP         # optional: only Japanese nodes
```

On success it prints:

```
[rotate] UP — ARTEX now exits via: <exit-ip>
```

Verify from the host:

```bash
curl --proxy http://127.0.0.1:8888 https://api.ipify.org ; echo
# should print the VPN exit IP, NOT your VPS IP
```

### 4. Point your tool at the proxy

Set the HTTP **and** HTTPS proxy to:

```
http://artex-vpn:8888
```

* In **ARTEX**: set it as the MITM upstream proxy in settings.
* If your tool honours environment variables instead, add
  `HTTP_PROXY=http://artex-vpn:8888` and `HTTPS_PROXY=http://artex-vpn:8888`
  to its container and recreate it.

---

## Automatic rotation

Run the watchdog in the foreground to try it:

```bash
./watch.sh
```

Or install it as a service so it survives reboots and SSH disconnects:

```bash
sudo cp artex-vpn-watch.service /etc/systemd/system/
# edit WorkingDirectory + ExecStart to your actual path (e.g. /home/<user>/artex-vpn)
sudo systemctl daemon-reload
sudo systemctl enable --now artex-vpn-watch
sudo journalctl -u artex-vpn-watch -f
```

### What triggers a rotation

| Signal   | Condition | Default |
|----------|-----------|---------|
| `health` | Consecutive failed probes through the proxy (tunnel dead / host-IP leak / canary blocked) | 3 in a row |
| `logs`   | Block-like lines in your tool's container logs within a sliding window | 5 within 60 s |

Protections: a **cooldown** after each rotation and a **hard cap** of rotations
per hour (above it, the watchdog only warns).

### Configuration (environment variables)

Override these in the systemd unit (`Environment=…`) or on the command line
(`MODE=logs ./watch.sh`):

| Variable | Default | Meaning |
|----------|---------|---------|
| `MODE` | `both` | `health`, `logs`, or `both` |
| `INTERVAL` | `15` | seconds between health checks |
| `HEALTH_THRESHOLD` | `3` | consecutive health failures before rotating |
| `LOG_WINDOW` | `60` | sliding window (s) for log hits |
| `LOG_THRESHOLD` | `5` | block-like log lines in the window before rotating |
| `LOG_PATTERN` | *(see script)* | extended-regex for block signals; **tune to your tool's logs** |
| `COOLDOWN` | `90` | seconds to wait after a rotation |
| `MAX_PER_HOUR` | `8` | hard cap on rotations per hour |
| `COUNTRY` | *(empty)* | restrict to a VPNGate country code (e.g. `JP`) |
| `ARTEX_CONTAINER` | `artex-artex-1` | container whose logs to watch |
| `PROXY` | `http://127.0.0.1:8888` | proxy endpoint used for health checks |

> **Tip:** the default `LOG_PATTERN` is a best guess. Once you see how your tool
> actually prints blocks/timeouts, narrow the pattern so it fires on the right
> lines and not on noise (the `timeout` token in particular can be chatty).

---

## Limitations

* **HTTP(S) only.** `tinyproxy` proxies web traffic, not arbitrary raw sockets.
  If you need *all* protocols through the VPN, run your tool directly in the
  sidecar's network namespace instead of using the proxy:

  ```yaml
  # on your tool's container, instead of its own network:
  network_mode: "service:vpn"
  ```

* **VPNGate realities.** Nodes are volunteer-run, logged, often slow, and
  frequently blacklisted by targets. This project is good for *"I need a
  different exit IP now"*, not for privacy or stability. For stable, controlled
  exits, run your own WireGuard/OpenVPN endpoints (e.g. on free-tier cloud VMs)
  and adapt `rotate.sh` to cycle through them.

* **Keep the proxy internal.** Port `8888` is bound to `127.0.0.1` on the host
  and `tinyproxy.conf` only allows private ranges. Do not expose it publicly —
  open proxies get abused within minutes.

---

## Troubleshooting

| Symptom | Likely cause / fix |
|---------|--------------------|
| `no working node in this batch` for every node | Missing `/dev/net/tun` or `NET_ADMIN`. Check `docker logs --tail 40 artex-vpn`. |
| `curl --proxy …` returns your VPS IP | No tunnel up yet — run `./rotate.sh`. |
| Tool can't reach `artex-vpn:8888` | Sidecar isn't on the same Docker network — fix `networks.artexnet.name`. |
| Watchdog restarts constantly | Wrong `WorkingDirectory`/`ExecStart` path in the systemd unit. |
| `journalctl` shows nothing as a normal user | Use `sudo journalctl …`, or `sudo usermod -aG systemd-journal <user>`. |

---

## License

MIT - see `LICENSE`. VPNGate and any upstream tools keep their own licenses and
usage policies.
