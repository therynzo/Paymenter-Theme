cat <<'SCRIPT_EOF' > paymenter-install.sh
#!/usr/bin/env bash
# Paymenter one-command installer (Ubuntu 22.04/24.04, Debian 12).
#   sudo bash paymenter-install.sh
# Installs: PHP 8.3, Nginx, MariaDB, Redis, Composer-free release build, queue worker, cron, optional SSL,
# creates the admin account, and can install the DixHosting theme right after.
set -uo pipefail

INSTALL_DIR="/var/www/paymenter"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG="/var/log/paymenter-install.log"

g="\033[1;32m"; r="\033[1;31m"; c="\033[1;36m"; y="\033[1;33m"; o="\033[0m"
say()  { printf "${c}==>${o} %s\n" "$*"; }
ok()   { printf "${g} ✔${o} %s\n" "$*"; }
warn() { printf "${y} ! %s${o}\n" "$*"; }
die()  { printf "${r} ✘ %s${o}\n" "$*" >&2; exit 1; }

[ "$(id -u)" = "0" ] || die "Run as root:  sudo bash paymenter-install.sh"
. /etc/os-release 2>/dev/null || die "Cannot detect the operating system"
case "${ID:-}" in ubuntu|debian) ;; *) die "Unsupported OS ($ID). Use Ubuntu 22.04/24.04 or Debian 12." ;; esac

pause() { read -r -p "Press Enter to continue..." _ </dev/tty; }
ask() { # ask "Question" "default" -> REPLY
  local q="$1" d="${2:-}" a
  if [ -n "$d" ]; then read -r -p "$q [$d]: " a </dev/tty; REPLY="${a:-$d}"; else read -r -p "$q: " a </dev/tty; REPLY="$a"; fi
}
ask_secret() {
  local a b
  while true; do
    read -r -s -p "$1: " a </dev/tty; echo
    [ "${#a}" -ge 8 ] || { warn "At least 8 characters."; continue; }
    read -r -s -p "Repeat password: " b </dev/tty; echo
    [ "$a" = "$b" ] && { REPLY="$a"; return; }
    warn "Passwords do not match."
  done
}
yesno() { local a; read -r -p "$1 [Y/n]: " a </dev/tty; case "${a:-y}" in y|Y|yes) return 0 ;; *) return 1 ;; esac; }
rand() { tr -dc 'A-Za-z0-9' </dev/urandom | head -c "${1:-24}"; }

