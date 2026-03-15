# OpenBao Wizard

Interactive installation wizard that deploys a production-ready [OpenBao](https://openbao.org/) instance (open-source fork of HashiCorp Vault) in Docker on a Debian server, with Nginx reverse proxy and automatic TLS via Let's Encrypt.

## What It Does

The wizard walks you through every step interactively and generates all configuration files automatically:

| Step | Description |
|------|-------------|
| **0** | Checks prerequisites (Docker, Nginx, Certbot, etc.) |
| **1** | Collects configuration (domain, install path, app name) |
| **2** | Creates directory structure |
| **3** | Generates all config files (OpenBao HCL, Docker Compose, Nginx vhosts) |
| **4** | Deploys Nginx HTTP vhost for Let's Encrypt validation |
| **5** | Obtains TLS certificate via Certbot |
| **6** | Switches Nginx to full HTTPS with security headers |
| **7** | Starts OpenBao container |
| **8** | Initializes OpenBao (generates unseal keys + root token) |
| **9** | Unseals the vault |
| **10** | Configures KV v2 secrets engine, AppRole auth, and access policies |
| **11** | Runs end-to-end validation (write secret, AppRole login, read secret, HTTPS check) |
| **12** | Generates a remote unseal script for post-reboot recovery |

## Architecture

```
Client ──▶ Nginx (443/TLS) ──▶ OpenBao (8200/HTTP) ──▶ Raft Storage
                │
         Let's Encrypt
          (auto-renew)
```

- **Storage**: Raft integrated (single-node, no external dependency)
- **TLS**: Terminated at Nginx with Let's Encrypt (auto-renewal via Certbot)
- **Auth**: AppRole method with scoped read-only policy
- **Audit**: File-based audit log (declarative in HCL config)
- **Security**: Rate limiting, HSTS, X-Frame-Options, X-Content-Type-Options

## Requirements

- **OS**: Debian 13 (headless)
- **Docker** + **Docker Compose** (v2 plugin or standalone)
- **Nginx**
- **Certbot** + `python3-certbot-nginx`
- **Python 3** (for JSON parsing)
- **curl**
- A **domain name** pointing to your server's IP (for TLS)
- **Root access**

## Quick Start

```bash
# Clone the repository
git clone https://github.com/Bastiblast/openbao-wizard.git
cd openbao-wizard

# Run the wizard
sudo bash install-openbao.sh
```

The wizard will prompt you for:
- **Install directory** (default: `/srv/openbao`)
- **Domain** (e.g., `vault.example.com`)
- **Let's Encrypt email**
- **App name** (used for AppRole and KV path scoping)

## Generated File Structure

After installation, the target directory contains:

```
/srv/openbao/
├── config/
│   └── openbao.hcl          # OpenBao server configuration
├── data/                     # Raft storage (encrypted)
├── logs/
│   └── audit.log             # Audit log
├── scripts/
│   └── unseal-remote.sh      # Remote unseal utility
├── nginx/
│   ├── <domain>.http.conf    # HTTP-only vhost (certbot phase)
│   └── <domain>.conf         # Full HTTPS vhost
├── docker-compose.yml        # Container definition
└── openbao-init-secrets.json # Init secrets (DELETE after backup!)
```

## Post-Installation

### Save Your Secrets

After the wizard completes, **immediately**:

1. Copy `openbao-init-secrets.json` to a secure password manager
2. Delete the file from the server: `rm /srv/openbao/openbao-init-secrets.json`

This file contains unseal keys, the root token, and AppRole credentials. If lost, **your data is unrecoverable**.

### After a Reboot

OpenBao starts sealed after every reboot. Use the generated script from your local machine:

```bash
./unseal-remote.sh user@your-server ~/path/to/openbao-init-secrets.json
```

### Writing Secrets

```bash
docker exec -e BAO_TOKEN=<root-token> openbao \
  bao kv put secret/<app-name>/config key=value
```

### Reading Secrets (via AppRole)

```bash
# Login with AppRole credentials
TOKEN=$(docker exec openbao bao write -format=json auth/approle/login \
  role_id="<role-id>" secret_id="<secret-id>" \
  | python3 -c "import sys,json; print(json.load(sys.stdin)['auth']['client_token'])")

# Read secret
docker exec -e BAO_TOKEN="$TOKEN" openbao \
  bao kv get secret/<app-name>/config
```

## Security Notes

- The container binds to `127.0.0.1:8200` only — not exposed to the internet directly
- All external traffic goes through Nginx with TLS 1.2+ and strict cipher suites
- Rate limiting is configured at 10 req/s per IP with burst of 20
- HSTS, X-Frame-Options (DENY), and X-Content-Type-Options (nosniff) headers are set
- AppRole tokens have a 1h TTL (4h max) — secret IDs expire after 24h

## 🛡️ Protection fail2ban

Le wizard peut configurer automatiquement fail2ban pour protéger OpenBao contre les attaques brute-force.

### Ce que ça fait

- Surveille les logs nginx pour détecter les tentatives de login échouées (400/401/403)
- Bannit les IPs après 5 échecs en 10 minutes
- Durée du ban : 1 heure
- Protège les endpoints `/v1/auth/`, `/v1/sys/auth`, et tout endpoint `/login`

### Fichiers installés

| Fichier source | Destination |
|----------------|-------------|
| `fail2ban/openbao.conf` | `/etc/fail2ban/filter.d/openbao.conf` |
| `fail2ban/openbao-jail.conf` | `/etc/fail2ban/jail.d/openbao.conf` |

### Commandes utiles

```bash
# Voir le statut du jail
sudo fail2ban-client status openbao

# Voir les IPs bannies
sudo fail2ban-client status openbao | grep "Banned IP"

# Débannir une IP
sudo fail2ban-client set openbao unbanip 203.0.113.42

# Tester le filtre contre les logs nginx
sudo fail2ban-regex /var/log/nginx/access.log /etc/fail2ban/filter.d/openbao.conf

# Voir les logs fail2ban
sudo tail -f /var/log/fail2ban.log
```

### Personnalisation

Modifie `/etc/fail2ban/jail.d/openbao.conf` :

```ini
[openbao]
maxretry = 3      # Nombre d'échecs avant ban (défaut: 5)
findtime = 300    # Fenêtre de temps en secondes (défaut: 600)
bantime  = 86400  # Durée du ban en secondes (défaut: 3600 = 1h)
```

Puis recharge : `sudo systemctl reload fail2ban`

### Installation manuelle (si fail2ban n'était pas installé pendant le wizard)

```bash
# Installer fail2ban
sudo apt install fail2ban
sudo systemctl enable --now fail2ban

# Copier les fichiers de configuration
sudo cp /srv/openbao/fail2ban/openbao.conf /etc/fail2ban/filter.d/
sudo cp /srv/openbao/fail2ban/openbao-jail.conf /etc/fail2ban/jail.d/openbao.conf

# Recharger fail2ban
sudo systemctl reload fail2ban
```

## License

[MIT](LICENSE)
