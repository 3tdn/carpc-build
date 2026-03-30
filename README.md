# carpc-build

![CI](https://github.com/lts/carpc-build/actions/workflows/ci.yml/badge.svg)
![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)

Deployment toolset for the **CarPC HMI** system. This repository contains the
installation script, configuration template, and systemd/Nginx deployment
artefacts needed to bring up the CarPC backend and frontend on a Linux target
(Raspberry Pi, x86 mini-PC, or any Debian/Ubuntu-based system).

---

## Table of Contents

1. [Architecture Overview](#architecture-overview)
2. [Repository Structure](#repository-structure)
3. [Prerequisites](#prerequisites)
4. [Quick Start](#quick-start)
   - [Fresh Installation](#fresh-installation)
   - [Updating an Existing Deployment](#updating-an-existing-deployment)
5. [Configuration Reference](#configuration-reference)
6. [What `install.sh` Does](#what-installsh-does)
7. [Post-Deployment Management](#post-deployment-management)
8. [Troubleshooting](#troubleshooting)
9. [Runtime Secrets (.env)](#runtime-secrets-env)
10. [TLS / HTTPS Setup](#tls--https-setup)
11. [Security Notes](#security-notes)

---

## Architecture Overview

```
  Browser / Car display
         │
         ▼ HTTP :80
  ┌─────────────┐
  │    Nginx    │  ── serves static frontend SPA (/opt/carpc/frontend)
  │             │  ── /api/*  -> reverse-proxy to uvicorn
  └──────┬──────┘  ── /ws/*   -> WebSocket upgrade to uvicorn
         │ 127.0.0.1:8000
         ▼
  ┌─────────────────────────┐
  │  FastAPI / uvicorn      │  managed by systemd (carpc-backend.service)
  │  /opt/carpc/backend     │  runs as dedicated system user "carpc"
  └─────────────────────────┘
```

- **Nginx** handles all public traffic, TLS termination (if configured), static
  file serving, and gzip compression.
- **uvicorn** is bound to `127.0.0.1` only and is never exposed directly to the
  network.
- The entire installation lives under `/opt/carpc` (configurable via
  `INSTALL_ROOT`).

---

## Repository Structure

```
carpc-build/
├── config.env                  # Deployment configuration - edit before running
├── install.sh                  # Main orchestration script
└── deploy/
    ├── carpc-backend.service   # Systemd unit template (envsubst placeholders)
    └── carpc-nginx.conf        # Nginx virtual host template (envsubst placeholders)
```

> **Note:** The `deploy/` templates contain `${VAR}` placeholders. They are
> rendered by `install.sh` via `envsubst` and must **not** be edited directly
> for site-specific values - use `config.env` instead.

---

## Prerequisites

| Requirement | Notes |
|---|---|
| Linux (Debian / Ubuntu) | Tested on Raspberry Pi OS, Ubuntu 22.04 LTS |
| `bash` ≥ 4.2 | Provided by all modern distributions |
| `git` | For cloning / updating the source repositories |
| `python3` + `pip3` | `apt-get install python3 python3-pip` |
| `nginx` | `apt-get install nginx` |
| `systemd` | Already present on most distributions |
| `gettext-base` | Provides `envsubst` - `apt-get install gettext-base` |
| Root / `sudo` access | `install.sh` must be run as root |

Install all dependencies at once on Debian/Ubuntu:

```bash
sudo apt-get update
sudo apt-get install -y git python3 python3-pip nginx gettext-base
```

---

## Quick Start

### 1. Clone this repository

```bash
git clone https://github.com/lts/carpc-build.git
cd carpc-build
```

### 2. Edit `config.env`

Open `config.env` and set at minimum the two repository URLs:

```dotenv
BACKEND_REPO_URL="https://github.com/lts/carpc-backend.git"
FRONTEND_REPO_URL="https://github.com/lts/carpc-frontend.git"
```

See the [Configuration Reference](#configuration-reference) for all available
options.

### Fresh Installation

```bash
sudo ./install.sh
```

The script will:

1. Validate `config.env`
2. Check system dependencies
3. Create the `carpc` service account
4. Clone the backend and frontend repositories
5. Set up a Python virtual environment and install requirements
6. Harden file permissions
7. Install and reload the Nginx virtual host
8. Install, enable, and start `carpc-backend.service`
9. Print a final health check summary

### Updating an Existing Deployment

```bash
sudo ./install.sh --update
```

Pulls the latest code for both repositories (or checks out the pinned
tag/branch), reinstalls Python dependencies, and restarts both services.

---

## Configuration Reference

All configuration lives in `config.env`. The file is sourced by `install.sh`
before any action is taken.

### Repository settings

| Variable | Default | Description |
|---|---|---|
| `BACKEND_REPO_URL` | *(required)* | Git remote URL for the backend repo |
| `BACKEND_BRANCH` | `main` | Branch to track when `BACKEND_TAG` is empty |
| `BACKEND_TAG` | *(empty)* | Pin to a specific tag (takes precedence over branch) |
| `FRONTEND_REPO_URL` | *(required)* | Git remote URL for the frontend repo |
| `FRONTEND_BRANCH` | `main` | Branch to track when `FRONTEND_TAG` is empty |
| `FRONTEND_TAG` | *(empty)* | Pin to a specific tag |

### Installation paths

| Variable | Default | Description |
|---|---|---|
| `INSTALL_ROOT` | `/opt/carpc` | Root directory for the entire installation |
| `BACKEND_DIR` | `${INSTALL_ROOT}/backend` | Backend checkout location |
| `FRONTEND_DIR` | `${INSTALL_ROOT}/frontend` | Frontend checkout location |
| `VENV_DIR` | `${BACKEND_DIR}/.venv` | Python virtual environment |

### Backend service

| Variable | Default | Description |
|---|---|---|
| `BACKEND_HOST` | `127.0.0.1` | Interface uvicorn binds to - **do not change** |
| `BACKEND_PORT` | `8000` | uvicorn listening port |
| `BACKEND_WORKERS` | `2` | Number of uvicorn worker processes |

### System user

| Variable | Default | Description |
|---|---|---|
| `SERVICE_USER` | `carpc` | Dedicated system user that owns and runs the service |
| `SERVICE_GROUP` | `carpc` | Primary group for the service user |

### Nginx

| Variable | Default | Description |
|---|---|---|
| `NGINX_SERVER_NAME` | `_` | `server_name` directive - use `_` for any hostname or set your domain/IP |
| `NGINX_HTTP_PORT` | `80` | Port Nginx listens on |

### System destination paths

These control where rendered configs are written. Defaults match standard
Debian/Ubuntu Nginx and systemd conventions.

| Variable | Default |
|---|---|
| `NGINX_CONF_DEST` | `/etc/nginx/sites-available/carpc` |
| `NGINX_CONF_LINK` | `/etc/nginx/sites-enabled/carpc` |
| `SYSTEMD_UNIT_DEST` | `/etc/systemd/system/carpc-backend.service` |

---

## What `install.sh` Does

The script is broken into discrete, independently readable functions:

| Step | Function | Description |
|---|---|---|
| 1 | `load_config` | Sources `config.env`, validates all required variables, warns if `BACKEND_HOST` is public |
| 2 | `check_dependencies` | Verifies root privileges and all required commands are available |
| 3 | `create_system_user` | Creates a locked, no-login system account (`carpc`) if it does not exist |
| 4 | `clone_or_update` | Clones repos on first run; fetches and checks out latest on `--update` |
| 5 | `setup_python_venv` | Creates `.venv`, upgrades pip, installs `requirements.txt` |
| 6 | `set_permissions` | Sets `chown`/`chmod` so only the service user and Nginx can read the files |
| 7 | `configure_nginx` | Renders the Nginx template, creates the `sites-enabled` symlink, tests and reloads Nginx |
| 8 | `configure_systemd` | Renders the systemd unit template, runs `daemon-reload`, enables and starts the service |
| 9 | `verify_services` | Checks that both `carpc-backend` and `nginx` are active; prints guidance if not |

---

## Post-Deployment Management

### Service status and logs

```bash
# Overall status
sudo systemctl status carpc-backend
sudo systemctl status nginx

# Live logs (follow mode)
sudo journalctl -u carpc-backend -f
sudo journalctl -u nginx -f

# Last 100 lines
sudo journalctl -u carpc-backend -n 100 --no-pager
```

### Start / stop / restart

```bash
sudo systemctl restart carpc-backend
sudo systemctl stop    carpc-backend
sudo systemctl start   carpc-backend

sudo systemctl reload  nginx   # graceful config reload
```

### Manual update (without the script)

```bash
# Pull latest backend code
sudo -u carpc git -C /opt/carpc/backend pull --ff-only

# Reinstall dependencies
sudo /opt/carpc/backend/.venv/bin/pip install -r /opt/carpc/backend/requirements.txt

# Restart
sudo systemctl restart carpc-backend
```

---

## Troubleshooting

### `install.sh` exits immediately with "Deployment failed at line N"

Run with full tracing to see the exact command that failed:

```bash
sudo bash -x ./install.sh
```

### carpc-backend is not active after installation

```bash
sudo journalctl -u carpc-backend -n 50 --no-pager
```

Common causes:
- `requirements.txt` references a package that failed to install (check pip
  output with `bash -x`).
- The `src.api.app:app` module path is wrong for the backend repo - verify with
  the backend's own README.
- Port 8000 is already in use: `sudo ss -tlnp | grep 8000`.

### Nginx fails its config test (`nginx -t`)

The rendered config is written to `NGINX_CONF_DEST`. Inspect it for obvious
issues:

```bash
sudo cat /etc/nginx/sites-available/carpc
sudo nginx -t
```

Make sure the default Nginx site is not conflicting on port 80:

```bash
sudo rm -f /etc/nginx/sites-enabled/default
sudo systemctl reload nginx
```

### Permissions denied after update

Re-run the permissions step:

```bash
sudo chown -R carpc:carpc /opt/carpc
sudo chmod -R 750 /opt/carpc
sudo find /opt/carpc/frontend -type d -exec chmod 755 {} +
sudo find /opt/carpc/frontend -type f -exec chmod 644 {} +
```

---

## Runtime Secrets (.env)

The backend reads runtime configuration (database URLs, API keys, CAN bus
interface names, etc.) from an `EnvironmentFile`. The systemd unit template
has a commented-out `EnvironmentFile` directive - enable it and create the
file:

```bash
# Create the secrets file (owner carpc, mode 600)
sudo install -o carpc -g carpc -m 600 /dev/null /opt/carpc/backend/.env
sudo nano /opt/carpc/backend/.env
```

Example `.env` content:

```dotenv
# ── Database ──────────────────────────────────────────────────────────────────
DATABASE_URL="sqlite+aiosqlite:////opt/carpc/backend/data/carpc.db"

# ── CAN bus ───────────────────────────────────────────────────────────────────
CAN_INTERFACE="socketcan"
CAN_CHANNEL="can0"
CAN_BITRATE="500000"

# ── API auth ──────────────────────────────────────────────────────────────────
SECRET_KEY="replace-with-a-long-random-string"
```

Then uncomment `EnvironmentFile` in the unit template and redeploy:

```bash
sudo nano /opt/carpc/backend/deploy/carpc-backend.service  # or edit SYSTEMD_UNIT_DEST
sudo systemctl daemon-reload
sudo systemctl restart carpc-backend
```

---

## TLS / HTTPS Setup

The default Nginx config serves HTTP only. Use **Certbot** to add a free
Let's Encrypt TLS certificate (requires a real domain name pointing to the
device):

```bash
sudo apt-get install -y certbot python3-certbot-nginx
sudo certbot --nginx -d your.domain.example
```

Certbot will automatically modify the Nginx config to add HTTPS on port 443 and
create a 301 redirect from HTTP. Certificates auto-renew via a systemd timer -
verify with:

```bash
sudo systemctl status certbot.timer
sudo certbot renew --dry-run
```

For **local / offline use** (no domain), generate a self-signed certificate:

```bash
sudo openssl req -x509 -nodes -newkey rsa:4096 \
  -keyout /etc/ssl/private/carpc-selfsigned.key \
  -out /etc/ssl/certs/carpc-selfsigned.crt \
  -days 3650 \
  -subj "/CN=carpc.local"
```

Then add to the Nginx server block:

```nginx
listen 443 ssl;
ssl_certificate     /etc/ssl/certs/carpc-selfsigned.crt;
ssl_certificate_key /etc/ssl/private/carpc-selfsigned.key;
```

---

## Security Notes

- **uvicorn is never internet-facing.** `BACKEND_HOST` defaults to `127.0.0.1`.
  The script warns if this is changed to a public address.
- **Systemd hardening** is applied to `carpc-backend.service`:
  `NoNewPrivileges`, `ProtectSystem=strict`, `PrivateTmp`, `ProtectHome`,
  restricted address families, `MemoryDenyWriteExecute=no` (required for Python
  native extensions), and `ReadWritePaths` limited to `BACKEND_DIR` only.
- **Nginx security headers** are set: `X-Content-Type-Options`,
  `X-Frame-Options`, `Referrer-Policy`, and a `Content-Security-Policy` that
  restricts script/style/image sources to `'self'`.
- **Nginx upstream keepalive** is correctly wired (`proxy_set_header Connection ""`
  in the `/api/` location) for efficient connection reuse.
- **Hidden files** (`.git`, `.env`, etc.) under the web root are blocked by
  Nginx (`location ~ /\. { deny all; }`).
- **Template rendering** uses `envsubst` into a temp file followed by an atomic
  `mv`, preventing partial writes to system config paths. The temp file is
  cleaned up via a `trap` on script exit.
- **Install log** is written to `/var/log/carpc/install.log` for post-deployment
  audit and debugging.
- Secrets (API keys, database passwords, etc.) should be placed in
  `${BACKEND_DIR}/.env` with `chmod 600`, owned by `carpc`. See
  [Runtime Secrets (.env)](#runtime-secrets-env) for a complete example.
