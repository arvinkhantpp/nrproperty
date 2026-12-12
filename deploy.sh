#!/usr/bin/env bash
# NR Property: one-command deploy for an Ubuntu/Debian VPS.
#
#   First time:  ./deploy.sh nrproperty.com
#   Update:      ./deploy.sh
#
# What it does (safe to run again any time):
#   1. Installs Docker if it is missing (and adds swap on small servers so the build doesn't run out of memory).
#   2. Pulls the latest code from git.
#   3. Creates .env on the first run, with random secrets and a random database password.
#   4. Starts Postgres and downloads the site image GitHub built (BUILD_ON_SERVER=1 in .env: builds here).
#   5. Loads the placeholder content into an empty database (first run only), then starts the site
#      on port APP_PORT (default 3012).
#   6. With a domain: points Caddy (or Nginx) at the site, so https://<domain> works.
#
# Options:
#   --port N     host port for the site (default 3012, saved in .env)
#   --seed       load placeholder content again (only works on an empty database)
#   --no-proxy   don't touch Caddy/Nginx
#   --no-pull    don't run git pull
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

DOMAIN=""
PORT=""
SEED=0
PROXY=1
PULL=1
while [ $# -gt 0 ]; do
  case "$1" in
    --port) PORT="$2"; shift ;;
    --port=*) PORT="${1#*=}" ;;
    --seed) SEED=1 ;;
    --no-proxy) PROXY=0 ;;
    --no-pull) PULL=0 ;;
    -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
    -*) echo "Unknown option: $1" >&2; exit 1 ;;
    *) DOMAIN="${1#http://}"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%%/*}" ;;
  esac
  shift
done

say() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m!! %s\033[0m\n' "$*"; }
SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo"

# ── 1. Docker (+ swap) ───────────────────────────────────────────────────────
if ! command -v docker >/dev/null 2>&1; then
  say "Installing Docker"
  curl -fsSL https://get.docker.com | $SUDO sh
fi
if ! $SUDO docker compose version >/dev/null 2>&1; then
  say "Installing the Docker Compose plugin"
  $SUDO apt-get update -y && $SUDO apt-get install -y docker-compose-plugin
fi
DC="$SUDO docker compose"

mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
swap_kb=$(awk '/SwapTotal/ {print $2}' /proc/meminfo)
if [ $(( (mem_kb + swap_kb) / 1024 )) -lt 3500 ] && [ ! -f /swapfile ]; then
  say "Adding a 4 GB swap file (small servers need it)"
  $SUDO fallocate -l 4G /swapfile || $SUDO dd if=/dev/zero of=/swapfile bs=1M count=4096
  $SUDO chmod 600 /swapfile && $SUDO mkswap /swapfile && $SUDO swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' | $SUDO tee -a /etc/fstab >/dev/null
fi

# ── 2. Latest code ───────────────────────────────────────────────────────────
if [ "$PULL" = 1 ] && [ -d .git ]; then
  say "Pulling the latest code"
  before=$(git rev-parse HEAD)
  git pull --ff-only
  if [ "$(git rev-parse HEAD)" != "$before" ]; then
    # This script may have changed: run the new copy.
    args=(--no-pull); [ -n "$DOMAIN" ] && args+=("$DOMAIN"); [ -n "$PORT" ] && args+=(--port "$PORT")
    [ "$SEED" = 1 ] && args+=(--seed); [ "$PROXY" = 0 ] && args+=(--no-proxy)
    exec bash "$0" "${args[@]}"
  fi
fi

# ── 3. .env ──────────────────────────────────────────────────────────────────
get_env() { grep -E "^$1=" .env 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '"' || true; }
set_env() {
  local tmp; tmp=$(mktemp)
  if grep -qE "^$1=" .env; then
    awk -v k="$1" -v v="$2" 'BEGIN{FS=OFS="="} $1==k {print k "=" v; next} {print}' .env >"$tmp"
  else
    cat .env >"$tmp"; printf '%s=%s\n' "$1" "$2" >>"$tmp"
  fi
  cat "$tmp" >.env; rm -f "$tmp"
}
rand() { openssl rand -hex "$1" 2>/dev/null || head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }
port_busy() { ss -ltnH "( sport = :$1 )" 2>/dev/null | grep -q .; }

FIRST_RUN=0
if [ ! -f .env ]; then
  FIRST_RUN=1
  say "Creating .env with new secrets"
  cp .env.example .env
  chmod 600 .env
  set_env PAYLOAD_SECRET "$(rand 32)"
  set_env REVALIDATE_SECRET "$(rand 24)"
  set_env POSTGRES_USER nr
  set_env POSTGRES_DB nrproperty
  project=$(basename "$PWD" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')
  if $SUDO docker volume inspect "${project}_pgdata" >/dev/null 2>&1; then
    warn "A database volume already exists, so the old database password (nr) is kept."
    set_env POSTGRES_PASSWORD nr
  else
    set_env POSTGRES_PASSWORD "$(rand 16)"
  fi
  db_port=5432
  while port_busy "$db_port"; do db_port=$((db_port + 1)); done
  set_env DB_PORT "$db_port"
  set_env APP_PORT "${PORT:-3012}"
fi

[ -n "$PORT" ] && set_env APP_PORT "$PORT"
[ -z "$(get_env APP_PORT)" ] && set_env APP_PORT 3012
[ -z "$(get_env DB_PORT)" ] && set_env DB_PORT 5432
case "$(get_env PAYLOAD_SECRET)" in ""|change-me) set_env PAYLOAD_SECRET "$(rand 32)" ;; esac
case "$(get_env REVALIDATE_SECRET)" in ""|change-me) set_env REVALIDATE_SECRET "$(rand 24)" ;; esac
APP_PORT=$(get_env APP_PORT)

if [ -n "$DOMAIN" ]; then
  set_env NEXT_PUBLIC_SITE_URL "https://$DOMAIN"
elif [ "$FIRST_RUN" = 1 ]; then
  ip=$(curl -fsS4 --max-time 5 https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')
  set_env NEXT_PUBLIC_SITE_URL "http://$ip:$APP_PORT"
  warn "No domain given: the site URL is http://$ip:$APP_PORT. Run ./deploy.sh <domain> later to change it."
fi
# Keep the app's own DATABASE_URL in step with the container setup (compose overrides it anyway).
set_env DATABASE_URL "postgres://$(get_env POSTGRES_USER):$(get_env POSTGRES_PASSWORD)@db:5432/$(get_env POSTGRES_DB)"

# ── 4. Site image ────────────────────────────────────────────────────────────
SEEDING=0
{ [ "$FIRST_RUN" = 1 ] || [ "$SEED" = 1 ]; } && SEEDING=1
say "Starting Postgres"
$DC up -d --wait db
if [ "$(get_env BUILD_ON_SERVER)" = 1 ]; then
  say "Building the site on this server (BUILD_ON_SERVER=1; slow on small servers)"
  $DC build app
  [ "$SEEDING" = 1 ] && $DC --profile tools build tools
else
  say "Downloading the site image that GitHub built"
  pulled=1
  $DC pull app || pulled=0
  [ "$SEEDING" = 1 ] && { $DC --profile tools pull tools || pulled=0; }
  if [ "$pulled" = 0 ]; then
    warn "Couldn't download the image from ghcr.io. Check that GitHub's 'Build site image' workflow finished"
    warn "and that the nrproperty package is public (GitHub > Packages > nrproperty > Package settings)."
    warn "Or build here instead: echo BUILD_ON_SERVER=1 >> .env && ./deploy.sh"
    exit 1
  fi
  if [ -n "$DOMAIN" ]; then
    warn "Set the repository variable NEXT_PUBLIC_SITE_URL=https://$DOMAIN on GitHub (Settings > Secrets and"
    warn "variables > Actions > Variables) and re-run 'Build site image', so links in the image use the domain."
  fi
fi

# ── 5. Placeholder content, then start the site ──────────────────────────────
# The seed runs before the site starts, so the site never caches pages from an empty database.
if [ "$SEEDING" = 1 ]; then
  say "Loading placeholder content (skipped if the database already has content)"
  $DC --profile tools run --rm tools pnpm seed || warn "Seed failed; the site still works. Try again with ./deploy.sh --seed"
fi
# The seed writes media as root, but the site runs as user 1001 and must be able to save uploads there.
$DC run --rm --no-deps --user root --entrypoint chown app -R 1001:1001 /app/media /app/media-private >/dev/null \
  || warn "Couldn't fix the media folder's owner; uploads may fail."
say "Starting the site"
if [ "$SEEDING" = 1 ]; then
  $DC up -d --no-build --force-recreate app
else
  $DC up -d --no-build app
fi
$SUDO docker image prune -f >/dev/null || true

# ── 6. HTTPS proxy ───────────────────────────────────────────────────────────
if [ -n "$DOMAIN" ] && [ "$PROXY" = 1 ]; then
  if command -v nginx >/dev/null 2>&1 && ! command -v caddy >/dev/null 2>&1; then
    conf=/etc/nginx/sites-available/nrproperty
    if [ ! -f "$conf" ]; then
      say "Adding an Nginx site for $DOMAIN"
      $SUDO tee "$conf" >/dev/null <<NGINX
server {
    listen 80;
    server_name $DOMAIN www.$DOMAIN;
    client_max_body_size 50m;
    location / {
        proxy_pass http://127.0.0.1:$APP_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
NGINX
      $SUDO ln -sf "$conf" /etc/nginx/sites-enabled/nrproperty
      $SUDO nginx -t && $SUDO systemctl reload nginx
      echo "For HTTPS run: sudo apt install -y certbot python3-certbot-nginx && sudo certbot --nginx -d $DOMAIN -d www.$DOMAIN"
    fi
  elif ! command -v caddy >/dev/null 2>&1 && port_busy 80; then
    warn "Something else already uses port 80, so no web server was set up."
    echo "Point your web server for $DOMAIN at http://127.0.0.1:$APP_PORT"
  else
    if ! command -v caddy >/dev/null 2>&1; then
      say "Installing Caddy (automatic HTTPS)"
      $SUDO apt-get update -y
      $SUDO apt-get install -y debian-keyring debian-archive-keyring apt-transport-https curl gnupg
      curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | $SUDO gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
      curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | $SUDO tee /etc/apt/sources.list.d/caddy-stable.list >/dev/null
      $SUDO apt-get update -y && $SUDO apt-get install -y caddy
    fi
    if grep -qE "^(https?://)?$DOMAIN[ ,{]" /etc/caddy/Caddyfile 2>/dev/null; then
      warn "$DOMAIN is already in /etc/caddy/Caddyfile; left as it is (it should say reverse_proxy localhost:$APP_PORT)."
    else
      say "Pointing Caddy at the site for $DOMAIN"
      $SUDO cp /etc/caddy/Caddyfile /etc/caddy/Caddyfile.bak
      # Drop Caddy's default welcome page so it doesn't hold port 80.
      $SUDO sed -i '/^:80 *{/,/^}/d' /etc/caddy/Caddyfile
      $SUDO tee -a /etc/caddy/Caddyfile >/dev/null <<CADDY

$DOMAIN {
	encode zstd gzip
	reverse_proxy localhost:$APP_PORT
}

www.$DOMAIN {
	redir https://$DOMAIN{uri} permanent
}
CADDY
      if $SUDO caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1; then
        $SUDO systemctl reload caddy || $SUDO systemctl restart caddy
      else
        $SUDO cp /etc/caddy/Caddyfile.bak /etc/caddy/Caddyfile
        warn "Caddy didn't accept the new config, so it was put back. Add this by hand: $DOMAIN { reverse_proxy localhost:$APP_PORT }"
      fi
    fi
  fi
fi

# ── Done ─────────────────────────────────────────────────────────────────────
say "Checking the site"
ok=0
for _ in $(seq 1 30); do
  if curl -fsS -o /dev/null --max-time 5 "http://127.0.0.1:$APP_PORT"; then ok=1; break; fi
  sleep 2
done
if [ "$ok" = 1 ]; then
  say "Done. The site is running on port $APP_PORT."
else
  warn "The site didn't answer yet. Logs: $DC logs -f app"
fi
echo "  Site:   $(get_env NEXT_PUBLIC_SITE_URL)"
echo "  Admin:  $(get_env NEXT_PUBLIC_SITE_URL)/admin   (first visit: create the admin user)"
echo "  Local:  http://127.0.0.1:$APP_PORT"
echo "  Logs:   $DC logs -f app      Update: ./deploy.sh"