has_systemd() {
  [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1
}

svc_start() {
  local svc="$1"
  if has_systemd; then
    systemctl enable --now "$svc" >>"$LOG" 2>&1 || true
  else
    service "$svc" start >>"$LOG" 2>&1 || true
  fi
}

svc_reload_or_restart() {
  local svc="$1"
  if has_systemd; then
    systemctl reload "$svc" >>"$LOG" 2>&1 || systemctl restart "$svc" >>"$LOG" 2>&1
  else
    service "$svc" reload >>"$LOG" 2>&1 || service "$svc" restart >>"$LOG" 2>&1 || service "$svc" start >>"$LOG" 2>&1
  fi
}

banner() {
  clear 2>/dev/null || true
  printf "${c}"
  cat <<'B'
  ____                                  _
 |  _ \ __ _ _   _ _ __ ___   ___ _ __ | |_ ___ _ __
 | |_) / _` | | | | '_ ` _ \ / _ \ '_ \| __/ _ \ '__|
 |  __/ (_| | |_| | | | | | |  __/ | | | ||  __/ |
 |_|   \__,_|\__, |_| |_| |_|\___|_| |_|\__\___|_|
              |___/        installer
B
  printf "${o}\n"
}

menu() {
  banner
  echo "  1) Install Paymenter (full automatic)"
  echo "  2) Install the DixHosting theme on an existing Paymenter"
  echo "  3) Update Paymenter"
  echo "  4) Show admin / database info of this install"
  echo "  0) Exit"
  echo
  read -r -p "Select an option: " CHOICE </dev/tty
}

# ------------------------------------------------------------------ helpers
php_bin() { echo "php8.3"; }
artisan() { (cd "$INSTALL_DIR" && sudo -u www-data php8.3 artisan "$@"); }

install_packages() {
  say "Installing system packages (this can take a few minutes)..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >>"$LOG" 2>&1
  apt-get install -y software-properties-common curl ca-certificates gnupg lsb-release apt-transport-https tar unzip git cron openssl >>"$LOG" 2>&1 || die "Base packages failed (see $LOG)"

  if ! command -v php8.3 >/dev/null 2>&1; then
    if [ "$ID" = "ubuntu" ]; then
      add-apt-repository -y ppa:ondrej/php >>"$LOG" 2>&1
    else
      curl -fsSL https://packages.sury.org/php/apt.gpg -o /etc/apt/trusted.gpg.d/php.gpg >>"$LOG" 2>&1
      echo "deb https://packages.sury.org/php/ $(lsb_release -sc) main" >/etc/apt/sources.list.d/php.list
    fi
    apt-get update -y >>"$LOG" 2>&1
  fi

  apt-get install -y nginx mariadb-server redis-server \
    php8.3 php8.3-cli php8.3-fpm php8.3-common php8.3-mysql php8.3-mbstring php8.3-bcmath php8.3-xml \
    php8.3-curl php8.3-zip php8.3-gd php8.3-intl php8.3-redis php8.3-soap >>"$LOG" 2>&1 \
    || die "Package installation failed (see $LOG)"

  # Node.js 20 (needed for theme builds)
  if ! command -v node >/dev/null 2>&1 || [ "$(node -p 'process.versions.node.split(".")[0]')" -lt 20 ]; then
    curl -fsSL https://deb.nodesource.com/setup_20.x | bash - >>"$LOG" 2>&1
    apt-get install -y nodejs >>"$LOG" 2>&1 || warn "Node.js install failed - theme builds will need it later"
  fi

  mkdir -p /run/mysqld && chown mysql:mysql /run/mysqld 2>/dev/null || true
  for svc in mariadb redis-server nginx php8.3-fpm cron; do
    svc_start "$svc"
  done
  ok "System packages ready"
}

setup_database() {
  say "Creating the database..."
  if ! mysqladmin ping --silent >/dev/null 2>&1; then
    mkdir -p /run/mysqld && chown mysql:mysql /run/mysqld 2>/dev/null || true
    svc_start mariadb
    sleep 2
  fi
  DB_NAME="paymenter"; DB_USER="paymenter"; DB_PASS="$(rand 24)"
  mysql -u root <<SQL >>"$LOG" 2>&1 || die "Database setup failed (see $LOG)"
CREATE DATABASE IF NOT EXISTS \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '$DB_USER'@'127.0.0.1' IDENTIFIED BY '$DB_PASS';
ALTER USER '$DB_USER'@'127.0.0.1' IDENTIFIED BY '$DB_PASS';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'127.0.0.1';
FLUSH PRIVILEGES;
SQL
  ok "Database '$DB_NAME' ready"
}

download_paymenter() {
  say "Downloading the latest Paymenter release..."
  mkdir -p "$INSTALL_DIR"
  local tmp; tmp="$(mktemp -d)"
  curl -fsSL -o "$tmp/p.tar.gz" https://github.com/paymenter/paymenter/releases/latest/download/paymenter.tar.gz || die "Download failed"
  tar -xzf "$tmp/p.tar.gz" -C "$INSTALL_DIR" || die "Extract failed"
  rm -rf "$tmp"
  chmod -R 755 "$INSTALL_DIR/storage" "$INSTALL_DIR/bootstrap/cache"
  ok "Paymenter files placed in $INSTALL_DIR"
}

configure_app() {
  say "Configuring Paymenter..."
  cd "$INSTALL_DIR"
  [ -f .env ] || cp .env.example .env
  sed -i "s|^APP_URL=.*|APP_URL=$SCHEME://$DOMAIN|" .env || true
  grep -q '^APP_URL=' .env || echo "APP_URL=$SCHEME://$DOMAIN" >>.env
  sed -i "s|^DB_PASSWORD=.*|DB_PASSWORD=$DB_PASS|; s|^DB_DATABASE=.*|DB_DATABASE=$DB_NAME|; s|^DB_USERNAME=.*|DB_USERNAME=$DB_USER|" .env
  chown -R www-data:www-data "$INSTALL_DIR"
  sudo -u www-data php8.3 artisan key:generate --force >>"$LOG" 2>&1 || die "key:generate failed"
  sudo -u www-data php8.3 artisan storage:link >>"$LOG" 2>&1 || true
  sudo -u www-data php8.3 artisan migrate --force --seed >>"$LOG" 2>&1 || die "Database migration failed (see $LOG)"
  sudo -u www-data php8.3 artisan db:seed --class=CustomPropertySeeder --force >>"$LOG" 2>&1 || true
  sudo -u www-data php8.3 artisan app:init "$COMPANY" "$SCHEME://$DOMAIN" >>"$LOG" 2>&1 || warn "app:init reported a problem"
  ok "Application configured"
}

create_admin() {
  say "Creating the admin account..."
  local role
  role="$(cd "$INSTALL_DIR" && sudo -u www-data php8.3 artisan tinker --execute='echo \App\Models\Role::where("name","admin")->value("id");' 2>/dev/null | tail -n1 | tr -dc '0-9')"
  role="${role:-1}"
  (cd "$INSTALL_DIR" && sudo -u www-data php8.3 artisan app:user:create "$ADMIN_FIRST" "$ADMIN_LAST" "$ADMIN_EMAIL" "$ADMIN_PASS" "$role" --no-interaction) >>"$LOG" 2>&1 \
    && ok "Admin $ADMIN_EMAIL created" || warn "Could not create the admin automatically. Run: cd $INSTALL_DIR && php artisan app:user:create"
}

setup_services() {
  say "Setting up cron and the queue worker..."
  (crontab -u www-data -l 2>/dev/null | grep -v "paymenter/artisan"; echo "* * * * * php8.3 $INSTALL_DIR/artisan schedule:run >> /dev/null 2>&1") | crontab -u www-data -
  cat >/etc/systemd/system/paymenter.service <<UNIT
[Unit]
Description=Paymenter Queue Worker
After=redis-server.service mariadb.service

[Service]
User=www-data
Group=www-data
Restart=always
ExecStart=/usr/bin/php8.3 $INSTALL_DIR/artisan queue:work
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5s

[Install]
WantedBy=multi-user.target
UNIT
  if has_systemd; then
    systemctl daemon-reload
    systemctl enable --now paymenter.service >>"$LOG" 2>&1 || warn "Queue worker did not start"
  else
    svc_start cron
    pkill -f "artisan queue:work" 2>/dev/null || true
    nohup sudo -u www-data php8.3 "$INSTALL_DIR/artisan" queue:work --sleep=3 --tries=3 >/var/log/paymenter-queue.log 2>&1 &
    cat >/usr/local/bin/start-paymenter.sh <<STARTHELPER
#!/usr/bin/env bash
mkdir -p /run/mysqld && chown mysql:mysql /run/mysqld 2>/dev/null || true
for svc in mariadb redis-server php8.3-fpm nginx cron; do service "\$svc" start; done
pgrep -f "artisan queue:work" >/dev/null || nohup sudo -u www-data php8.3 $INSTALL_DIR/artisan queue:work --sleep=3 --tries=3 >/var/log/paymenter-queue.log 2>&1 &
STARTHELPER
    chmod +x /usr/local/bin/start-paymenter.sh
  fi
  ok "Cron + queue worker running"
}

setup_nginx() {
  say "Configuring Nginx for $DOMAIN..."
  rm -f /etc/nginx/sites-enabled/default
  cat >/etc/nginx/sites-available/paymenter.conf <<NGX
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;
    root $INSTALL_DIR/public;
    index index.php;
    client_max_body_size 100m;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }
    location ~ \.php\$ {
        fastcgi_pass unix:/run/php/php8.3-fpm.sock;
        fastcgi_param SCRIPT_FILENAME \$realpath_root\$fastcgi_script_name;
        include fastcgi_params;
    }
    location ~ /\.(?!well-known).* { deny all; }
}
NGX
  ln -sf /etc/nginx/sites-available/paymenter.conf /etc/nginx/sites-enabled/paymenter.conf
  nginx -t >>"$LOG" 2>&1 && svc_reload_or_restart nginx || die "Nginx config test failed (see $LOG)"
  ok "Nginx ready on http://$DOMAIN"
}

