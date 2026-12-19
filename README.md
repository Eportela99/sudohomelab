# sudo homelab

One-line installers and **pre-wired stacks** for Proxmox, TrueNAS SCALE, Ubuntu Server, Windows and macOS, plus an AI advisor that tells you what your hardware can run.

> Status: early preview. Scripts are added one at a time. Check the table below for what's ready.

## Projects

Each project is a folder with one subfolder per platform (`linux/`, `truenas/`, `proxmox/`, `windows/`, `macos/`).

| Project | What's inside | Status |
| --- | --- | --- |
| [Media_Stack](Media_Stack) | Jellyfin/Plex, Seerr, *arr apps, downloaders, pre-wired | 🧪 Beta: Ubuntu, TrueNAS · Proxmox and Windows written, still in testing |
| [Dashboards](Dashboards) | Homarr, Homepage, CasaOS, Glance | Planned |
| [AdBlock_DNS_Proxy](AdBlock_DNS_Proxy) | Private DNS Stack: Pi-hole + Unbound + Nginx Proxy Manager, app names like `jellyfin.home` | 🧪 Beta: Ubuntu, Proxmox, TrueNAS |
| [Self_Hosted_Cloud](Self_Hosted_Cloud) | Cloud Stack: Nextcloud + Office, Immich, Vaultwarden, Stirling PDF, Obsidian, on one folder tree | 🧪 Beta: Ubuntu, Proxmox, TrueNAS |
| [AI_Tools](AI_Tools) | MCP Server (tools + model router + Open WebUI), AI Node (picks and installs a model for your GPU), model catalog | 🧪 Beta: MCP Server on Ubuntu and Proxmox, AI Node on Linux/WSL |
| [Home_Automation](Home_Automation) | Home Assistant, MQTT, Zigbee2MQTT, Node-RED | Planned |
| [Books_Audiobooks](Books_Audiobooks) | Audiobookshelf, Komga, Kavita, Calibre-Web | Planned |
| [VPN_Remote_Access](VPN_Remote_Access) | Tailscale, Headscale, WireGuard, Cloudflare Tunnel | Planned |
| [Monitoring_Management](Monitoring_Management) | Monitoring Stack: Uptime Kuma + Beszel + ntfy, plus Dozzle, Portainer | 🧪 Beta: Ubuntu, Proxmox, TrueNAS |
| [website](website) | The sudo homelab site (Vite + React) | Live preview |

### Quick start: Media Stack on Ubuntu

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/Eportela99/sudohomelab/main/Media_Stack/linux/media-stack.sh)"
```

More, including TrueNAS: [Media_Stack/README.md](Media_Stack/README.md).

### Quick start: Private DNS Stack on Ubuntu

Pi-hole ad blocking, Unbound private DNS, and Nginx Proxy Manager so your apps get names like `https://jellyfin.home` (at home and over Tailscale). Run it again for a menu to add, list and delete names.

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/Eportela99/sudohomelab/main/AdBlock_DNS_Proxy/linux/pihole.sh)"
```

More: [AdBlock_DNS_Proxy/README.md](AdBlock_DNS_Proxy/README.md).

### Quick start: Cloud Stack on Ubuntu

Nextcloud with Office, Calendar, Mail and Notes, plus Immich, Vaultwarden, Stirling PDF and Obsidian, all on one folder tree behind HTTPS. Run it again for a menu to lock Vaultwarden sign-ups, back up or uninstall.

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/Eportela99/sudohomelab/main/Self_Hosted_Cloud/linux/cloud.sh)"
```

More, including Proxmox and TrueNAS: [Self_Hosted_Cloud/README.md](Self_Hosted_Cloud/README.md).

## Website

The site lives in `website/` (Vite + React). The stack scripts, categories and wiring diagrams are
driven by `website/src/data/catalog.js`. Per-app installs come from the app manifests instead:
`apps/<id>/app.yaml` is compiled into `dist/apps.json`, and the site reads that, so an app's ports,
resources and the platforms it is **tested** on are never typed twice.

```bash
cd website
npm install
npm run dev
npm run readmes   # regenerate the project folders' READMEs from the catalog
npm run catalog   # pull dist/apps.json into the site (npm run build does this too)
```

## Read before you run

Piping a script into a shell means trusting it. Every script here is plain bash: read it first.
