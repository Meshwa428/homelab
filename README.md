# 🏠 Homelab

A self-hosted, Docker-based homelab running on Debian — structured, automated, and built for easy recovery.

> **Stack:** Docker Compose · Traefik · Tailscale · AdGuard Home · Lab CLI automation

---

## Table of Contents

- [Overview](#overview)
- [Architecture](#architecture)
- [Quick Start](#quick-start)
- [Project Structure](#project-structure)
- [Services](#services)
- [How-To Guides](#how-to-guides)
- [Manage Services with the Lab CLI](#manage-services-with-the-lab-cli)
- [Backup and Restore](#backup-and-restore)
- [Rotate Secrets](#rotate-secrets)
- [Generate or Renew TLS Certificates](#generate-or-renew-tls-certificates)
- [Trust the Local CA on a Device](#trust-the-local-ca-on-a-device)
- [Reference](#reference)
  - [Lab CLI Commands](#lab-cli-commands)
  - [Service Registry](#service-registry)
  - [Networking](#networking)
  - [Secrets and Environment Variables](#secrets-and-environment-variables)
  - [Git Policy](#git-policy)
- [Explanation](#explanation)
  - [Why Traefik over NPM](#why-traefik-over-npm)
  - [The Tailscale Sidecar Pattern](#the-tailscale-sidecar-pattern)
  - [Auto-Discovery and Boot Order](#auto-discovery-and-boot-order)
  - [Why Bind Mounts over Named Volumes](#why-bind-mounts-over-named-volumes)

---

## Overview

This repository contains the complete configuration for a personal homelab. Every service runs in Docker Compose. The repo is structured so that:

- **Configuration is version-controlled.** All `compose.yml` files, scripts, and config templates live here.
- **Secrets are never committed.** A single `shared/.env` file holds all credentials, gitignored by default.
- **Data is recoverable.** Bind mounts make all runtime data visible, inspectable, and easy to back up.
- **Operations are automated.** A single unified `./lab` CLI tool handles starting, stopping, healing, inspecting, and managing AI models.

---

## Architecture

```
                        Your Device
                             │
                    Tailscale VPN (WireGuard)
                             │
              ┌──────────────┼──────────────┐
              │              │              │
         ts-traefik       ts-dns         tailscale
         (Traefik)      (AdGuard)       (host VPN)
              │              │
    ┌─────────┴─────┐   DNS rewrites
    │  proxy network │   *.home.meshwa.space
    │                │   → ts-traefik IP
    │  ┌──────────┐  │
    │  │portainer │  │
    │  │open-webui│  │
    │  │ vscode   │  │
    │  │llama-swap│  │
    │  │copyparty │  │
    │  └──────────┘  │
    └────────────────┘
```

**Traffic flow for `https://portainer.home.meshwa.space`:**

1. Device sends DNS query → resolved by AdGuard (via Tailscale Split DNS)
2. AdGuard wildcard rewrite returns the Tailscale IP of `ts-traefik`
3. Request reaches Traefik over Tailscale VPN
4. Traefik matches the `Host` rule from the container label → forwards to portainer on the `proxy` Docker network
5. Response returns through Traefik with the wildcard TLS cert

---

## Quick Start

### Prerequisites

- Debian/Ubuntu server with Docker and Docker Compose installed
- `openssl` and `rsync` available
- A Tailscale account with an auth key

### 0. Optimize Docker Storage (Recommended for Fresh Server Setup)

On most default Linux installations, the root partition (`/`) is quite small, while the `/home` partition holds the vast majority of your disk space. Since Docker defaults to storing all images, containers, and volumes under `/var/lib/docker` (which lives on the root partition), you will quickly run out of space. 

To permanently resolve this, configure Docker to store all data under `/home/docker`:

1.  **Configure the Docker daemon:**
    If you have already cloned this repository, copy the pre-configured storage template:
    ```bash
    sudo cp shared/daemon.json.example /etc/docker/daemon.json
    ```
    *If you are on a completely fresh server and haven't cloned this repository yet, manually create `/etc/docker/daemon.json` with these contents:*
    ```json
    {
      "dns": ["8.8.8.8", "1.1.1.1"],
      "data-root": "/home/docker"
    }
    ```

2.  **Initialize the directory & restart Docker:**
    ```bash
    sudo mkdir -p /home/docker
    sudo systemctl restart docker
    ```

3.  **Verify the new storage path:**
    ```bash
    docker info | grep "Docker Root Dir"
    # Should output: Docker Root Dir: /home/docker
    ```

### 1. Clone and configure secrets

```bash
git clone <your-repo-url> ~/homelab
cd ~/homelab
cp shared/.env.example shared/.env
nano shared/.env    # fill in all values
```

### 2. Create symlinks for services that need secrets

Each service that reads `shared/.env` needs a local symlink so Docker Compose can find it:

```bash
ln -s /home/meshwa/homelab/shared/.env core/dns/.env
ln -s /home/meshwa/homelab/shared/.env core/vpn/.env
ln -s /home/meshwa/homelab/shared/.env core/traefik/.env
ln -s /home/meshwa/homelab/shared/.env services/vscode/.env
ln -s /home/meshwa/homelab/shared/.env services/open-webui/.env
ln -s /home/meshwa/homelab/shared/.env apps/honeygain/.env
```

### 3. Generate TLS certificates

```bash
chmod +x lab scripts/hf-pull.sh scripts/gen-certs.sh scripts/manage.sh scripts/backup.sh scripts/restore.sh
./scripts/gen-certs.sh
```

Trust `core/traefik/certs/ca.crt` on each device — see [Trust the Local CA on a Device](#trust-the-local-ca-on-a-device).

### 4. Create the shared Docker network

```bash
./lab network
```

### 5. Configure DNS Resolution

To access your homelab services and SSH cleanly via your real domain `meshwa.space`, you can configure DNS records in your Vercel panel. 

#### A. Web Routing Wildcard (Recommended & Reboot-Resilient)
By adding a wildcard `A` record directly in your Vercel DNS settings pointing to the **Traefik Proxy container's Tailscale IP** (`100.110.246.20`), you completely avoid any "chicken-and-egg" bootstrapping problems during reboots. 
Even when the homelab is rebooting or offline, your devices can still instantly resolve `*.home.meshwa.space` via public DNS. Once the homelab finishes booting and Tailscale connects, everything works seamlessly! It is 100% secure since the private `100.x.y.z` range is only accessible to logged-in Tailscale devices.

1. Log in to your **Vercel Dashboard**.
2. Go to your account/team dashboard -> **Settings** -> **Domains**.
3. Select **meshwa.space** and click **View DNS Records** or click the domain to manage its records.
4. Add a new **DNS Record**:
   - **Type**: `A`
   - **Name**: `*.home` (matches any subdomain like `portainer.home.meshwa.space`)
   - **Value**: `100.110.246.20` (the Tailscale IP of your `ts-traefik` container)
5. Click **Add**.

#### B. Direct Host SSH Access (Optional)
Because SSH runs directly on the host machine (on port 22) rather than routing through the Traefik web proxy, you can map a dedicated DNS record pointing directly to the **Host's Tailscale IP** (`100.94.178.54`).

1. In your **Vercel DNS Records** page, add another record:
   - **Type**: `A`
   - **Name**: `home` (creates `home.meshwa.space` directly) or `ssh.home`
   - **Value**: `100.94.178.54` (the main Tailscale IP of the host machine)
2. Click **Add**.
3. You can now SSH directly into the homelab from your Tailscale devices using:
   ```bash
   ssh mesh@home.meshwa.space
   ```

#### C. Local DNS via AdGuard Home (Fallback / Offline Split-DNS)
If you prefer not to publish your private Tailscale IPs on public DNS servers, you can configure local DNS rewrites in AdGuard Home.

In AdGuard Home -> **Filters** -> **DNS Rewrites**:

| Domain | Target | Note |
|--------|--------|------|
| `*.home.meshwa.space` | `100.110.246.20` | Traefik Proxy IP |
| `home.meshwa.space` | `100.94.178.54` | Host Machine IP |

### 6. Start everything

```bash
./lab up
```

### 7. Install scheduled jobs

```bash
./lab cron install
```

All cron jobs live in [`system/crontab`](system/crontab) — this renders them for wherever the repo is cloned and writes them into your crontab inside a managed block (safe to re-run; other crontab lines are kept). Edit `system/crontab`, never `crontab -e`, then re-run the command. `./lab cron show` prints what is installed, `./lab cron remove` takes it out.

Requires `cron` enabled (`sudo systemctl enable --now cron`) and your user in the `docker` group; the installer warns if either is missing. Installed jobs:

| Schedule | Job |
|---|---|
| daily 03:00 | `scripts/idle-critical-update.sh` — idle-gated updates for vpn / dns / traefik |
| 3 min after boot, then every 10 min | `./lab heal netns` — re-attaches apps stuck on a stale Tailscale-sidecar network namespace (never starts stopped services) |

---

## Project Structure

```
homelab/
│
├── core/                         # Infrastructure services
│   ├── dns/                      # AdGuard Home + Tailscale sidecar
│   │   ├── compose.yml
│   │   ├── .env -> ../../shared/.env
│   │   ├── config/               # AdGuardHome.yaml (gitignored)
│   │   ├── data/                 # Query logs, filter cache (gitignored)
│   │   └── ts-dns-state/         # Tailscale identity (gitignored)
│   │
│   └── traefik/                  # Traefik reverse proxy + Tailscale sidecar
│   │   ├── compose.yml
│   │   ├── .env -> ../../shared/.env
│   │   ├── config/
│   │   │   ├── traefik.yml       # Static config (entrypoints, providers)
│   │   │   └── dynamic/
│   │   │       └── tls.yml       # Wildcard cert registration
│   │   ├── certs/                # CA + wildcard cert (gitignored)
│   │   └── ts-traefik-state/     # Tailscale identity (gitignored)
│   │
│   ├── vpn/                      # General-purpose Tailscale node (host network)
│   │   ├── compose.yml
│   │   ├── .env -> ../../shared/.env
│   │   └── state/                # Tailscale identity (gitignored)
│   │
│   └── management/
│       ├── portainer/            # Docker management UI
│       │   ├── compose.yml
│       │   └── data/             # Portainer DB, certs (root-owned, gitignored)
│       └── wud/                  # What's Up Docker (automatic image updates)
│           └── compose.yml
│
├── services/                     # Personal productivity and AI tools
│   ├── copyparty/                # File manager (replaces Filebrowser)
│   │   ├── compose.yml
│   │   └── config/               # copyparty.conf + hists/ (gitignored)
│   │
│   ├── llama-swap/               # Local LLM model proxy router
│   │   ├── compose.yml
│   │   ├── config.yaml           # Model registries & routing rules
│   │   └── models/               # Flat folder of GGUF files (gitignored)
│   │
│   ├── open-webui/               # ChatGPT-style UI for llama-swap
│   │   ├── compose.yml
│   │   ├── .env -> ../../shared/.env
│   │   └── data/                 # Open WebUI state (gitignored)
│   │
│   └── vscode/                   # Browser-based VS Code
│       ├── compose.yml
│       ├── .env -> ../../shared/.env
│       ├── config/               # Extensions, settings (gitignored)
│       └── projects/             # Your code
│
├── apps/                         # Miscellaneous standalone apps
│   └── honeygain/
│       ├── compose.yml
│       └── .env -> ../../shared/.env
│
├── shared/
│   ├── .env                      # Real secrets — GITIGNORED
│   ├── .env.example              # Template — committed to git
│   └── networks.yml              # Reserved for shared network definitions
│
├── scripts/
│   ├── manage.sh                 # Service manager (called by lab)
│   ├── services.dep              # Dependency declarations for boot order
│   ├── backup.sh                 # Backup automation
│   ├── restore.sh                # Restore automation
│   ├── gen-certs.sh              # Local CA + wildcard cert generator
│   └── hf-pull.sh                # HuggingFace model downloader script
│
├── backups/                      # Backup archives — GITIGNORED
├── lab                           # Unified CLI entry point for all operations
└── .gitignore
```

---

## Services

| Service | URL | Purpose |
|---------|-----|---------|
| **Traefik** | — | Reverse proxy, automatic HTTPS termination |
| **AdGuard Home** | Tailscale IP of `ts-dns` | Network-wide ad blocking, custom DNS rewrites |
| **Portainer** | `https://portainer.home.meshwa.space` | Docker management UI |
| **WUD** | `https://wud.home.meshwa.space` | What's Up Docker container auto-update utility |
| **Copyparty** | `https://copyparty.home.meshwa.space` | File manager with WebDAV, resumable uploads |
| **llama-swap** | `https://ollama.home.meshwa.space` | Local LLM inference routing layer |
| **Open WebUI** | `https://ai.home.meshwa.space` | ChatGPT-style UI backed by llama-swap |
| **VS Code** | `https://vscode.home.meshwa.space` | Browser-based IDE |
| **Honeygain** | — | Passive income via bandwidth sharing |
| **Tailscale VPN** | — | Host-level VPN node for SSH access |

---

## How-To Guides

### Add a New Service

**Service with no dependencies** (e.g. a simple web app):

```bash
# 1. Create the directory
mkdir -p ~/homelab/services/myapp

# 2. Write the compose file
cat > ~/homelab/services/myapp/compose.yml << 'EOF'
services:
  myapp:
    image: someimage:latest
    container_name: myapp
    restart: unless-stopped
    networks:
      - proxy
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.myapp.rule=Host(`myapp.home.meshwa.space`)"
      - "traefik.http.routers.myapp.entrypoints=websecure"
      - "traefik.http.routers.myapp.tls=true"
      - "traefik.http.services.myapp.loadbalancer.server.port=8080"
      - "traefik.docker.network=proxy"

networks:
  proxy:
    external: true
    name: proxy
EOF

# 3. Start it — auto-discovered immediately, no config changes needed
./lab up myapp
```

**Service that depends on another** (e.g. an app that needs a database):

```bash
# After creating the compose file, add one line to services.dep:
echo "myapp -> mydb" >> ~/homelab/scripts/services.dep
```

**Service that needs secrets:**

```bash
ln -s /home/meshwa/homelab/shared/.env ~/homelab/services/myapp/.env
```

Then add `env_file: .env` to the compose service definition.

**Add to `.gitignore`** if the service creates runtime data:

```
services/myapp/data/
services/myapp/config/
```

**Add to `backup.sh`** if data needs to be backed up:

```bash
# In the SERVICES map inside scripts/backup.sh:
[myapp]="services/myapp/compose.yml|services/myapp/data services/myapp/config"
```

---

### Remove a Service

**Remove containers but keep files** — useful when you want to stop a service temporarily or reconfigure it before bringing it back:

```bash
./lab remove reverse-proxy
# Prompts: "Type yes to continue"
# Result: containers gone, compose/config/data all intact on disk
```

**Delete a service entirely** — removes containers and the entire service directory from disk. Irreversible:

```bash
./lab delete reverse-proxy
# Prompts: "Type the service name to confirm: reverse-proxy"
# Result: containers gone, directory deleted, services.dep entry cleaned up
```

The delete command also automatically removes the service's entry from `scripts/services.dep` if one exists, keeping the dependency graph clean. Auto-discovery won't find the service on the next run since there's no `compose.yml` left.

> **Tip:** Run `./scripts/backup.sh` before deleting anything with data you might want to recover.

---

### Manage Services with the Lab CLI

The `./lab` utility is your unified entry point for all administrative tasks. It provides tab-completion-ready commands, automatic dependencies handling, and complete model pipeline management.

```bash
# ── Global Service Controls ───────────────────────────────────────────
./lab up                     # Start all services in correct boot order
./lab down                   # Stop all services (prompts for confirmation)
./lab status                 # Health table for all services
./lab heal                   # Start any crashed or missing services
./lab list                   # List all services with deps and boot order
./lab network                # Create the shared proxy Docker network

# ── Per Service Controls ──────────────────────────────────────────────
./lab up llama-swap          # Start llama-swap (starts deps first automatically)
./lab down llama-swap        # Stop llama-swap
./lab restart llama-swap     # Recreate container — fully applies compose changes
./lab logs llama-swap        # Follow logs (Ctrl+C to exit)
./lab pull llama-swap        # Pull latest image (does not restart)
./lab remove llama-swap      # Stop and remove containers, keep files on disk
./lab delete llama-swap      # Remove containers AND delete the service directory

# ── Model Pipeline Management ──────────────────────────�### Backup and Restore

```bash
# Full backup of all services
./scripts/backup.sh

# Backup a single service
./scripts/backup.sh llama-swap
./scripts/backup.sh portainer

# Skip stopping containers (faster, slight risk of partial writes)
./scripts/backup.sh --no-stop

# List available backups
./scripts/restore.sh --list

# Full restore from a backup
./scripts/restore.sh backups/2026-03-03_15-30-58.tar.gz

# Restore a single service only
./scripts/restore.sh backups/2026-03-03_15-30-58.tar.gz llama-swap
```

**Automate with cron** — full backup every night at 2am:

```bash
crontab -e
# Add:
0 2 * * * /home/meshwa/homelab/scripts/backup.sh --no-stop >> /home/meshwa/homelab/backups/cron.log 2>&1
```

The backup script keeps the last 7 archives and deletes older ones automatically.

---

### Rotate Secrets

**Tailscale auth key:**

```bash
# Update the key in shared/.env
nano ~/homelab/shared/.env   # edit TS_AUTHKEY

# Wipe state and re-register all Tailscale nodes
sudo rm -rf core/dns/ts-dns-state/*
sudo rm -rf core/traefik/ts-traefik-state/*
sudo rm -rf core/vpn/state/*

./lab restart dns
./lab restart traefik
./lab restart vpn
```

**Any other secret** (passwords, API keys):

```bash
nano ~/homelab/shared/.env
# Restart the affected service to pick up the change:
./lab restart <service>
```

---

### Generate or Renew TLS Certificates

The wildcard cert is valid for ~2 years. Regenerate it before it expires:

```bash
./scripts/gen-certs.sh
./lab restart traefik
```

Check expiry at any time:

```bash
openssl x509 -in core/traefik/certs/wildcard.crt -noout -dates
```

---

### Trust the Local CA on a Device

The CA certificate is at `core/traefik/certs/ca.crt`. Install it once per device — all `*.home.meshwa.space` subdomains will then show as trusted.

**Linux:**
```bash
sudo cp core/traefik/certs/ca.crt /usr/local/share/ca-certificates/homeserver-ca.crt
sudo update-ca-certificates
```

**macOS:**
```bash
open core/traefik/certs/ca.crt
# → Keychain Access → double click cert → Trust → Always Trust
```

**Windows:**
Double-click `ca.crt` → Install Certificate → Local Machine → Trusted Root Certification Authorities

**iOS:**
AirDrop `ca.crt` to device → Settings → Profile Downloaded → Install → Settings → General → About → Certificate Trust Settings → Enable full trust

**Android:**
Settings → Security → Install certificate → CA certificate → select `ca.crt`

---

## Reference

### Lab CLI Commands

| Command | Description |
|---------|-------------|
| `./lab up` | Start all services in boot order |
| `./lab down` | Stop all services (confirmation required) |
| `./lab status` | Health table: running / partial / exited / missing |
| `./lab heal` | Start any stopped or missing services |
| `./lab list` | All services with compose path and dependencies |
| `./lab network` | Create the shared `proxy` Docker network |
| `./lab help` | Full usage reference |
| `./lab up <svc>` | Start a service (resolves deps automatically) |
| `./lab down <svc>` | Stop a service |
| `./lab restart <svc>` | Recreate container — fully applies compose changes |
| `./lab logs <svc>` | Follow logs |
| `./lab pull <svc>` | Pull latest image without restarting |
| `./lab remove <svc>` | Stop and remove containers, keep files on disk |
| `./lab delete <svc>` | Remove containers and delete the entire service directory |
| `./lab model remote <r>` | List all available quants in remote HuggingFace repo |
| `./lab model pull <r>` | Download & register model from HuggingFace |
| `./lab model list` | List registered models in llama-swap |
| `./lab model files` | List downloaded local GGUF models on disk |
| `./lab model remove <k>`| Remove a model from config (and optionally disk) |

---

### Service Registry

Services are **auto-discovered** at runtime — the scripts scan for all `compose.yml` files under `homelab/`. You never register a new service manually.

Dependencies are declared in `scripts/services.dep`:

```
# Format: service -> dep1 dep2
dns        -> vpn
open-webui -> llama-swap
```

Boot order is derived automatically via topological sort (Kahn's algorithm). Services with no dependencies run alphabetically. Circular dependencies are detected and reported before anything starts.

---

### Networking

| Network | Type | Purpose |
|---------|------|---------|
| `proxy` | External Docker bridge | Shared network between Traefik and all proxied services |
| Tailscale VPN | WireGuard overlay | Secure remote access to all sidecar nodes |
| Host network | `network_mode: host` | Used by `tailscale` (VPN) for direct host access |
| Sidecar namespace | `network_mode: service:ts-*` | Used by Traefik and AdGuard to share their Tailscale node's IP |

**The `proxy` network must exist before starting any service.** Create it with `./lab network`. It is created automatically when running `./lab up`.

---

### Secrets and Environment Variables

All secrets live in one file: `shared/.env`. This file is gitignored and never committed.

```
shared/
├── .env           ← real secrets (gitignored)
└── .env.example   ← template with placeholder values (committed)
```

Services access secrets via a local symlink:

```
apps/honeygain/.env     -> ../../shared/.env
core/dns/.env           -> ../../shared/.env
core/traefik/.env       -> ../../shared/.env
...
```

Each compose file then uses:

```yaml
env_file:
  - .env
```

**Required variables:**

| Variable | Used by | Description |
|----------|---------|-------------|
| `TS_AUTHKEY` | All Tailscale sidecars | Tailscale auth key |
| `TS_HOSTNAME_VPN` | `core/vpn` | Hostname shown in Tailscale dashboard |
| `TS_HOSTNAME_DNS` | `core/dns` | Hostname for AdGuard sidecar |
| `TS_HOSTNAME_TRAEFIK` | `core/traefik` | Hostname for Traefik sidecar |
| `HONEYGAIN_EMAIL` | `apps/honeygain` | Honeygain account email |
| `HONEYGAIN_PASS` | `apps/honeygain` | Honeygain account password |
| `HONEYGAIN_DEVICE` | `apps/honeygain` | Device name in Honeygain dashboard |
| `OPENAI_API_BASE_URL` | `services/open-webui` | Set to `http://llama-swap:8080/v1` — llama-swap OpenAI compatible proxy endpoint |
| `OPENAI_API_KEY` | `services/open-webui` | Set to `llama-swap` as a token placeholder |

---

### Git Policy

**Committed:**
- All `compose.yml` files
- `shared/.env.example`
- `scripts/` directory
- `lab` CLI tool
- `.gitignore`, `README.md`
- `core/traefik/config/` (static and dynamic Traefik config)

**Gitignored:**
- `shared/.env` — real secrets
- All `data/`, `config/`, `state/` directories — runtime data
- All `*-state/` directories — Tailscale private keys
- `core/traefik/certs/` — private keys and certificates
- `services/llama-swap/models/` — downloaded flat GGUF files
- `backups/*.tar.gz` — backup archives

**Before every commit:**

```bash
# Verify no secrets or state are staged
git diff --cached --name-only | grep -E "\.env|state|\.pem|\.key|\.db"
# Must return nothing
```

---

## Explanation

### Why Traefik over NPM

Nginx Proxy Manager is a GUI wrapper around nginx — it was designed for humans to click through. Every new service requires manually navigating the UI to add a proxy host.

Traefik is designed for automation. It watches the Docker socket and reads labels directly from your containers. Adding a new service means adding five lines to a `compose.yml` — Traefik discovers it instantly without a restart and without touching any central configuration.

This is the standard pattern in production environments and orchestration platforms like Kubernetes (where it's called an Ingress Controller).

---

### The Tailscale Sidecar Pattern

Normally, making a service accessible on Tailscale would mean binding it to the host's Tailscale interface. This has two problems: it exposes the service on the same IP as everything else, and it mixes infrastructure concerns.

The sidecar pattern solves this cleanly. A dedicated Tailscale container (`ts-traefik`, `ts-dns`) connects to Tailscale and gets its own stable VPN IP. The actual service container (`traefik`, `adguard`) sets `network_mode: service:ts-*` to share that container's network namespace entirely. The result: the service is accessible only via the Tailscale IP of its sidecar, completely isolated from the LAN.

```
Internet → Tailscale VPN → ts-traefik (Tailscale node, IP: 100.x.x.x)
                                 ↕ (shared network namespace)
                           traefik (reverse proxy, port 443)
```

If you remove the sidecar, the service becomes completely unreachable. No firewall rules needed.

---

### Auto-Discovery and Boot Order

The `manage.sh` script finds all services by scanning for `compose.yml` files using `find`. The service name is the directory name containing the file. This means:

- Adding a service requires no registration step
- Renaming a directory changes the service name automatically
- Duplicate directory names across different paths will error loudly

Boot order is not hardcoded. `scripts/services.dep` declares only the edges of the dependency graph (which service needs which). The script runs a topological sort (Kahn's algorithm) over the full graph to produce a valid start order. Services with no dependencies are sorted alphabetically among themselves. If the graph contains a cycle (e.g. A depends on B and B depends on A), the sort detects this and exits with a clear error listing the offending services before anything starts.

---

### Why Bind Mounts over Named Volumes

Docker named volumes are managed by Docker's internal storage engine. They are opaque — you cannot easily inspect, copy, or back them up without running a helper container.

Bind mounts map a host directory directly into the container. Every piece of runtime data is a visible directory on disk:

```
services/llama-swap/models/   ← model weights, flat, visible and inspectable
core/dns/config/              ← AdGuard config, editable with any text editor
```

This makes backup trivial (`cp -r` or `tar`), migration straightforward (copy the directory to a new host), and debugging easy (inspect files without entering the container). The tradeoff is that you must manage directory ownership manually — the scripts handle this for root-owned paths like Portainer.

The one exception is `open-webui-data`, which uses a named volume because Open WebUI's image writes to a path that cannot easily be remapped with a bind mount. The backup script handles this with a temporary Alpine container.rvices by scanning for `compose.yml` files using `find`. The service name is the directory name containing the file. This means:

- Adding a service requires no registration step
- Renaming a directory changes the service name automatically
- Duplicate directory names across different paths will error loudly

Boot order is not hardcoded. `scripts/services.dep` declares only the edges of the dependency graph (which service needs which). The script runs a topological sort (Kahn's algorithm) over the full graph to produce a valid start order. Services with no dependencies are sorted alphabetically among themselves. If the graph contains a cycle (e.g. A depends on B and B depends on A), the sort detects this and exits with a clear error listing the offending services before anything starts.

---

### Why Bind Mounts over Named Volumes

Docker named volumes are managed by Docker's internal storage engine. They are opaque — you cannot easily inspect, copy, or back them up without running a helper container.

Bind mounts map a host directory directly into the container. Every piece of runtime data is a visible directory on disk:

```
services/ollama/runtime/   ← model weights, visible and inspectable
core/dns/config/           ← AdGuard config, editable with any text editor
```

This makes backup trivial (`cp -r` or `tar`), migration straightforward (copy the directory to a new host), and debugging easy (inspect files without entering the container). The tradeoff is that you must manage directory ownership manually — the scripts handle this for root-owned paths like Portainer.

The one exception is `open-webui-data`, which uses a named volume because Open WebUI's image writes to a path that cannot easily be remapped with a bind mount. The backup script handles this with a temporary Alpine container.
