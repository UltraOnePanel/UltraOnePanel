#!/usr/bin/env bash
# ==============================================================================
# UltraOnePanel Official One-Line Upgrade Utility
# Usage on existing installations (Ubuntu 22.04 / 24.04):
#   curl -fsSL https://raw.githubusercontent.com/UltraOnePanel/UltraOnePanel/main/upgrade.sh | sudo bash
# ==============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; BOLD='\033[1m'; NC='\033[0m'

INSTALL_DIR="/opt/facezila"
RELEASE_URL="${RELEASE_URL:-https://raw.githubusercontent.com/UltraOnePanel/UltraOnePanel/main/ultraonepanel-latest.tar.gz}"

[ "$(id -u)" -eq 0 ] || { echo -e "${RED}[ERROR] This upgrade script must be run as root.${NC}"; exit 1; }
[ -d "$INSTALL_DIR" ] || { echo -e "${RED}[ERROR] UltraOnePanel is not installed in $INSTALL_DIR.${NC}"; exit 1; }

echo -e "${CYAN}${BOLD}========================================================================${NC}"
echo -e "${GREEN}${BOLD}             Upgrading UltraOnePanel to the Latest Version              ${NC}"
echo -e "${CYAN}${BOLD}========================================================================${NC}"

# 1. Create a safety backup of existing panel code
BACKUP_DIR="/var/backups/facezila"
mkdir -p "$BACKUP_DIR"
BACKUP_FILE="$BACKUP_DIR/panel-code-$(date +%Y%m%d-%H%M%S).tar.gz"
tar -czf "$BACKUP_FILE" -C "$INSTALL_DIR" server.bundle.js dist package.json 2>/dev/null || tar -czf "$BACKUP_FILE" -C "$INSTALL_DIR" src dist package.json 2>/dev/null || true
echo -e "${GREEN}✓ Existing code backed up to: ${BACKUP_FILE}${NC}"

# 2. Download latest release archive (resolve exact commit SHA to bypass 5-min /main/ CDN cache)
STAGE="$(mktemp -d)"
echo "Downloading latest UltraOnePanel release package..."
CACHE_BUST="$(date +%s)"
GITHUB_REF="$(curl -fsSL -H "Cache-Control: no-cache" "https://api.github.com/repos/UltraOnePanel/UltraOnePanel/commits/main?t=${CACHE_BUST}" 2>/dev/null | grep -m1 '"sha"' | sed -E 's/.*"sha": *"([^"]+)".*/\1/' || true)"
if [ -n "$GITHUB_REF" ] && [ "$RELEASE_URL" = "https://raw.githubusercontent.com/UltraOnePanel/UltraOnePanel/main/ultraonepanel-latest.tar.gz" ]; then
  EFFECTIVE_RELEASE_URL="https://raw.githubusercontent.com/UltraOnePanel/UltraOnePanel/${GITHUB_REF}/ultraonepanel-latest.tar.gz"
else
  EFFECTIVE_RELEASE_URL="${RELEASE_URL}?t=${CACHE_BUST}"
fi
curl -k -fsSL -H "Cache-Control: no-cache" "$EFFECTIVE_RELEASE_URL" -o "$STAGE/ultraonepanel.tar.gz" 2>/dev/null || curl -k -fsSL -H "Cache-Control: no-cache" "${RELEASE_URL}?t=${CACHE_BUST}" -o "$STAGE/ultraonepanel.tar.gz" 2>/dev/null || wget --no-cache --no-check-certificate -qO "$STAGE/ultraonepanel.tar.gz" "${RELEASE_URL}?t=${CACHE_BUST}"
tar -tzf "$STAGE/ultraonepanel.tar.gz" >/dev/null
tar -xzf "$STAGE/ultraonepanel.tar.gz" -C "$STAGE"