setup_ssl() {
  [ "$WANT_SSL" = "y" ] || return 0
  say "Requesting a free SSL certificate..."
  apt-get install -y certbot python3-certbot-nginx >>"$LOG" 2>&1
  if certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$ADMIN_EMAIL" --redirect >>"$LOG" 2>&1; then
    SCHEME="https"
    sed -i "s|^APP_URL=.*|APP_URL=https://$DOMAIN|" "$INSTALL_DIR/.env"
    artisan app:init "$COMPANY" "https://$DOMAIN" >>"$LOG" 2>&1 || true
    artisan config:clear >>"$LOG" 2>&1 || true
    ok "HTTPS enabled"
  else
    warn "SSL failed (is $DOMAIN pointing to this server's IP?). Later run: certbot --nginx -d $DOMAIN"
  fi
}

install_theme() {
  local script="$HERE/install.sh"
  if [ -f "$script" ] && [ -d "$HERE/theme/dixhosting" ]; then
    say "Installing the DixHosting theme..."
    PAYMENTER_DIR="${1:-$INSTALL_DIR}" bash "$script"
  else
    warn "install.sh / theme folder not found next to this script. Clone your theme repo and run its install.sh."
  fi
}

save_info() {
  umask 077
  cat >/root/paymenter-info.txt <<INFO
URL:        $SCHEME://$DOMAIN
Admin:      $ADMIN_EMAIL
Directory:  $INSTALL_DIR
Database:   $DB_NAME  user: $DB_USER  password: $DB_PASS
Log:        $LOG
INFO
}

