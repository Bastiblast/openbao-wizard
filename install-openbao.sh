#!/usr/bin/env bash
# ============================================================================
#  install-openbao.sh — Wizard d'installation OpenBao containerisé
#  Testé sur Debian 13, Docker + Docker Compose, Nginx, Certbot
#  Usage : sudo bash install-openbao.sh
# ============================================================================
set -euo pipefail

# ── Couleurs ─────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# ── Helpers ───────────────────────────────────────────────────────────────────
title()   { echo -e "\n${BOLD}${BLUE}══════════════════════════════════════════════${NC}"; \
            echo -e "${BOLD}${BLUE}  $1${NC}"; \
            echo -e "${BOLD}${BLUE}══════════════════════════════════════════════${NC}\n"; }
step()    { echo -e "${CYAN}──▶ $1${NC}"; }
ok()      { echo -e "${GREEN}  ✓ $1${NC}"; }
warn()    { echo -e "${YELLOW}  ⚠ $1${NC}"; }
error()   { echo -e "${RED}  ✗ $1${NC}"; }
info()    { echo -e "    $1"; }

# Pause avec message, attend Entrée
pause() {
    echo ""
    echo -e "${YELLOW}  → $1${NC}"
    echo -e "    Appuie sur ${BOLD}Entrée${NC} pour continuer une fois fait..."
    read -r
}

# Demande confirmation y/N
confirm() {
    local msg="$1"
    local answer
    echo -e "${YELLOW}  ? ${msg} [y/N] ${NC}" && read -r answer
    [[ "$answer" =~ ^[Yy]$ ]]
}

# Demande une valeur avec un défaut
ask() {
    local msg="$1"
    local default="$2"
    local value
    echo -ne "${CYAN}  > ${msg} [${default}] : ${NC}" && read -r value
    echo "${value:-$default}"
}

# Vérifie qu'une commande existe
require() {
    if ! command -v "$1" &>/dev/null; then
        error "$1 n'est pas installé ou introuvable dans le PATH."
        exit 1
    fi
}

# ── Vérification root ─────────────────────────────────────────────────────────
if [ "$EUID" -ne 0 ]; then
    error "Ce script doit être exécuté en root (sudo bash install-openbao.sh)"
    exit 1
fi