# 3. Replace application files safely (keeping .env, SSL, and data intact)
echo "Deploying latest backend runtime and frontend interfaces..."
rm -rf "$INSTALL_DIR/src" "$INSTALL_DIR/dist" "$INSTALL_DIR/whm-dist" "$INSTALL_DIR/frontend" "$INSTALL_DIR/whm-frontend" "$INSTALL_DIR/templates" "$INSTALL_DIR/migrations"
[ -f "$STAGE/server.bundle.js" ] && cp -f "$STAGE/server.bundle.js" "$INSTALL_DIR/"
[ -f "$STAGE/server.js" ] && cp -f "$STAGE/server.js" "$INSTALL_DIR/"
[ -f "$STAGE/version.json" ] && cp -f "$STAGE/version.json" "$INSTALL_DIR/" || true
[ -d "$STAGE/src" ] && cp -r "$STAGE/src" "$INSTALL_DIR/" || true
[ -d "$STAGE/templates" ] && cp -r "$STAGE/templates" "$INSTALL_DIR/" || true
[ -d "$STAGE/migrations" ] && cp -r "$STAGE/migrations" "$INSTALL_DIR/" || true
cp -r "$STAGE/package.json" "$INSTALL_DIR/"
[ -f "$STAGE/package-lock.json" ] && cp "$STAGE/package-lock.json" "$INSTALL_DIR/"
if [ -d "$STAGE/dist" ]; then
  mkdir -p "$INSTALL_DIR/frontend"
  cp -r "$STAGE/dist" "$INSTALL_DIR/dist"
  cp -r "$STAGE/dist" "$INSTALL_DIR/frontend/dist"
fi
if [ -d "$STAGE/whm-dist" ]; then
  mkdir -p "$INSTALL_DIR/whm-frontend"
  cp -r "$STAGE/whm-dist" "$INSTALL_DIR/whm-dist"
  cp -r "$STAGE/whm-dist" "$INSTALL_DIR/whm-frontend/dist"
fi
sed -i 's|/src/server.js|/server.bundle.js|g' /etc/systemd/system/facezila.service 2>/dev/null || true

# Sync demo panel instance if installed on this host
if [ -d /opt/facezila-demo ]; then
  rm -rf /opt/facezila-demo/src /opt/facezila-demo/dist /opt/facezila-demo/whm-dist /opt/facezila-demo/frontend /opt/facezila-demo/whm-frontend /opt/facezila-demo/templates /opt/facezila-demo/migrations
  [ -f "$STAGE/server.bundle.js" ] && cp -f "$STAGE/server.bundle.js" /opt/facezila-demo/
  [ -f "$STAGE/server.js" ] && cp -f "$STAGE/server.js" /opt/facezila-demo/
  [ -f "$STAGE/version.json" ] && cp -f "$STAGE/version.json" /opt/facezila-demo/ || true
  [ -d "$STAGE/templates" ] && cp -r "$STAGE/templates" /opt/facezila-demo/ || true
  [ -d "$STAGE/migrations" ] && cp -r "$STAGE/migrations" /opt/facezila-demo/ || true
  if [ -d "$STAGE/dist" ]; then
    mkdir -p /opt/facezila-demo/frontend
    cp -r "$STAGE/dist" /opt/facezila-demo/dist
    cp -r "$STAGE/dist" /opt/facezila-demo/frontend/dist
  fi
  if [ -d "$STAGE/whm-dist" ]; then
    mkdir -p /opt/facezila-demo/whm-frontend
    cp -r "$STAGE/whm-dist" /opt/facezila-demo/whm-dist
    cp -r "$STAGE/whm-dist" /opt/facezila-demo/whm-frontend/dist
  fi
fi

# 4. Install or update upanel CLI command utility
if [ -f "$STAGE/installer/upanel" ]; then
  cp -f "$STAGE/installer/upanel" /usr/local/bin/upanel
  chmod +x /usr/local/bin/upanel
  ln -sf /usr/local/bin/upanel /usr/local/bin/facezila
  /usr/local/bin/upanel init >/dev/null 2>&1 || true
fi

# 5. Clean up temporary directory
rm -rf "$STAGE"

