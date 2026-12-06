#!/usr/bin/env bash
# DixHosting theme installer for Paymenter.
#   git clone <your-repo> && cd <your-repo> && sudo bash install.sh
# Optional:  PAYMENTER_DIR=/path/to/paymenter sudo -E bash install.sh
#            bash install.sh --no-build    (skip npm build)
#            bash install.sh --no-activate (copy files only, keep current theme)
set -uo pipefail

THEME="dixhosting"
EXT_TYPE="Others"
EXT_NAME="DixHosting"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD=1; ACTIVATE=1; ACTION=""; YES=0
for a in "$@"; do
  case "$a" in
    --no-build) BUILD=0 ;; --no-activate) ACTIVATE=0 ;; -y|--yes) YES=1 ;;
    install|update|uninstall) ACTION="$a" ;;
  esac
done

c_ok="\033[1;32m"; c_err="\033[1;31m"; c_inf="\033[1;36m"; c_off="\033[0m"
say()  { printf "${c_inf}==>${c_off} %s\n" "$*"; }
ok()   { printf "${c_ok} ✔${c_off} %s\n" "$*"; }
warn() { printf "\033[1;33m ! %s${c_off}\n" "$*"; }
die()  { printf "${c_err} ✘ %s${c_off}\n" "$*" >&2; exit 1; }

if [ -z "$ACTION" ]; then
  if [ -t 0 ]; then
    printf "\n  \033[1mDixHosting theme for Paymenter\033[0m\n\n    1) Install theme\n    2) Update theme (keeps your plans and settings)\n    3) Uninstall theme\n    0) Exit\n\n"
    read -rp "  Select [1-3]: " _c
    case "$_c" in 1) ACTION=install ;; 2) ACTION=update ;; 3) ACTION=uninstall ;; *) exit 0 ;; esac
  else
    ACTION=install
  fi
fi

[ -d "$SRC/theme/$THEME" ]            || die "theme/$THEME not found next to install.sh"
[ -d "$SRC/extension/$EXT_NAME" ]     || die "extension/$EXT_NAME not found next to install.sh"

# ---------------------------------------------------------------- find Paymenter
is_paymenter() { [ -f "$1/artisan" ] && [ -d "$1/themes/default" ] && [ -d "$1/extensions" ]; }