# ============================================================================
# INTRO
# ============================================================================
clear
echo -e "${BOLD}"
cat <<'BANNER'
   ___                 ____
  / _ \ _ __  ___ _ _| __ )  __ _  ___
 | | | | '_ \/ _ \ '_ \  _ \ / _` |/ _ \
 | |_| | |_) |  __/ | | | |_) | (_| | (_) |
  \___/| .__/ \___|_| |_|____/ \__,_|\___/
       |_|          Installation Wizard
BANNER
echo -e "${NC}"
echo -e "  Ce wizard installe ${BOLD}OpenBao${NC} containerisé (Docker) avec :"
info "• Stockage Raft intégré (single-node)"
info "• Reverse proxy Nginx + TLS Let's Encrypt"
info "• Auth AppRole"
info "• Audit log déclaratif"
echo ""
warn "Ce script doit tourner sur un serveur Debian 13 headless."
warn "Tu auras besoin de : Docker, Docker Compose, Nginx, Certbot."
echo ""

if ! confirm "Prêt à démarrer l'installation ?"; then
    echo "Installation annulée."
    exit 0
fi

# ============================================================================
# ÉTAPE 0 — Vérifications préalables
# ============================================================================
title "ÉTAPE 0 · Vérifications préalables"

step "Vérification des dépendances..."
MISSING=()
for cmd in docker nginx certbot python3 curl; do
    if command -v "$cmd" &>/dev/null; then
        ok "$cmd trouvé"
    else
        error "$cmd manquant"
        MISSING+=("$cmd")
    fi
done

# Docker Compose (plugin v2 ou standalone)
if docker compose version &>/dev/null 2>&1; then
    ok "docker compose (plugin) trouvé"
elif command -v docker-compose &>/dev/null; then
    ok "docker-compose (standalone) trouvé"
else
    error "docker compose manquant"
    MISSING+=("docker-compose")
fi

if [ ${#MISSING[@]} -gt 0 ]; then
    echo ""
    error "Dépendances manquantes : ${MISSING[*]}"
    info "Installe-les avant de relancer :"
    info "  apt install nginx certbot python3-certbot-nginx"
    info "  # Docker : https://docs.docker.com/engine/install/debian/"
    exit 1
fi

ok "Toutes les dépendances sont présentes."

# ============================================================================
# ÉTAPE 1 — Configuration
# ============================================================================
title "ÉTAPE 1 · Configuration"

info "Ces valeurs seront utilisées pour générer tous les fichiers de config."
echo ""

INSTALL_DIR=$(ask "Répertoire d'installation" "/srv/openbao")
DOMAIN=$(ask "Domaine pour OpenBao (ex: vault.mondomaine.fr)" "vault.example.com")
CERTBOT_EMAIL=$(ask "Email pour Let's Encrypt" "admin@example.com")
APP_NAME=$(ask "Nom de l'app (utilisé pour AppRole et la politique)" "myapp")

echo ""
info "Récapitulatif :"
info "  Répertoire  : ${BOLD}$INSTALL_DIR${NC}"
info "  Domaine     : ${BOLD}$DOMAIN${NC}"
info "  Email TLS   : ${BOLD}$CERTBOT_EMAIL${NC}"
info "  App name    : ${BOLD}$APP_NAME${NC}"
echo ""

if ! confirm "Ces valeurs sont correctes ?"; then
    error "Relance le script pour reconfigurer."
    exit 1
fi

# ============================================================================
# ÉTAPE 2 — Création des répertoires
# ============================================================================
title "ÉTAPE 2 · Création des répertoires"

step "Création de l'arborescence dans $INSTALL_DIR..."
mkdir -p "${INSTALL_DIR}"/{config,data,logs,scripts,nginx}

# Permissions sur data et logs (uid 100 = user openbao dans le conteneur)
chown -R 100:100 "${INSTALL_DIR}/data" "${INSTALL_DIR}/logs"
chmod 750 "${INSTALL_DIR}/data" "${INSTALL_DIR}/logs"

ok "Arborescence créée :"
info "  ${INSTALL_DIR}/config/   — configuration OpenBao"
info "  ${INSTALL_DIR}/data/     — données Raft (chiffrées)"
info "  ${INSTALL_DIR}/logs/     — audit log"
info "  ${INSTALL_DIR}/scripts/  — scripts utilitaires"
info "  ${INSTALL_DIR}/nginx/    — vhost Nginx (référence)"

# ============================================================================
# ÉTAPE 3 — Génération des fichiers de config
# ============================================================================
title "ÉTAPE 3 · Génération des fichiers de config"

# ── openbao.hcl ──────────────────────────────────────────────────────────────
step "Génération de openbao.hcl..."
cat > "${INSTALL_DIR}/config/openbao.hcl" <<HCL
ui = false   # headless, accès API uniquement

listener "tcp" {
  address     = "0.0.0.0:8200"
  tls_disable = true   # TLS géré par Nginx en amont
}

storage "raft" {
  path    = "/openbao/data"
  node_id = "openbao-node-1"

  retry_join {
    leader_api_addr = "http://openbao:8200"
  }
}

api_addr     = "https://${DOMAIN}"
cluster_addr = "https://openbao:8201"

default_lease_ttl = "1h"
max_lease_ttl     = "24h"

# Audit log déclaratif (obligatoire depuis OpenBao v2.5, ne pas activer via API)
audit "file" {
  type = "file"
  path = "file"
  options = {
    file_path = "/openbao/logs/audit.log"
  }
}
HCL
ok "openbao.hcl généré"

# ── docker-compose.yml ────────────────────────────────────────────────────────
step "Génération de docker-compose.yml..."
cat > "${INSTALL_DIR}/docker-compose.yml" <<COMPOSE
services:
  openbao:
    image: quay.io/openbao/openbao:latest
    container_name: openbao
    restart: unless-stopped
    cap_add:
      - IPC_LOCK
    environment:
      BAO_ADDR: "http://0.0.0.0:8200"
      BAO_API_ADDR: "https://${DOMAIN}"
      BAO_CLUSTER_ADDR: "https://openbao:8201"
    volumes:
      - ./config:/openbao/config
      - ./data:/openbao/data
      - ./logs:/openbao/logs
    ports:
      - "127.0.0.1:8200:8200"
    command: server
    networks:
      - openbao_net
    healthcheck:
      test: ["CMD", "wget", "--spider", "-q", "http://127.0.0.1:8200/v1/sys/health"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 10s

networks:
  openbao_net:
    driver: bridge
COMPOSE
ok "docker-compose.yml généré"

# ── Vhost Nginx HTTP only (pour certbot) ──────────────────────────────────────
step "Génération du vhost Nginx HTTP (phase certbot)..."
cat > "${INSTALL_DIR}/nginx/${DOMAIN}.http.conf" <<NGINX_HTTP
# Vhost HTTP uniquement — utilisé pour la validation Let's Encrypt
# Remplacé par la version HTTPS après l'obtention du certificat
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};

    location /.well-known/acme-challenge/ {
        root /var/www/certbot;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
NGINX_HTTP
ok "Vhost HTTP généré (${DOMAIN}.http.conf)"

# ── Vhost Nginx HTTPS complet ─────────────────────────────────────────────────
step "Génération du vhost Nginx HTTPS..."
cat > "${INSTALL_DIR}/nginx/${DOMAIN}.conf" <<NGINX_HTTPS
# Vhost complet HTTPS — activer après obtention du certificat Let's Encrypt

server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};

    location /.well-known/acme-challenge/ {
        root /var/www/certbot;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name ${DOMAIN};

    ssl_certificate     /etc/letsencrypt/live/${DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${DOMAIN}/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         HIGH:!aNULL:!MD5;
    ssl_prefer_server_ciphers on;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Frame-Options DENY always;
    add_header X-Content-Type-Options nosniff always;

    # Rate limiting — zone définie dans /etc/nginx/conf.d/rate-limiting.conf
    limit_req zone=bao_limit burst=20 nodelay;

    client_max_body_size 1m;

    location / {
        proxy_pass         http://127.0.0.1:8200;
        proxy_set_header   Host              \$host;
        proxy_set_header   X-Real-IP         \$remote_addr;
        proxy_set_header   X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header   X-Forwarded-Proto \$scheme;
        proxy_connect_timeout 10s;
        proxy_read_timeout    300s;
        proxy_send_timeout    300s;
    }
}
NGINX_HTTPS
ok "Vhost HTTPS généré (${DOMAIN}.conf)"

# ── Rate limiting Nginx ───────────────────────────────────────────────────────
step "Génération de /etc/nginx/conf.d/rate-limiting.conf..."
cat > /etc/nginx/conf.d/rate-limiting.conf <<'RATELIMIT'
# Zone de rate limiting pour OpenBao
# 10m = ~160 000 IPs en mémoire, 10 requêtes/seconde par IP
limit_req_zone $binary_remote_addr zone=bao_limit:10m rate=10r/s;
RATELIMIT
ok "rate-limiting.conf créé dans /etc/nginx/conf.d/"

ok "Tous les fichiers de config sont générés."

# ============================================================================
# ÉTAPE 4 — Nginx phase 1 (HTTP uniquement, pour certbot)
# ============================================================================
title "ÉTAPE 4 · Nginx — phase HTTP (validation Let's Encrypt)"

info "On installe d'abord le vhost HTTP uniquement."
info "Certbot en a besoin pour valider que tu contrôles ${DOMAIN}."
info "Le bloc HTTPS sera activé après l'obtention du certificat."
echo ""

step "Copie du vhost HTTP dans sites-available..."
cp "${INSTALL_DIR}/nginx/${DOMAIN}.http.conf" "/etc/nginx/sites-available/${DOMAIN}.conf"

# Supprimer le symlink s'il existe déjà (évite l'erreur "File exists")
if [ -L "/etc/nginx/sites-enabled/${DOMAIN}.conf" ]; then
    rm "/etc/nginx/sites-enabled/${DOMAIN}.conf"
    warn "Ancien symlink supprimé."
fi

ln -s "/etc/nginx/sites-available/${DOMAIN}.conf" "/etc/nginx/sites-enabled/${DOMAIN}.conf"
ok "Symlink créé dans sites-enabled."

step "Test de la configuration Nginx..."
if nginx -t 2>&1; then
    ok "Configuration Nginx valide."
else
    error "La configuration Nginx est invalide. Corrige les erreurs ci-dessus."
    info "Conseil : les warnings 'http2 directive is deprecated' sont sans gravité."
    info "Seules les lignes [emerg] bloquent le démarrage."
    exit 1
fi

step "Rechargement de Nginx..."
systemctl reload nginx
ok "Nginx rechargé avec le vhost HTTP."

# ============================================================================
# ÉTAPE 5 — Certbot
# ============================================================================
title "ÉTAPE 5 · Certificat Let's Encrypt"

info "Certbot va valider que ${DOMAIN} pointe bien sur ce serveur."
warn "Assure-toi que le DNS de ${DOMAIN} pointe sur l'IP de ce VPS avant de continuer."
echo ""
pause "Vérifie que le DNS est bien configuré, puis appuie sur Entrée."

step "Génération du certificat pour ${DOMAIN}..."
if certbot certonly --nginx \
    --non-interactive \
    --agree-tos \
    --email "$CERTBOT_EMAIL" \
    -d "$DOMAIN"; then
    ok "Certificat généré avec succès."
    info "  Certificat : /etc/letsencrypt/live/${DOMAIN}/fullchain.pem"
    info "  Clé privée : /etc/letsencrypt/live/${DOMAIN}/privkey.pem"
else
    error "Certbot a échoué."
    info "Causes fréquentes :"
    info "  • Le DNS de ${DOMAIN} ne pointe pas encore sur ce serveur"
    info "  • Le port 80 est bloqué par un pare-feu"
    info "  • Nginx n'écoute pas correctement sur le port 80"
    info "Relance le script après avoir corrigé le problème."
    exit 1
fi

# ============================================================================
# ÉTAPE 6 — Nginx phase 2 (HTTPS complet)
# ============================================================================
title "ÉTAPE 6 · Nginx — activation HTTPS"

step "Remplacement du vhost HTTP par le vhost HTTPS complet..."
cp "${INSTALL_DIR}/nginx/${DOMAIN}.conf" "/etc/nginx/sites-available/${DOMAIN}.conf"

step "Test de la configuration Nginx..."
if nginx -t 2>&1; then
    ok "Configuration Nginx valide."
else
    error "La configuration Nginx est invalide avec le vhost HTTPS."
    info "Le certificat existe-t-il bien ? : ls /etc/letsencrypt/live/${DOMAIN}/"
    exit 1
fi

step "Rechargement de Nginx..."
systemctl reload nginx
ok "Nginx rechargé avec HTTPS."

step "Vérification de l'accès HTTPS..."
HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" "https://${DOMAIN}/v1/sys/health" || true)
if [[ "$HTTP_CODE" =~ ^(200|429|472|501|503)$ ]]; then
    ok "HTTPS opérationnel (HTTP $HTTP_CODE — OpenBao pas encore démarré, c'est normal)."
else
    warn "Nginx répond mais OpenBao n'est pas encore démarré (HTTP $HTTP_CODE). On continue."
fi

# ============================================================================
# ÉTAPE 7 — Démarrage d'OpenBao
# ============================================================================
title "ÉTAPE 7 · Démarrage d'OpenBao"

info "OpenBao va démarrer en mode 'sealed' — c'est son état normal."
info "Il sera initialisé et unsealed dans l'étape suivante."
echo ""

step "Démarrage du conteneur..."
cd "$INSTALL_DIR"
docker compose up -d
ok "Conteneur démarré."

step "Attente que l'API OpenBao réponde..."
info "OpenBao peut mettre quelques secondes à démarrer..."
ATTEMPTS=0
until curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:8200/v1/sys/health" | grep -qE "^(200|429|472|501|503)$"; do
    ATTEMPTS=$((ATTEMPTS + 1))
    if [ $ATTEMPTS -ge 30 ]; then
        error "OpenBao ne répond pas après 60 secondes."
        info "Vérifie les logs : docker logs openbao"
        info "Problème fréquent : le fichier openbao.hcl n'est pas dans ${INSTALL_DIR}/config/"
        exit 1
    fi
    echo -n "."
    sleep 2
done
echo ""
ok "OpenBao répond sur http://127.0.0.1:8200"

# ============================================================================
# ÉTAPE 8 — Initialisation
# ============================================================================
title "ÉTAPE 8 · Initialisation d'OpenBao"

SECRETS_FILE="${INSTALL_DIR}/openbao-init-secrets.json"

info "L'initialisation génère :"
info "  • 5 unseal keys (3 requises pour unsealer)"
info "  • 1 root token (accès admin complet)"
echo ""
warn "Ces clés n'existent QU'UNE SEULE FOIS. Si tu les perds, les données sont inaccessibles."
warn "Sauvegarde-les dans un gestionnaire de mots de passe AVANT de continuer."
echo ""

step "Initialisation (5 clés, seuil 3)..."
INIT_OUTPUT=$(docker exec openbao bao operator init \
    -key-shares=5 \
    -key-threshold=3 \
    -format=json)

echo "$INIT_OUTPUT" > "$SECRETS_FILE"
chmod 600 "$SECRETS_FILE"
ok "Clés sauvegardées dans : $SECRETS_FILE"

ROOT_TOKEN=$(echo "$INIT_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['root_token'])")
KEY1=$(echo "$INIT_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['unseal_keys_b64'][0])")
KEY2=$(echo "$INIT_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['unseal_keys_b64'][1])")
KEY3=$(echo "$INIT_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['unseal_keys_b64'][2])")
KEY4=$(echo "$INIT_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['unseal_keys_b64'][3])")
KEY5=$(echo "$INIT_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['unseal_keys_b64'][4])")

echo ""
echo -e "${BOLD}  ┌─────────────────────────────────────────────────────┐${NC}"
echo -e "${BOLD}  │  COPIE CES VALEURS MAINTENANT                       │${NC}"
echo -e "${BOLD}  ├─────────────────────────────────────────────────────┤${NC}"
echo -e "${BOLD}  │  Unseal Key 1 :${NC} $KEY1"
echo -e "${BOLD}  │  Unseal Key 2 :${NC} $KEY2"
echo -e "${BOLD}  │  Unseal Key 3 :${NC} $KEY3"
echo -e "${BOLD}  │  Unseal Key 4 :${NC} $KEY4"
echo -e "${BOLD}  │  Unseal Key 5 :${NC} $KEY5"
echo -e "${BOLD}  │  Root Token   :${NC} $ROOT_TOKEN"
echo -e "${BOLD}  └─────────────────────────────────────────────────────┘${NC}"
echo ""
warn "Le fichier JSON est aussi dans : $SECRETS_FILE"
warn "Tu devras le supprimer du serveur après l'avoir sauvegardé."
echo ""

pause "Sauvegarde ces valeurs dans ton gestionnaire de mots de passe, puis appuie sur Entrée."

# ============================================================================
# ÉTAPE 9 — Unseal
# ============================================================================
title "ÉTAPE 9 · Unseal"

info "OpenBao démarre toujours 'sealed' (coffre verrouillé)."
info "Il faut fournir 3 clés parmi les 5 pour le déverrouiller."
info "C'est une protection : même si le serveur est compromis, les données"
info "restent chiffrées et inaccessibles sans les clés."
echo ""

step "Unseal avec les clés 1, 2 et 3..."
docker exec openbao bao operator unseal "$KEY1"
docker exec openbao bao operator unseal "$KEY2"
UNSEAL_OUT=$(docker exec openbao bao operator unseal "$KEY3")
echo "$UNSEAL_OUT"

if echo "$UNSEAL_OUT" | grep -q "Sealed.*false"; then
    ok "OpenBao est unsealed !"
else
    error "L'unseal a échoué."
    info "Vérifie le statut : docker exec openbao bao status"
    exit 1
fi

# ============================================================================
# ÉTAPE 10 — Configuration AppRole + KV
# ============================================================================
title "ÉTAPE 10 · Configuration AppRole et KV v2"

export BAO_TOKEN="$ROOT_TOKEN"

# ── Audit log ─────────────────────────────────────────────────────────────────
info "L'audit log est déclaré dans openbao.hcl et actif automatiquement."
info "(Depuis OpenBao v2.5, il ne peut plus être activé via l'API)"
ok "Audit log : actif"

# ── KV v2 ────────────────────────────────────────────────────────────────────
step "Activation du moteur de secrets KV v2..."
docker exec -e BAO_TOKEN="$ROOT_TOKEN" openbao bao secrets enable -path=secret kv-v2
ok "KV v2 activé sur secret/"

# ── AppRole ───────────────────────────────────────────────────────────────────
step "Activation de la méthode d'auth AppRole..."
docker exec -e BAO_TOKEN="$ROOT_TOKEN" openbao bao auth enable approle
ok "AppRole activé"

# ── Politique ─────────────────────────────────────────────────────────────────
step "Création de la politique ${APP_NAME}-policy..."
POLICY_FILE="/tmp/${APP_NAME}-policy.hcl"
cat > "$POLICY_FILE" <<POLICY
path "secret/data/${APP_NAME}/*" {
  capabilities = ["read", "list"]
}
path "secret/metadata/${APP_NAME}/*" {
  capabilities = ["list"]
}
POLICY

docker cp "$POLICY_FILE" "openbao:/tmp/${APP_NAME}-policy.hcl"
docker exec -e BAO_TOKEN="$ROOT_TOKEN" openbao \
    bao policy write "${APP_NAME}-policy" "/tmp/${APP_NAME}-policy.hcl"
rm "$POLICY_FILE"
ok "Politique ${APP_NAME}-policy créée"

# ── Rôle AppRole ──────────────────────────────────────────────────────────────
step "Création du rôle AppRole pour ${APP_NAME}..."
docker exec -e BAO_TOKEN="$ROOT_TOKEN" openbao bao write "auth/approle/role/${APP_NAME}" \
    token_policies="${APP_NAME}-policy" \
    token_ttl="1h" \
    token_max_ttl="4h" \
    secret_id_ttl="24h" \
    secret_id_num_uses=0
ok "Rôle AppRole créé"

# ── Récupération des credentials ──────────────────────────────────────────────
step "Récupération des credentials AppRole..."
ROLE_ID=$(docker exec -e BAO_TOKEN="$ROOT_TOKEN" openbao \
    bao read -field=role_id "auth/approle/role/${APP_NAME}/role-id")
SECRET_ID=$(docker exec -e BAO_TOKEN="$ROOT_TOKEN" openbao \
    bao write -field=secret_id -f "auth/approle/role/${APP_NAME}/secret-id")

# Ajout dans le fichier JSON
python3 - <<PYEOF
import json
with open("$SECRETS_FILE") as f:
    data = json.load(f)
data["approle_${APP_NAME}"] = {"role_id": "$ROLE_ID", "secret_id": "$SECRET_ID"}
with open("$SECRETS_FILE", "w") as f:
    json.dump(data, f, indent=2)
PYEOF

echo ""
echo -e "${BOLD}  ┌─────────────────────────────────────────────────────┐${NC}"
echo -e "${BOLD}  │  CREDENTIALS APPROLE — ${APP_NAME}                       ${NC}"
echo -e "${BOLD}  ├─────────────────────────────────────────────────────┤${NC}"
echo -e "${BOLD}  │  ROLE_ID   :${NC} $ROLE_ID"
echo -e "${BOLD}  │  SECRET_ID :${NC} $SECRET_ID"
echo -e "${BOLD}  └─────────────────────────────────────────────────────┘${NC}"
echo ""

# ============================================================================
# ÉTAPE 11 — Test end-to-end
# ============================================================================
title "ÉTAPE 11 · Test end-to-end"

step "Écriture d'un secret de test..."
docker exec -e BAO_TOKEN="$ROOT_TOKEN" openbao \
    bao kv put "secret/${APP_NAME}/config" test_key=hello_openbao
ok "Secret écrit dans secret/${APP_NAME}/config"

step "Login AppRole avec les credentials générés..."
CLIENT_TOKEN=$(docker exec openbao bao write -format=json auth/approle/login \
    role_id="$ROLE_ID" \
    secret_id="$SECRET_ID" | python3 -c "import sys,json; print(json.load(sys.stdin)['auth']['client_token'])")
ok "Login AppRole réussi, token obtenu."

step "Lecture du secret avec le token AppRole (pas le root token)..."
READ_OUTPUT=$(docker exec -e BAO_TOKEN="$CLIENT_TOKEN" openbao \
    bao kv get -format=json "secret/${APP_NAME}/config")
VALUE=$(echo "$READ_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['data']['test_key'])")

if [ "$VALUE" = "hello_openbao" ]; then
    ok "Secret lu avec succès : test_key = $VALUE"
else
    error "La lecture du secret a échoué."
    exit 1
fi

step "Test HTTPS via Nginx..."
HTTP_RESPONSE=$(curl -s "https://${DOMAIN}/v1/sys/health")
if echo "$HTTP_RESPONSE" | python3 -c "import sys,json; d=json.load(sys.stdin); exit(0 if not d.get('sealed') else 1)"; then
    ok "HTTPS opérationnel et OpenBao répond correctement."
else
    warn "OpenBao répond mais le statut est inattendu : $HTTP_RESPONSE"
fi

# ============================================================================
# ÉTAPE 12 — Script unseal-remote
# ============================================================================
title "ÉTAPE 12 · Génération du script unseal-remote"

info "Après chaque reboot du serveur, OpenBao sera sealed."
info "Ce script te permet de l'unsealer depuis ton poste local via SSH,"
info "en utilisant le fichier JSON de clés stocké localement (pas sur le serveur)."
echo ""

cat > "${INSTALL_DIR}/scripts/unseal-remote.sh" <<'UNSEALSCRIPT'
#!/usr/bin/env bash
# unseal-remote.sh — Unseal OpenBao depuis ton poste local via SSH
# Usage : ./unseal-remote.sh <user@vps> [chemin/vers/openbao-init-secrets.json]
set -euo pipefail

SSH_TARGET="${1:-}"
SECRETS_FILE="${2:-./openbao-init-secrets.json}"

if [ -z "$SSH_TARGET" ]; then
    echo "Usage : $0 <user@vps> [chemin/vers/openbao-init-secrets.json]"
    exit 1
fi

if [ ! -f "$SECRETS_FILE" ]; then
    echo "Erreur : fichier JSON introuvable : $SECRETS_FILE"
    exit 1
fi

echo "==> Lecture des unseal keys depuis $SECRETS_FILE..."
KEY1=$(python3 -c "import json; d=json.load(open('$SECRETS_FILE')); print(d['unseal_keys_b64'][0])")
KEY2=$(python3 -c "import json; d=json.load(open('$SECRETS_FILE')); print(d['unseal_keys_b64'][1])")
KEY3=$(python3 -c "import json; d=json.load(open('$SECRETS_FILE')); print(d['unseal_keys_b64'][2])")

echo "==> Vérification du statut..."
IS_SEALED=$(ssh "$SSH_TARGET" \
    "docker exec openbao bao status -format=json 2>/dev/null | grep -o '\"sealed\":[^,}]*' | grep -q 'true' && echo true || echo false")

if [ "$IS_SEALED" = "false" ]; then
    echo "    OpenBao est déjà unsealed, rien à faire."
    exit 0
fi

echo "    OpenBao est sealed. Unseal en cours..."
ssh "$SSH_TARGET" "docker exec openbao bao operator unseal $KEY1"
ssh "$SSH_TARGET" "docker exec openbao bao operator unseal $KEY2"
ssh "$SSH_TARGET" "docker exec openbao bao operator unseal $KEY3"

FINAL=$(ssh "$SSH_TARGET" \
    "docker exec openbao bao status -format=json 2>/dev/null | grep -o '\"sealed\":[^,}]*' | grep -q 'true' && echo true || echo false")

if [ "$FINAL" = "false" ]; then
    echo "✓ OpenBao unsealed avec succès."
else
    echo "✗ Unseal échoué."
    exit 1
fi
UNSEALSCRIPT

chmod +x "${INSTALL_DIR}/scripts/unseal-remote.sh"
ok "Script unseal-remote.sh généré dans ${INSTALL_DIR}/scripts/"

info "Utilisation depuis ton poste local :"
info "  chmod +x unseal-remote.sh"
info "  ./unseal-remote.sh user@${DOMAIN} ~/path/to/openbao-init-secrets.json"

# ============================================================================
# ÉTAPE 13 — Configuration fail2ban (optionnel)
# ============================================================================
title "ÉTAPE 13 · Protection fail2ban (optionnel)"

info "fail2ban peut protéger OpenBao contre les attaques brute-force"
info "en bannissant les IPs qui échouent trop de tentatives de login."
echo ""

if confirm "Configurer la protection fail2ban ?"; then

    if ! command -v fail2ban-client &>/dev/null; then
        warn "fail2ban n'est pas installé."
        info "Pour l'installer :"
        info "  apt install fail2ban"
        info "  systemctl enable --now fail2ban"
        info ""
        info "Relance le script ou copie manuellement les fichiers :"
        info "  ${INSTALL_DIR}/fail2ban/openbao.conf → /etc/fail2ban/filter.d/"
        info "  ${INSTALL_DIR}/fail2ban/openbao-jail.conf → /etc/fail2ban/jail.d/openbao.conf"
    else
        step "Installation du filtre et du jail fail2ban..."

        # Créer le répertoire fail2ban dans l'installation si nécessaire
        mkdir -p "${INSTALL_DIR}/fail2ban"

        # Générer le filtre
        cat > "${INSTALL_DIR}/fail2ban/openbao.conf" <<'FILTER'
# Filtre fail2ban pour OpenBao
# Détecte les tentatives de login échouées via nginx access logs

[Definition]

failregex = ^<HOST> -.*"(POST|PUT) /v1/auth/.*" (400|401|403)\s
            ^<HOST> -.*"(POST|PUT) /v1/sys/auth.*" (400|401|403)\s
            ^<HOST> -.*"(POST|PUT) .*/login.*" (400|401|403)\s

ignoreregex =
FILTER

        # Générer le jail
        cat > "${INSTALL_DIR}/fail2ban/openbao-jail.conf" <<'JAIL'
# Jail fail2ban pour OpenBao

[openbao]
enabled  = true
port     = http,https
filter   = openbao
logpath  = /var/log/nginx/*access.log
maxretry = 5
findtime = 600
bantime  = 3600
action   = iptables-multiport[name=openbao, port="http,https", protocol=tcp]
JAIL

        # Copier vers fail2ban
        cp "${INSTALL_DIR}/fail2ban/openbao.conf" /etc/fail2ban/filter.d/openbao.conf
        cp "${INSTALL_DIR}/fail2ban/openbao-jail.conf" /etc/fail2ban/jail.d/openbao.conf
        ok "Fichiers copiés dans /etc/fail2ban/"

        # Recharger fail2ban
        step "Rechargement de fail2ban..."
        if systemctl reload fail2ban; then
            ok "fail2ban rechargé"
        else
            warn "Échec du rechargement, tentative de restart..."
            systemctl restart fail2ban
        fi

        # Attendre que fail2ban initialise le jail
        sleep 2
        step "Vérification du jail openbao..."
        if fail2ban-client status openbao &>/dev/null; then
            ok "Jail openbao actif"
            JAIL_STATUS=$(fail2ban-client status openbao 2>/dev/null | grep "Currently banned" || echo "")
            info "$JAIL_STATUS"
        else
            warn "Le jail n'est pas encore actif. Vérifie avec :"
            info "  sudo fail2ban-client status openbao"
        fi

        # Test du filtre (si des logs existent)
        if [ -f /var/log/nginx/access.log ]; then
            step "Test du filtre contre les logs nginx..."
            MATCHES=$(fail2ban-regex /var/log/nginx/access.log /etc/fail2ban/filter.d/openbao.conf 2>&1 | grep -E "^Lines:" || echo "Aucun log à tester")
            info "$MATCHES"
        fi

        echo ""
        ok "Protection fail2ban configurée !"
        info ""
        info "Commandes utiles :"
        info "  sudo fail2ban-client status openbao              # Voir le statut"
        info "  sudo fail2ban-client set openbao unbanip <IP>    # Débannir une IP"
        info "  sudo fail2ban-regex /var/log/nginx/access.log /etc/fail2ban/filter.d/openbao.conf  # Tester le filtre"
    fi
else
    info "Protection fail2ban ignorée."
    info "Tu peux la configurer plus tard en copiant les fichiers depuis ${INSTALL_DIR}/fail2ban/"
fi

# ============================================================================
# RÉCAP FINAL
# ============================================================================
title "✓ Installation terminée"

echo -e "${GREEN}${BOLD}  OpenBao est opérationnel !${NC}"
echo ""
info "  URL          : https://${DOMAIN}"
info "  Health check : https://${DOMAIN}/v1/sys/health"
info "  Secrets      : secret/${APP_NAME}/*"
info "  Auth         : AppRole (role: ${APP_NAME})"
echo ""
echo -e "${BOLD}  Actions à faire MAINTENANT :${NC}"
echo ""
warn "1. Copier ${SECRETS_FILE} dans ton gestionnaire de mots de passe"
warn "2. Supprimer le fichier du serveur :"
info "     rm ${SECRETS_FILE}"
warn "3. Copier ${INSTALL_DIR}/scripts/unseal-remote.sh sur ton poste local"
warn "4. Après chaque reboot, unsealer avec :"
info "     ./unseal-remote.sh user@vps ~/openbao-init-secrets.json"
echo ""
info "  Pour écrire un secret :"
info "    docker exec -e BAO_TOKEN=<root-token> openbao bao kv put secret/${APP_NAME}/config ma_cle=ma_valeur"
echo ""
info "  Prochaine étape recommandée : intégration JWT/OIDC avec Keycloak"
info "  pour éliminer les credentials AppRole statiques."
echo ""