# 6. Install any new production npm dependencies & ensure archive extractors exist
cd "$INSTALL_DIR"
npm install --omit=dev --no-audit --no-fund
if ! command -v unzip >/dev/null 2>&1 || ! command -v unrar >/dev/null 2>&1 || ! command -v 7z >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null 2>&1 || true
  DEBIAN_FRONTEND=noninteractive apt-get install -y unzip unrar p7zip-full >/dev/null 2>&1 || true
fi

# 6.2 DDoS Protection fixed nftables helper, limited sudoers, and DB migration
if ! command -v nft >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get install -y nftables >/dev/null 2>&1 || true
fi
mkdir -p /usr/local/ultraonepanel/scripts /etc/ultraonepanel /etc/sudoers.d
if [ -f "$INSTALL_DIR/templates/apply-ddos.sh" ]; then
  cp -f "$INSTALL_DIR/templates/apply-ddos.sh" /usr/local/ultraonepanel/scripts/apply-ddos.sh
  chmod 755 /usr/local/ultraonepanel/scripts/apply-ddos.sh 2>/dev/null || true
fi
cat > /etc/sudoers.d/ultraonepanel-ddos <<'EOF_DDOS_SUDO'
Defaults!/usr/local/ultraonepanel/scripts/apply-ddos.sh !requiretty
ALL ALL=(root) NOPASSWD: /usr/local/ultraonepanel/scripts/apply-ddos.sh
EOF_DDOS_SUDO
chmod 440 /etc/sudoers.d/ultraonepanel-ddos
if command -v mysql >/dev/null 2>&1 && [ -d "$INSTALL_DIR/migrations" ]; then
  DDOS_MYSQL_PWD=""
  if [ -f /www/server/panel/data/default.db ] && command -v sqlite3 >/dev/null 2>&1; then
    DDOS_MYSQL_PWD="$(sqlite3 /www/server/panel/data/default.db 'SELECT mysql_root FROM config LIMIT 1;' 2>/dev/null || true)"
  fi
  for sql_file in "$INSTALL_DIR"/migrations/*.sql; do
    [ -f "$sql_file" ] || continue
    MYSQL_PWD="$DDOS_MYSQL_PWD" mysql -uroot < "$sql_file" >/dev/null 2>&1 || mysql < "$sql_file" >/dev/null 2>&1 || true
  done
fi

# 6.3 Prevent global aaPanel proxy_cache cache_one cross-domain cache poisoning across Apache vhosts
if [ -f /www/server/nginx/conf/proxy.conf ] && grep -qE '^\s*proxy_cache\s+cache_one\s*;' /www/server/nginx/conf/proxy.conf; then
  sed -i -E 's|^(\s*proxy_cache\s+cache_one\s*;)|# \1\nproxy_cache_key "$scheme$host$request_uri";\nproxy_cache off;|' /www/server/nginx/conf/proxy.conf
  rm -rf /www/server/nginx/proxy_cache_dir/* 2>/dev/null || true
  /www/server/nginx/sbin/nginx -t -c /www/server/nginx/conf/nginx.conf >/dev/null 2>&1 && /www/server/nginx/sbin/nginx -s reload -c /www/server/nginx/conf/nginx.conf >/dev/null 2>&1 || true
fi

# 6.5 Ensure Apache backend is ready (127.0.0.1:8080/8443) for .htaccess AllowOverride All on standard servers
if [ ! -d /www/server/apache ]; then
  if [ ! -x /usr/sbin/apache2 ]; then
    DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y apache2 >/dev/null 2>&1 || true
  fi
  if [ -x /usr/sbin/apache2 ]; then
    systemctl unmask apache2 2>/dev/null || true
    if ! grep -q "127.0.0.1:8080" /etc/apache2/ports.conf 2>/dev/null; then
      cat > /etc/apache2/ports.conf <<'EOF_APACHE_PORTS'
# Managed by UltraOnePanel (Nginx handles public 80/443, Apache serves loopback for .htaccess)
Listen 127.0.0.1:8080
<IfModule ssl_module>
    Listen 127.0.0.1:8443
</IfModule>
EOF_APACHE_PORTS
    fi
    cat > /etc/apache2/conf-available/ultraonepanel-override.conf <<'EOF_APACHE_OVR'
<Directory /var/www>
    Options FollowSymLinks
    AllowOverride All
    Require all granted
</Directory>
EOF_APACHE_OVR
    a2dissite 000-default default-ssl >/dev/null 2>&1 || true
    a2enconf ultraonepanel-override >/dev/null 2>&1 || true
    a2enmod rewrite headers expires proxy proxy_fcgi setenvif ssl >/dev/null 2>&1 || true
    systemctl enable --now apache2 2>/dev/null || true
  fi
fi

# 7. Verify and Update Core System Apps (phpMyAdmin, phpPgAdmin, Roundcube Webmail)
echo "Verifying and updating Core System Applications..."
mkdir -p /var/www/database-admin /var/www/roundcube /var/lib/roundcube /etc/nginx/conf.d

# 7.1 Verify phpMyAdmin
if [ ! -f /var/www/database-admin/phpmyadmin/index.php ] && [ ! -f /www/server/phpmyadmin/phpmyadmin/index.php ]; then
  echo "Installing missing phpMyAdmin (5.2.2)..."
  mkdir -p /var/www/database-admin/phpmyadmin
  curl -k -fsSL https://files.phpmyadmin.net/phpMyAdmin/5.2.2/phpMyAdmin-5.2.2-all-languages.tar.gz -o /tmp/pma.tar.gz 2>/dev/null || \
  wget --no-check-certificate -qO /tmp/pma.tar.gz https://files.phpmyadmin.net/phpMyAdmin/5.2.2/phpMyAdmin-5.2.2-all-languages.tar.gz
  tar -xzf /tmp/pma.tar.gz --strip-components=1 -C /var/www/database-admin/phpmyadmin 2>/dev/null || true
  rm -f /tmp/pma.tar.gz
fi

# 7.2 Verify phpPgAdmin
if [ ! -f /var/www/database-admin/phppgadmin/index.php ] && [ ! -f /usr/share/phppgadmin/index.php ]; then
  echo "Installing missing phpPgAdmin..."
  apt-get update -y >/dev/null 2>&1 || true
  apt-get install -y phppgadmin php-pgsql >/dev/null 2>&1 || true
  if [ -d /usr/share/phppgadmin ]; then
    ln -sfn /usr/share/phppgadmin /var/www/database-admin/phppgadmin
  else
    mkdir -p /var/www/database-admin/phppgadmin
    curl -k -fsSL https://github.com/phppgadmin/phppgadmin/archive/refs/tags/REL_7-13-0.tar.gz -o /tmp/ppa.tar.gz 2>/dev/null || \
    wget --no-check-certificate -qO /tmp/ppa.tar.gz https://github.com/phppgadmin/phppgadmin/archive/refs/tags/REL_7-13-0.tar.gz
    tar -xzf /tmp/ppa.tar.gz --strip-components=1 -C /var/www/database-admin/phppgadmin 2>/dev/null || true
    rm -f /tmp/ppa.tar.gz
  fi
fi

# 7.3 Verify Roundcube Webmail
if [ ! -f /var/www/roundcube/public_html/index.php ]; then
  echo "Installing missing Roundcube Webmail (1.7.6)..."
  curl -k -fsSL https://github.com/roundcube/roundcubemail/releases/download/1.7.6/roundcubemail-1.7.6-complete.tar.gz -o /tmp/roundcube.tar.gz 2>/dev/null || \
  wget --no-check-certificate -qO /tmp/roundcube.tar.gz https://github.com/roundcube/roundcubemail/releases/download/1.7.6/roundcubemail-1.7.6-complete.tar.gz
  tar -xzf /tmp/roundcube.tar.gz --strip-components=1 -C /var/www/roundcube 2>/dev/null || true
  rm -f /tmp/roundcube.tar.gz
  if [ -f /var/www/roundcube/SQL/sqlite.initial.sql ] && [ ! -f /var/lib/roundcube/roundcube.db ]; then
    sqlite3 /var/lib/roundcube/roundcube.db < /var/www/roundcube/SQL/sqlite.initial.sql 2>/dev/null || true
  fi
  rm -rf /var/www/roundcube/installer 2>/dev/null || true
fi

# Ensure Roundcube static symlinks inside public_html
if [ -d /var/www/roundcube/public_html ]; then
  ln -sfn ../skins /var/www/roundcube/public_html/skins 2>/dev/null || true
  ln -sfn ../plugins /var/www/roundcube/public_html/plugins 2>/dev/null || true
  ln -sfn ../program /var/www/roundcube/public_html/program 2>/dev/null || true
fi

# Permissions
chown -R www-data:www-data /var/www/roundcube /var/lib/roundcube /var/www/database-admin 2>/dev/null || \
chown -R www:www /var/www/roundcube /var/lib/roundcube /var/www/database-admin 2>/dev/null || true
chmod 770 /var/lib/roundcube 2>/dev/null || true
chmod 660 /var/lib/roundcube/roundcube.db 2>/dev/null || true

# 7.4 Fix Roundcube Nginx document root in webmail.conf to point to /public_html (standard Ubuntu Nginx only)
if [ ! -f /www/server/nginx/sbin/nginx ] && [ -d /etc/nginx/conf.d ]; then
cat > /etc/nginx/conf.d/webmail.conf <<'EOF_WEBMAIL'
server {
    listen 2096 ssl;
    listen [::]:2096 ssl;
    server_name _;

    ssl_certificate /etc/facezila/ssl/panel.crt;
    ssl_certificate_key /etc/facezila/ssl/panel.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;

    root /var/www/roundcube/public_html;
    index index.php index.html;

    client_max_body_size 50M;

    location / {
        try_files $uri $uri/ /index.php?$args;
    }

    location ~ ^(.+\.php)(/.*)?$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass php_fpm_backend;
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        include fastcgi_params;
    }

    location ~ ^/(skins|plugins|program)/ {
        root /var/www/roundcube;
        expires 30d;
        add_header Cache-Control "public, no-transform";
    }

    location ~ ^/(README|INSTALL|LICENSE|CHANGELOG|UPGRADING)$ {
        deny all;
    }
    location ~ ^/(bin|SQL|config|temp|logs)/ {
        deny all;
    }
    location ~ /\. {
        deny all;
    }
}
EOF_WEBMAIL

# Ensure database-admin vhost (port 888) is present
if [ ! -f /etc/nginx/conf.d/database-admin.conf ]; then
  cat > /etc/nginx/conf.d/database-admin.conf <<'EOF_DBA'
server {
    listen 127.0.0.1:888;
    server_name 127.0.0.1 localhost;

    root /var/www/database-admin;
    index index.php index.html;

    client_max_body_size 500M;

    location / {
        try_files $uri $uri/ /index.php?$args;
    }

    location ~ \.php$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass php_fpm_backend;
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        include fastcgi_params;
    }
}
EOF_DBA
fi

# Reload Nginx
if [ -x /www/server/nginx/sbin/nginx ]; then
  /www/server/nginx/sbin/nginx -t -c /www/server/nginx/conf/nginx.conf >/dev/null 2>&1 && (systemctl reload nginx || /etc/init.d/nginx reload) >/dev/null 2>&1 || true
else
  nginx -t >/dev/null 2>&1 && (systemctl reload nginx || systemctl restart nginx) >/dev/null 2>&1 || true
fi
fi

# Run backend ensure-apps verification
node server.bundle.js --ensure-apps >/dev/null 2>&1 || true

# Verify PHP fileinfo extension is enabled across installed PHP versions
if [ -d /www/server/php ]; then
  for pdir in /www/server/php/*/; do
    [ -x "${pdir}bin/php" ] || continue
    pv="$(basename "$pdir")"
    extdir="$("${pdir}bin/php" -r 'echo ini_get("extension_dir");' 2>/dev/null)"
    if [ -n "$extdir" ] && [ -f "${extdir}/fileinfo.so" ]; then
      for ini in "${pdir}etc/php.ini" "${pdir}etc/php-cli.ini"; do
        [ -f "$ini" ] || continue
        if grep -qE '^\s*;\s*extension\s*=\s*fileinfo(\.so)?\s*$' "$ini"; then
          sed -i -E 's/^\s*;\s*extension\s*=\s*fileinfo(\.so)?\s*$/extension = fileinfo/' "$ini"
        elif ! grep -qE '^\s*extension\s*=\s*fileinfo(\.so)?\s*$' "$ini"; then
          printf "\nextension = fileinfo\n" >> "$ini"
        fi
      done
      systemctl restart "php-fpm-${pv}" >/dev/null 2>&1 || /etc/init.d/"php-fpm-${pv}" restart >/dev/null 2>&1 || true
    fi
  done