find_paymenter() {
  if [ -n "${PAYMENTER_DIR:-}" ]; then is_paymenter "$PAYMENTER_DIR" && { echo "$PAYMENTER_DIR"; return; }; die "PAYMENTER_DIR=$PAYMENTER_DIR is not a Paymenter install"; fi
  local c
  for c in /var/www/paymenter /var/www/html/paymenter /var/www/html /var/www/billing /srv/paymenter /opt/paymenter /home/*/paymenter /usr/share/nginx/html/paymenter "$PWD" "$SRC/.." "$SRC/../.."; do
    [ -d "$c" ] && is_paymenter "$c" && { (cd "$c" && pwd); return; }
  done
  # last resort: search the disk
  local hit
  hit="$(find /var/www /srv /opt /home /usr/share/nginx -maxdepth 5 -name artisan -type f 2>/dev/null | while read -r f; do d="$(dirname "$f")"; is_paymenter "$d" && { echo "$d"; break; }; done)"
  [ -n "$hit" ] && { echo "$hit"; return; }
  return 1
}

say "Looking for Paymenter..."
PM="$(find_paymenter)" || die "Could not find Paymenter. Re-run with:  PAYMENTER_DIR=/path/to/paymenter bash install.sh"
ok "Found Paymenter at $PM"

OWNER="$(stat -c '%U:%G' "$PM/artisan" 2>/dev/null || echo "www-data:www-data")"
PHP="$(command -v php || true)"; [ -n "$PHP" ] || die "php not found"
run_artisan() {
  if [ "$(id -u)" = "0" ] && [ "${OWNER%%:*}" != "root" ] && id "${OWNER%%:*}" >/dev/null 2>&1; then
    (cd "$PM" && su -s /bin/bash "${OWNER%%:*}" -c "$PHP artisan $*")
  else
    (cd "$PM" && "$PHP" artisan "$@")
  fi
}


# ---------------------------------------------------------------- uninstall
if [ "$ACTION" = "uninstall" ]; then
  if [ "$YES" != "1" ]; then
    read -rp "Remove the DixHosting theme from $PM ? [y/N] " _a
    case "$_a" in y|Y|yes) ;; *) echo "Cancelled."; exit 0 ;; esac
    read -rp "Also delete the DixHosting plans/games data from the database? [y/N] " _d
  else
    _d="n"
  fi
  say "Switching back to the default theme..."
  run_artisan app:settings:change theme default >/tmp/dix_theme.log 2>&1 && ok "Theme set to default" || warn "Set it manually: Admin -> Settings -> Theme"
  say "Disabling the extension..."
  cat > /tmp/dix_remove.php <<'PHP'
<?php
\App\Models\Extension::where('extension', 'DixHosting')->where('type', 'other')->delete();
echo "removed\n";
PHP
  chmod 644 /tmp/dix_remove.php
  run_artisan tinker --execute="require '/tmp/dix_remove.php';" >/tmp/dix_remove.log 2>&1 && ok "Extension removed" || warn "See /tmp/dix_remove.log"
  case "${_d:-n}" in y|Y|yes)
    run_artisan migrate:rollback --force --path="extensions/$EXT_TYPE/$EXT_NAME/database/migrations" >/tmp/dix_rollback.log 2>&1 \
      && ok "DixHosting tables dropped" || warn "Could not drop tables (see /tmp/dix_rollback.log)" ;;
  esac
  say "Deleting files..."
  rm -rf "$PM/themes/$THEME" "$PM/public/assets/$THEME" "$PM/public/build/themes/$THEME" "$PM/public/themes/$THEME" "$PM/extensions/$EXT_TYPE/$EXT_NAME"
  for c in optimize:clear view:clear config:clear route:clear cache:clear; do run_artisan "$c" >/dev/null 2>&1 || true; done
  for svc in php8.4-fpm php8.3-fpm php8.2-fpm php-fpm; do
    { systemctl reload "$svc" >/dev/null 2>&1 || service "$svc" reload >/dev/null 2>&1; } && break
  done
  ok "DixHosting theme uninstalled."
  exit 0
fi

if [ "$ACTION" = "update" ]; then say "Updating DixHosting (plans and settings are kept)..."; fi

# ---------------------------------------------------------------- copy files
say "Copying theme..."
mkdir -p "$PM/themes/$THEME" "$PM/public/assets/$THEME"
rm -rf "$PM/themes/$THEME/views" "$PM/themes/$THEME/css" "$PM/themes/$THEME/js"
# everything except the (large) assets folder goes into themes/
( cd "$SRC/theme/$THEME" && tar cf - --exclude=./assets . ) | ( cd "$PM/themes/$THEME" && tar xf - )
# static images/svg/flags are served from public/
cp -a "$SRC/theme/$THEME/assets/." "$PM/public/assets/$THEME/"
ok "Theme -> themes/$THEME, assets -> public/assets/$THEME"

say "Copying extension (pages + plan editor)..."
mkdir -p "$PM/extensions/$EXT_TYPE"
rm -rf "$PM/extensions/$EXT_TYPE/$EXT_NAME"
cp -a "$SRC/extension/$EXT_NAME" "$PM/extensions/$EXT_TYPE/$EXT_NAME"
ok "Extension -> extensions/$EXT_TYPE/$EXT_NAME"

chown -R "$OWNER" "$PM/themes/$THEME" "$PM/public/assets/$THEME" "$PM/extensions/$EXT_TYPE/$EXT_NAME" 2>/dev/null || true

# ---------------------------------------------------------------- register extension
say "Registering the DixHosting extension (database tables + default plans)..."
cat > /tmp/dix_register.php <<'PHP'
<?php
$e = \App\Models\Extension::withTrashed()->where('extension', 'DixHosting')->where('type', 'other')->first();
if (!$e) {
    \App\Models\Extension::create(['name' => 'DixHosting', 'extension' => 'DixHosting', 'type' => 'other', 'enabled' => true]);
    echo "created\n";
} else {
    if ($e->trashed()) { $e->restore(); }
    $e->enabled = true; $e->save();
    echo "enabled\n";
}
PHP
chmod 644 /tmp/dix_register.php
if run_artisan tinker --execute="require '/tmp/dix_register.php';" >/tmp/dix_register.log 2>&1; then
  ok "Extension registered: $(tail -n1 /tmp/dix_register.log)"
else
  warn "Could not register the extension automatically (see /tmp/dix_register.log). Enable it in Admin -> Extensions."
fi
run_artisan app:extension:install other "$EXT_NAME" >/tmp/dix_install.log 2>&1 \
  && ok "Extension installed" || warn "extension:install reported a problem (see /tmp/dix_install.log)"
# make sure the tables + default plans exist even if the installer hook did not run them
run_artisan migrate --force --path="extensions/$EXT_TYPE/$EXT_NAME/database/migrations" --realpath >/tmp/dix_migrate.log 2>&1 \
  || run_artisan migrate --force --path="extensions/$EXT_TYPE/$EXT_NAME/database/migrations" >>/tmp/dix_migrate.log 2>&1 || true
cat > /tmp/dix_check.php <<'PHP'
<?php
echo \Illuminate\Support\Facades\Schema::hasTable('dix_plans') ? (int) \Illuminate\Support\Facades\DB::table('dix_plans')->count() : -1;
PHP
chmod 644 /tmp/dix_check.php
DIXN="$(run_artisan tinker --execute="require '/tmp/dix_check.php';" 2>/dev/null | tail -n1 | tr -dc '0-9-')"
if [ -n "$DIXN" ] && [ "$DIXN" -ge 0 ] 2>/dev/null; then ok "Plans in database: $DIXN"; else warn "DixHosting tables missing - see /tmp/dix_migrate.log"; fi

# ---------------------------------------------------------------- build assets
if [ "$BUILD" = "1" ]; then
  if command -v npm >/dev/null 2>&1; then
    say "Installing node packages and building the theme (takes 1-3 minutes)..."
    ( cd "$PM" && npm install --no-audit --no-fund >/tmp/dix_npm.log 2>&1 && npm run build "$THEME" >>/tmp/dix_npm.log 2>&1 ) \
      && ok "Theme built" || { warn "npm build failed. Log: /tmp/dix_npm.log. Fix, then run:  cd $PM && npm run build $THEME"; }
  else
    warn "npm not found. Install Node.js 20+, then run:  cd $PM && npm install && npm run build $THEME"
  fi
fi
chown -R "$OWNER" "$PM/public" "$PM/storage" "$PM/bootstrap/cache" 2>/dev/null || true

# ---------------------------------------------------------------- activate + caches
if [ "$ACTIVATE" = "1" ]; then
  say "Activating theme..."
  run_artisan app:settings:change theme "$THEME" >/tmp/dix_theme.log 2>&1 \
    && ok "Theme set to $THEME" || warn "Could not set the theme automatically. Admin -> Settings -> Theme -> choose DixHosting"
fi
say "Clearing caches..."
for c in optimize:clear view:clear config:clear route:clear cache:clear; do run_artisan "$c" >/dev/null 2>&1 || true; done
run_artisan filament:cache-components >/dev/null 2>&1 || true
run_artisan livewire:discover >/dev/null 2>&1 || true
# Paymenter's queue/php-fpm may hold old code
for svc in php8.4-fpm php8.3-fpm php8.2-fpm php-fpm; do
  { systemctl reload "$svc" >/dev/null 2>&1 || service "$svc" reload >/dev/null 2>&1; } && break
done
systemctl restart paymenter >/dev/null 2>&1 || supervisorctl restart paymenter-queue >/dev/null 2>&1 || true

echo
ok "DixHosting is installed."
cat <<TXT

  Storefront:       open your site (hard refresh: Ctrl+Shift+R)
  Theme options:    Admin -> Settings -> Theme (colours, sections, text, links, JSON lists)
  Plans:            Admin -> DixHosting -> Plans / Games / Plan types
                    (edit, hide, or delete VPS / Dedicated / Game plans; a page and its menu
                     link disappear automatically when it has no plans)
  Logo/branding:    Admin -> Settings -> Theme -> Branding & colours

  Run again and choose "Update" any time, or "Uninstall" to remove the theme.
TXT