# ------------------------------------------------------------------ actions
do_install() {
  banner
  echo "Paymenter installation - answer 3 questions, everything else is automatic."
  echo
  if [ -f "$INSTALL_DIR/artisan" ]; then
    warn "Paymenter already exists in $INSTALL_DIR."
    yesno "Install anyway? (this would overwrite files and may reset nothing in the database)" || return
  fi
  while true; do
    ask "Domain for your panel (example: billing.example.com)"; DOMAIN="${REPLY#http://}"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%%/*}"
    [[ "$DOMAIN" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] && break
    warn "That does not look like a domain."
  done
  ask "Company / site name" "${DOMAIN%%.*}"; COMPANY="$REPLY"
  while true; do
    ask "Admin e-mail (used to log in)"; ADMIN_EMAIL="$REPLY"
    [[ "$ADMIN_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[A-Za-z]{2,}$ ]] && break
    warn "Enter a valid e-mail."
  done
  ask "Admin first name" "Admin"; ADMIN_FIRST="$REPLY"
  ask "Admin last name" "User"; ADMIN_LAST="$REPLY"
  ask_secret "Admin password (min 8 characters)"; ADMIN_PASS="$REPLY"
  WANT_SSL="n"; yesno "Enable free HTTPS (Let's Encrypt)? The domain must already point to this server" && WANT_SSL="y"
  WANT_THEME="n"
  if [ -f "$HERE/install.sh" ] && [ -d "$HERE/theme/dixhosting" ]; then
    yesno "Also install the DixHosting theme?" && WANT_THEME="y"
  fi
  SCHEME="http"
  echo
  : >"$LOG"
  install_packages
  setup_database
  download_paymenter
  configure_app
  create_admin
  setup_services
  setup_nginx
  setup_ssl
  save_info
  [ "$WANT_THEME" = "y" ] && install_theme "$INSTALL_DIR"
  echo
  ok "Paymenter is installed!"
  echo
  echo "  Panel:    $SCHEME://$DOMAIN"
  echo "  Admin:    $SCHEME://$DOMAIN/admin   (login: $ADMIN_EMAIL)"
  echo "  Info:     /root/paymenter-info.txt"
  echo "  Log:      $LOG"
  echo
  pause
}

do_theme() {
  banner
  local d="$INSTALL_DIR"
  [ -f "$d/artisan" ] || { ask "Paymenter folder" "/var/www/paymenter"; d="$REPLY"; }
  [ -f "$d/artisan" ] || { warn "No Paymenter found in $d"; pause; return; }
  install_theme "$d"
  pause
}

do_update() {
  banner
  [ -f "$INSTALL_DIR/artisan" ] || { warn "Paymenter not found in $INSTALL_DIR"; pause; return; }
  say "Updating Paymenter..."
  (cd "$INSTALL_DIR" && sudo -u www-data php8.3 artisan app:upgrade --user=www-data --group=www-data --no-interaction) && ok "Updated" || warn "Update failed"
  pause
}

do_info() {
  banner
  [ -f /root/paymenter-info.txt ] && cat /root/paymenter-info.txt || warn "No info file (Paymenter was not installed with this script)."
  echo; pause
}

while true; do
  menu
  case "$CHOICE" in
    1) do_install ;;
    2) do_theme ;;
    3) do_update ;;
    4) do_info ;;
    0|q|Q) exit 0 ;;
    *) warn "Invalid option"; sleep 1 ;;
  esac
done
SCRIPT_EOF
chmod +x paymenter-install.sh