elif command -v phpenmod >/dev/null 2>&1; then
  for php_vdir in /etc/php/*/; do
    [ -d "$php_vdir" ] || continue
    php_ver="$(basename "$php_vdir")"
    phpenmod -v "$php_ver" fileinfo >/dev/null 2>&1 || true
    systemctl reload "php${php_ver}-fpm" >/dev/null 2>&1 || true
  done
fi

# 8. Restart panel service (clear any stray non-systemd node listeners first so port 2083/2087 never EADDRINUSE)
echo "Restarting UltraOnePanel service..."
trap '' HUP # keep going when this runs in the panel's own terminal
UNIT=/etc/systemd/system/facezila.service
NODE_BIN="$(command -v node)"
if [ ! -f "$UNIT" ]; then
  cat > "$UNIT" <<EOF_UNIT
[Unit]
Description=UltraOnePanel Hosting Control Panel
After=network.target nginx.service mariadb.service postgresql.service

[Service]
Type=simple
User=root
WorkingDirectory=$INSTALL_DIR
ExecStart=$NODE_BIN $INSTALL_DIR/server.bundle.js
Restart=always
RestartSec=3
Environment=NODE_ENV=production

[Install]
WantedBy=multi-user.target
EOF_UNIT
elif ! grep -qE "^ExecStart=.*$INSTALL_DIR/server(\.bundle)?\.js" "$UNIT"; then
  sed -i -E "s|^ExecStart=.*|ExecStart=$NODE_BIN $INSTALL_DIR/server.bundle.js|; s|^WorkingDirectory=.*|WorkingDirectory=$INSTALL_DIR|" "$UNIT"
fi
systemctl daemon-reload 2>/dev/null || true
systemctl enable facezila.service >/dev/null 2>&1 || true
systemctl reset-failed facezila.service 2>/dev/null || true
# On start the new backend replaces any old panel process that still holds its ports.
systemctl restart facezila.service 2>/dev/null || true
systemctl is-active --quiet facezila-demo.service 2>/dev/null && systemctl restart facezila-demo.service 2>/dev/null || true

WANT_BUILD="$(grep -oE '"build": *"[^"]+"' "$INSTALL_DIR/version.json" | cut -d'"' -f4 || true)"
RUNNING_OK=0
for _ in $(seq 1 20); do
  sleep 2
  HEALTH="$(curl -sk -m 3 https://127.0.0.1:2083/health || curl -s -m 3 http://127.0.0.1:2083/health || true)"
  if [ -n "$WANT_BUILD" ] && [[ "$HEALTH" == *"\"build\":\"$WANT_BUILD\""* ]]; then RUNNING_OK=1; break; fi
done

if [ "$RUNNING_OK" -eq 1 ]; then
  echo -e "${GREEN}${BOLD}✓ UltraOnePanel successfully upgraded to the latest version!${NC}"
  echo ""
  /usr/local/bin/upanel info 2>/dev/null || true
else
  echo -e "${RED}[ERROR] The new version is installed, but port 2083 is not served by it. Details:${NC}"
  echo "Health: ${HEALTH:-no answer}"
  ss -ltnp 2>/dev/null | grep -E ':(2083|2087) ' || true
  for pid in $(ss -ltnp 2>/dev/null | grep -E ':(2083|2087) ' | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u); do
    ps -o pid,ppid,lstart,args -p "$pid" || true
    cat "/proc/$pid/cgroup" 2>/dev/null || true
  done
  journalctl -u facezila.service -n 25 --no-pager
fi
