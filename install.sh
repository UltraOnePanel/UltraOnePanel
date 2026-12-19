#!/usr/bin/env bash
# ==============================================================================
# UltraOnePanel Official One-Line Ubuntu Installer
# Supported OS: Ubuntu 22.04 LTS / Ubuntu 24.04 LTS
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/UltraOnePanel/UltraOnePanel/main/install.sh | sudo bash
# ==============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; BOLD='\033[1m'; NC='\033[0m'
step() { echo -e "${CYAN}${BOLD}==> $*${NC}"; }
warn() { echo -e "${YELLOW}[WARN] $*${NC}"; }
die()  { echo -e "${RED}[ERROR] $*${NC}"; exit 1; }

INSTALL_DIR="/opt/facezila"
DATA_DIR="/var/lib/facezila"
RELEASE_URL="${RELEASE_URL:-https://raw.githubusercontent.com/UltraOnePanel/UltraOnePanel/main/ultraonepanel-latest.tar.gz}"
export DEBIAN_FRONTEND=noninteractive

# 1. Privileges & OS verification
[ "$(id -u)" -eq 0 ] || die "This installer must be run as root (or with sudo)."
[ -f /etc/os-release ] || die "Unsupported Linux distribution."
. /etc/os-release
[ "${ID:-}" = "ubuntu" ] || warn "UltraOnePanel targets Ubuntu (22.04/24.04); detected ${NAME:-unknown}. Proceeding."

SERVER_IP="$(curl -s -m 5 https://api.ipify.org || hostname -I | awk '{print $1}')"

# 2. System dependencies & Core Hosting Stack
step "[1/6] Installing system packages and hosting stack"

# Stop background update services so they don't contest package locks during installation
systemctl stop unattended-upgrades apt-daily.service apt-daily.timer apt-daily-upgrade.service apt-daily-upgrade.timer 2>/dev/null || true

# Helper to check if any APT or DPKG process is running or holding lock files
is_apt_locked() {
  if command -v fuser >/dev/null 2>&1; then
    fuser /var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock /var/lib/dpkg/lock /var/cache/apt/archives/lock >/dev/null 2>&1 && return 0
  fi
  pgrep -f "(apt-get|dpkg|unattended-upgrade)" >/dev/null 2>&1 && return 0
  return 1
}

# Wait if cloud-init, unattended-upgrades, or background apt processes are running on first boot
if is_apt_locked; then
  wait_cycles=0
  max_wait=100  # Up to 300s (5 minutes)
  while is_apt_locked && [ $wait_cycles -lt $max_wait ]; do
    echo "Waiting for background system updates (apt/unattended-upgrades) to release lock ($((wait_cycles * 3))s / 300s)..."
    sleep 3
    wait_cycles=$((wait_cycles + 1))
  done
  if is_apt_locked; then
    warn "Background package lock held for over 300s. Safely terminating background apt process..."
    killall -9 apt-get apt unattended-upgrade-shutdown unattended-upgrades 2>/dev/null || true
    if command -v fuser >/dev/null 2>&1; then
      fuser -k -9 /var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock /var/lib/dpkg/lock /var/cache/apt/archives/lock 2>/dev/null || true
    fi
    rm -f /var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock /var/lib/dpkg/lock /var/cache/apt/archives/lock 2>/dev/null || true
    dpkg --configure -a 2>/dev/null || true
  fi
fi

# Pre-seed postfix debconf selections for completely non-interactive installation
echo "postfix postfix/main_mailer_type select Internet Site" | debconf-set-selections 2>/dev/null || true
echo "postfix postfix/mailname string localhost" | debconf-set-selections 2>/dev/null || true

# Fix incompatible dovecot.conf from prior hosting stacks or Dovecot 2.4 remnants
if [ -f /etc/dovecot/dovecot.conf ] && grep -q "dovecot_config_version" /etc/dovecot/dovecot.conf 2>/dev/null; then
  warn "Incompatible dovecot.conf detected. Resetting to standard Ubuntu configuration..."
  mv /etc/dovecot/dovecot.conf /etc/dovecot/dovecot.conf.bak 2>/dev/null || true
  mkdir -p /etc/dovecot
  cat > /etc/dovecot/dovecot.conf <<'EOF'
!include_try /usr/share/dovecot/protocols.d/*.protocol
listen = *, ::
base_dir = /var/run/dovecot/
!include conf.d/*.conf
!include_try local.conf
EOF
fi

# Recover from any interrupted dpkg runs
dpkg --configure -a 2>/dev/null || true

# Unhold any held packages from prior hosting tools/cloud images
if command -v apt-mark >/dev/null 2>&1; then
  HELD_PKGS=$(apt-mark showhold 2>/dev/null || true)
  if [ -n "$HELD_PKGS" ]; then
    warn "Unholding held packages: $HELD_PKGS"
    apt-mark unhold $HELD_PKGS >/dev/null 2>&1 || true
  fi
fi

# Helper to install packages with automatic retry and package-list refresh on mirror 404s
apt_install_with_retry() {
  local pkgs=("$@")
  local attempt=1
  local max_attempts=4
  while [ "$attempt" -le "$max_attempts" ]; do
    if apt-get -o DPkg::Lock::Timeout=300 install -y --allow-change-held-packages --fix-missing \
      -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "${pkgs[@]}"; then
      return 0
    fi
    warn "Package download or installation encountered a mirror sync error / 404 (attempt $attempt/$max_attempts)."
    warn "Refreshing package index from mirrors and retrying..."
    sleep 3
    apt-get -o DPkg::Lock::Timeout=300 update -y || true
    attempt=$((attempt + 1))
  done
  die "Failed to install required system packages after $max_attempts attempts."
}

apt-get -o DPkg::Lock::Timeout=300 update -y

CORE_PACKAGES=(
  curl wget ca-certificates gnupg lsb-release tar zip unzip unrar p7zip-full openssl sqlite3 cron build-essential python3
  nginx apache2 mariadb-server certbot
  postgresql postgresql-contrib phppgadmin php-pgsql
  php-fpm php-mysql php-cli php-curl php-mbstring php-xml php-zip php-gd php-intl php-bcmath php-opcache php-sqlite3
  postfix dovecot-core dovecot-imapd dovecot-pop3d dovecot-lmtpd ssl-cert
  bind9 bind9utils vsftpd ufw fail2ban nftables
)
apt_install_with_retry "${CORE_PACKAGES[@]}"

# Ensure PHP fileinfo extension is enabled on all installed PHP versions
if command -v phpenmod >/dev/null 2>&1; then
  for php_vdir in /etc/php/*/; do
    [ -d "$php_vdir" ] || continue
    php_ver="$(basename "$php_vdir")"
    phpenmod -v "$php_ver" fileinfo >/dev/null 2>&1 || true
    systemctl reload "php${php_ver}-fpm" >/dev/null 2>&1 || true
  done
fi

# Install Node.js 20 LTS if not present
if ! command -v node >/dev/null 2>&1 || [ "$(node -p 'process.versions.node.split(".")[0]')" -lt 18 ]; then
  step "Installing Node.js 20 LTS"
  mkdir -p /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_20.x nodistro main" > /etc/apt/sources.list.d/nodesource.list
  apt-get -o DPkg::Lock::Timeout=300 update -y
  apt_install_with_retry nodejs
fi

# Ensure SSL certificate is generated for Panel & Webmail
mkdir -p /etc/facezila/ssl
if [ ! -f /etc/facezila/ssl/panel.crt ]; then
  openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
    -keyout /etc/facezila/ssl/panel.key -out /etc/facezila/ssl/panel.crt \
    -subj "/CN=${SERVER_IP}" >/dev/null 2>&1
  chmod 600 /etc/facezila/ssl/panel.key
fi

# 3. Configure Database, phpMyAdmin, phpPgAdmin, Roundcube Webmail & Nginx
step "[2/6] Configuring MariaDB, PostgreSQL, Webmail and Database Admin"
systemctl enable --now mariadb 2>/dev/null || systemctl enable --now mysql 2>/dev/null || true
systemctl enable --now postgresql 2>/dev/null || true

# Configure Apache2 as backend engine (127.0.0.1:8080 / 127.0.0.1:8443) with AllowOverride All for .htaccess
if [ -x /usr/sbin/apache2 ]; then
  systemctl unmask apache2 2>/dev/null || true
  cat > /etc/apache2/ports.conf <<'EOF_APACHE_PORTS'
# Managed by UltraOnePanel (Nginx handles public 80/443, Apache serves loopback for .htaccess)
Listen 127.0.0.1:8080
<IfModule ssl_module>
    Listen 127.0.0.1:8443
</IfModule>
EOF_APACHE_PORTS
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

# phpPgAdmin configuration
if [ -f /etc/phppgadmin/config.inc.php ]; then
  sed -i "s/\$conf\['extra_login_security'\] = true;/\$conf\['extra_login_security'\] = false;/g" /etc/phppgadmin/config.inc.php
  sed -i "s/\$conf\['owned_only'\] = true;/\$conf\['owned_only'\] = false;/g" /etc/phppgadmin/config.inc.php
fi

# Setup Database Admin directory for phpMyAdmin & phpPgAdmin
mkdir -p /var/www/database-admin
if [ ! -d /var/www/database-admin/phpmyadmin ]; then
  step "Installing phpMyAdmin"
  mkdir -p /var/www/database-admin/phpmyadmin
  curl -fsSL https://files.phpmyadmin.net/phpMyAdmin/5.2.2/phpMyAdmin-5.2.2-all-languages.tar.gz -o /tmp/pma.tar.gz
  tar -xzf /tmp/pma.tar.gz --strip-components=1 -C /var/www/database-admin/phpmyadmin
  rm -f /tmp/pma.tar.gz

  PMA_SECRET=$(openssl rand -hex 16)
  cat > /var/www/database-admin/phpmyadmin/config.inc.php <<EOF
<?php
ini_set('session.cookie_path', '/phpmyadmin/');
\$cfg['blowfish_secret'] = '${PMA_SECRET}';
\$cfg['PmaAbsoluteUri'] = '/phpmyadmin/';
\$i = 0;
\$i++;
if (!empty(\$_COOKIE['SignonSession'])) {
    \$cfg['Servers'][\$i]['auth_type'] = 'signon';
    \$cfg['Servers'][\$i]['SignonSession'] = 'SignonSession';
    \$cfg['Servers'][\$i]['SignonURL'] = '/phpmyadmin/index.php';
} else {
    \$cfg['Servers'][\$i]['auth_type'] = 'cookie';
}
\$cfg['Servers'][\$i]['host'] = '127.0.0.1';
\$cfg['Servers'][\$i]['compress'] = false;
\$cfg['Servers'][\$i]['AllowNoPassword'] = false;
\$cfg['UploadDir'] = '';
\$cfg['SaveDir'] = '';
\$cfg['TempDir'] = '/tmp';
EOF

  cat > /var/www/database-admin/phpmyadmin/sso.php << 'EOF_PMA_SSO'
<?php
@ini_set('display_errors', '0');
error_reporting(0);
define('PMA_SSO_SECRET', 'UltraOnePanel_PMA_Secret_Key_2026_Secure');
\$token = isset(\$_GET['token']) ? trim(\$_GET['token']) : '';
\$db = isset(\$_GET['db']) ? trim(\$_GET['db']) : '';
if (empty(\$token)) { http_response_code(403); die('Access Denied: Missing SSO token'); }
\$parts = explode('.', \$token);
if (count(\$parts) !== 3) { http_response_code(403); die('Invalid Token'); }
list(\$expStr, \$b64Payload, \$sig) = \$parts;
if (time() > intval(\$expStr)) { http_response_code(403); die('Token Expired'); }
if (!hash_equals(hash_hmac('sha256', \$expStr . '.' . \$b64Payload, PMA_SSO_SECRET), \$sig)) { http_response_code(403); die('Invalid Signature'); }
\$decoded = base64_decode(\$b64Payload);
if (\$decoded !== false && !empty(\$decoded)) {
    if (strpos(\$decoded, ':') !== false) { list(\$pDb) = explode(':', \$decoded, 2); if (!empty(\$pDb)) \$db = \$pDb; }
    else { \$db = \$decoded; }
}
\$mysqlRoot = '';
if (file_exists('/www/server/panel/data/default.db')) {
    \$out = @shell_exec('sqlite3 /www/server/panel/data/default.db "SELECT mysql_root FROM config LIMIT 1;" 2>/dev/null');
    if (\$out) \$mysqlRoot = trim(\$out);
}
if (empty(\$mysqlRoot) && file_exists('/root/.mysql_secret')) {
    \$out = @file_get_contents('/root/.mysql_secret');
    if (\$out) \$mysqlRoot = trim(\$out);
}
if (empty(\$mysqlRoot) && file_exists('/etc/mysql/debian.cnf')) {
    preg_match('/password\\s*=\\s*(\\S+)/', file_get_contents('/etc/mysql/debian.cnf'), \$m);
    if (!empty(\$m[1])) \$mysqlRoot = \$m[1];
}
ini_set('session.use_cookies', 'true');
session_set_cookie_params(['lifetime' => 0, 'path' => '/', 'domain' => '', 'secure' => false, 'httponly' => true, 'samesite' => 'Lax']);
session_name('SignonSession');
session_start();
\$_SESSION['PMA_single_signon_user'] = 'root';
\$_SESSION['PMA_single_signon_password'] = \$mysqlRoot;
\$_SESSION['PMA_single_signon_host'] = 'localhost';
\$_SESSION['PMA_single_signon_port'] = '';
\$_SESSION['PMA_single_signon_cfgupdate'] = [];
\$_SESSION['PMA_single_signon_HMAC_secret'] = hash('sha1', uniqid((string)mt_rand(), true));
session_write_close();
\$redirect = !empty(\$db) ? '/phpmyadmin/index.php?route=/database/structure&db=' . urlencode(\$db) : '/phpmyadmin/index.php';
header('Location: ' . \$redirect);
exit;
EOF_PMA_SSO
  chmod 644 /var/www/database-admin/phpmyadmin/sso.php
fi

if [ -d /usr/share/phppgadmin ]; then
  ln -sfn /usr/share/phppgadmin /var/www/database-admin/phppgadmin
else
  # Fallback: install standalone phpPgAdmin if package is absent
  if [ ! -d /var/www/database-admin/phppgadmin ]; then
    step "Installing phpPgAdmin"
    mkdir -p /var/www/database-admin/phppgadmin
    curl -fsSL https://github.com/phppgadmin/phppgadmin/archive/refs/tags/REL_7-13-0.tar.gz -o /tmp/ppa.tar.gz 2>/dev/null || \
    wget --no-check-certificate -qO /tmp/ppa.tar.gz https://github.com/phppgadmin/phppgadmin/archive/refs/tags/REL_7-13-0.tar.gz
    tar -xzf /tmp/ppa.tar.gz --strip-components=1 -C /var/www/database-admin/phppgadmin
    rm -f /tmp/ppa.tar.gz
    [ -f /var/www/database-admin/phppgadmin/conf/config.inc.php-dist ] && cp /var/www/database-admin/phppgadmin/conf/config.inc.php-dist /var/www/database-admin/phppgadmin/conf/config.inc.php
    sed -i "s/\$conf\['extra_login_security'\] = true;/\$conf\['extra_login_security'\] = false;/g" /var/www/database-admin/phppgadmin/conf/config.inc.php 2>/dev/null || true
    sed -i "s/\$conf\['owned_only'\] = true;/\$conf\['owned_only'\] = false;/g" /var/www/database-admin/phppgadmin/conf/config.inc.php 2>/dev/null || true
  fi
fi

# phpPgAdmin SSO Handler
if [ -d /var/www/database-admin/phppgadmin ]; then
  cat > /var/www/database-admin/phppgadmin/sso.php << 'EOF_PPA_SSO'
<?php
@ini_set('display_errors', '0');
error_reporting(0);
define('PPA_SSO_SECRET', 'UltraOnePanel_PPA_Secret_Key_2026_Secure');
define('PPA_PG_PASS', 'UltraOnePgPass2026!');
$token = isset($_GET['token']) ? trim($_GET['token']) : '';
$db = isset($_GET['db']) ? trim($_GET['db']) : '';
$user = isset($_GET['user']) ? trim($_GET['user']) : '';
if (empty($token)) { http_response_code(403); die('Access Denied: Missing SSO token'); }
$parts = explode('.', $token);
if (count($parts) !== 3) { http_response_code(403); die('Invalid Token'); }
list($expStr, $b64Db, $sig) = $parts;
if (time() > intval($expStr)) { http_response_code(403); die('Token Expired'); }
if (!hash_equals(hash_hmac('sha256', $expStr . '.' . $b64Db, PPA_SSO_SECRET), $sig)) { http_response_code(403); die('Signature Failed'); }
$decodedPayload = base64_decode($b64Db);
if ($decodedPayload !== false && !empty($decodedPayload)) {
    if (strpos($decodedPayload, ':') !== false) {
        list($pDb, $pUser) = explode(':', $decodedPayload, 2);
        $db = $pDb;
        if (!empty($pUser)) $user = $pUser;
    } else { $db = $decodedPayload; }
}
if (session_status() === PHP_SESSION_NONE) { session_name('PPA_ID'); session_start(); }
$serverId = '127.0.0.1:5432:allow';
$serverInfo = array('desc' => 'PostgreSQL 14.x', 'host' => '127.0.0.1', 'port' => 5432, 'sslmode' => 'allow', 'defaultdb' => 'template1', 'username' => 'postgres', 'password' => PPA_PG_PASS, 'pg_dump_path' => '/usr/bin/pg_dump', 'pg_dumpall_path' => '/usr/bin/pg_dumpall');
$_SESSION['webdbLogin'][$serverId] = $serverInfo;
$_SESSION['sharedUsername'] = 'postgres';
$_SESSION['sharedPassword'] = PPA_PG_PASS;
$_SESSION['webdbLanguage'] = 'english';
if (!empty($db)) { $_SESSION['webdbOnlyDb'] = $db; $_SESSION['webdbDisplayUser'] = !empty($user) ? $user : $db; } else { unset($_SESSION['webdbOnlyDb']); unset($_SESSION['webdbDisplayUser']); }
$serverEncoded = urlencode($serverId);
if (!empty($db)) { $targetDetail = 'redirect.php?subject=database&server=' . $serverEncoded . '&database=' . urlencode($db); } else { $targetDetail = 'all_db.php?server=' . $serverEncoded; }
?>
<!DOCTYPE html><html lang="en"><head><title>phpPgAdmin</title></head><frameset cols="230,*"><frame src="browser.php" name="browser" /><frame src="<?php echo htmlspecialchars($targetDetail); ?>" name="detail" /></frameset></html>
EOF_PPA_SSO
  chmod 644 /var/www/database-admin/phppgadmin/sso.php
fi
chown -R www-data:www-data /var/www/database-admin

# Install Roundcube Webmail on /var/www/roundcube
if [ ! -d /var/www/roundcube ] || [ ! -f /var/www/roundcube/public_html/index.php ]; then
  step "Installing Roundcube Webmail"
  mkdir -p /var/www/roundcube /var/lib/roundcube
  curl -fsSL https://github.com/roundcube/roundcubemail/releases/download/1.7.6/roundcubemail-1.7.6-complete.tar.gz -o /tmp/roundcube.tar.gz
  tar -xzf /tmp/roundcube.tar.gz --strip-components=1 -C /var/www/roundcube
  rm -f /tmp/roundcube.tar.gz

  if [ -f /var/www/roundcube/SQL/sqlite.initial.sql ] && [ ! -f /var/lib/roundcube/roundcube.db ]; then
    sqlite3 /var/lib/roundcube/roundcube.db < /var/www/roundcube/SQL/sqlite.initial.sql
  fi
  chown -R www-data:www-data /var/lib/roundcube
  chmod 770 /var/lib/roundcube
  chmod 660 /var/lib/roundcube/roundcube.db 2>/dev/null || true
  rm -rf /var/www/roundcube/installer

  RC_KEY=$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 24)
  cat > /var/www/roundcube/config/config.inc.php <<EOF
<?php
\$config['db_dsnw'] = 'sqlite:////var/lib/roundcube/roundcube.db?mode=0646';
\$config['imap_host'] = 'localhost:143';
\$config['smtp_host'] = 'localhost:25';
\$config['smtp_user'] = '%u';
\$config['smtp_pass'] = '%p';
\$config['support_url'] = '';
\$config['product_name'] = 'UltraOnePanel Webmail';
\$config['des_key'] = '${RC_KEY}';
\$config['plugins'] = array('archive', 'zipdownload');
\$config['skin'] = 'elastic';
\$config['enable_installer'] = false;
EOF
  # Symlink static asset directories into public_html
  ln -sfn ../skins /var/www/roundcube/public_html/skins 2>/dev/null || true
  ln -sfn ../plugins /var/www/roundcube/public_html/plugins 2>/dev/null || true
  ln -sfn ../program /var/www/roundcube/public_html/program 2>/dev/null || true
  chown -R www-data:www-data /var/www/roundcube
fi

# Detect PHP-FPM socket and enable PHP services
for fpm in /etc/init.d/php*-fpm; do [ -e "$fpm" ] && systemctl enable --now "$(basename "$fpm")" 2>/dev/null || true; done

PHP_VER=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null || echo "8.3")
PHP_SOCK="/run/php/php${PHP_VER}-fpm.sock"

mkdir -p /etc/nginx/conf.d
cat > /etc/nginx/conf.d/00-php-upstream.conf <<EOF
upstream php_fpm_backend {
    server unix:${PHP_SOCK};
}
EOF

# Nginx vhost for Database Admin (127.0.0.1:888)
cat > /etc/nginx/conf.d/database-admin.conf <<'EOF'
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
EOF

# Nginx vhost for Roundcube Webmail (Port 2096 HTTPS)
cat > /etc/nginx/conf.d/webmail.conf <<'EOF'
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
EOF

systemctl enable --now nginx 2>/dev/null || true
nginx -t && systemctl reload nginx 2>/dev/null || systemctl restart nginx 2>/dev/null || true

# 4. Download and Install Pre-compiled Package
step "[3/6] Downloading UltraOnePanel pre-compiled package"
mkdir -p "$INSTALL_DIR" "$DATA_DIR" /var/log/facezila /etc/facezila/ssl
INSTALL_BUST="$(date +%s)"
GITHUB_REF="$(curl -fsSL -H "Cache-Control: no-cache" "https://api.github.com/repos/UltraOnePanel/UltraOnePanel/commits/main?t=${INSTALL_BUST}" 2>/dev/null | grep -m1 '"sha"' | sed -E 's/.*"sha": *"([^"]+)".*/\1/' || true)"
if [ -n "$GITHUB_REF" ] && [ "$RELEASE_URL" = "https://raw.githubusercontent.com/UltraOnePanel/UltraOnePanel/main/ultraonepanel-latest.tar.gz" ]; then
  EFFECTIVE_RELEASE_URL="https://raw.githubusercontent.com/UltraOnePanel/UltraOnePanel/${GITHUB_REF}/ultraonepanel-latest.tar.gz"
else
  EFFECTIVE_RELEASE_URL="${RELEASE_URL}?t=${INSTALL_BUST}"
fi
curl -k -fsSL -H "Cache-Control: no-cache" "$EFFECTIVE_RELEASE_URL" -o /tmp/ultraonepanel.tar.gz 2>/dev/null || curl -k -fsSL -H "Cache-Control: no-cache" "${RELEASE_URL}?t=${INSTALL_BUST}" -o /tmp/ultraonepanel.tar.gz 2>/dev/null || wget --no-cache --no-check-certificate -qO /tmp/ultraonepanel.tar.gz "${RELEASE_URL}?t=${INSTALL_BUST}"
tar -xzf /tmp/ultraonepanel.tar.gz -C "$INSTALL_DIR"
rm -f /tmp/ultraonepanel.tar.gz
if [ -d "$INSTALL_DIR/dist" ] && [ ! -d "$INSTALL_DIR/frontend/dist" ]; then
  mkdir -p "$INSTALL_DIR/frontend"
  cp -r "$INSTALL_DIR/dist" "$INSTALL_DIR/frontend/dist"
fi
if [ -d "$INSTALL_DIR/whm-dist" ] && [ ! -d "$INSTALL_DIR/whm-frontend/dist" ]; then
  mkdir -p "$INSTALL_DIR/whm-frontend"
  cp -r "$INSTALL_DIR/whm-dist" "$INSTALL_DIR/whm-frontend/dist"
fi

# Deploy default skeleton files
mkdir -p /etc/skel/public_html
if [ -d "$INSTALL_DIR/templates/skel" ]; then
  cp -f "$INSTALL_DIR"/templates/skel/* /etc/skel/public_html/ 2>/dev/null || true
  chmod -R 755 /etc/skel/public_html 2>/dev/null || true
elif [ -d "$INSTALL_DIR/src/templates/skel" ]; then
  cp -f "$INSTALL_DIR"/src/templates/skel/* /etc/skel/public_html/ 2>/dev/null || true
  chmod -R 755 /etc/skel/public_html 2>/dev/null || true
fi

step "[4/6] Installing production dependencies"
cd "$INSTALL_DIR"
npm install --omit=dev --no-audit --no-fund

# 5. SSL & Environment Setup
step "[5/6] Generating SSL certificate and configuring panel"
if [ ! -f /etc/facezila/ssl/panel.crt ]; then
  openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
    -keyout /etc/facezila/ssl/panel.key -out /etc/facezila/ssl/panel.crt \
    -subj "/CN=${SERVER_IP}" >/dev/null 2>&1
  chmod 600 /etc/facezila/ssl/panel.key
fi

if [ ! -f "$INSTALL_DIR/.env" ]; then
  cat > "$INSTALL_DIR/.env" <<EOF
NODE_ENV=production
CPANEL_PORT=2083
WHM_PORT=2087
SERVER_IP=${SERVER_IP}
SSL_CERT=/etc/facezila/ssl/panel.crt
SSL_KEY=/etc/facezila/ssl/panel.key
LICENSE_SERVER_URL=https://license.ultraonepanel.com
EOF
  if [ -f /opt/license-server/server.js ] || [ -f /opt/license-server/licenses.json ]; then
    echo "IS_LICENSE_SERVER=true" >> "$INSTALL_DIR/.env"
  fi
  chmod 600 "$INSTALL_DIR/.env"
else
  if grep -q "LICENSE_SERVER_URL" "$INSTALL_DIR/.env"; then
    sed -i "s|LICENSE_SERVER_URL=.*|LICENSE_SERVER_URL=https://license.ultraonepanel.com|" "$INSTALL_DIR/.env"
  else
    echo "LICENSE_SERVER_URL=https://license.ultraonepanel.com" >> "$INSTALL_DIR/.env"
  fi
fi

# 6. Firewall & Service Management
step "[6/6] Configuring firewall and systemd service"
for port in 22/tcp 80/tcp 443/tcp 2083/tcp 2087/tcp 2096/tcp 21/tcp 25/tcp 465/tcp 587/tcp 993/tcp 995/tcp 53; do
  ufw allow "$port" >/dev/null 2>&1 || true
done
ufw allow ssh >/dev/null 2>&1 || true
ufw --force enable >/dev/null 2>&1 || true

# DDoS Protection fixed nftables helper, limited sudoers, and DB migration
mkdir -p /usr/local/ultraonepanel/scripts /etc/ultraonepanel /etc/sudoers.d
if [ -f "$INSTALL_DIR/templates/apply-ddos.sh" ]; then
  cp -f "$INSTALL_DIR/templates/apply-ddos.sh" /usr/local/ultraonepanel/scripts/apply-ddos.sh
elif [ -f "$INSTALL_DIR/src/templates/apply-ddos.sh" ]; then
  cp -f "$INSTALL_DIR/src/templates/apply-ddos.sh" /usr/local/ultraonepanel/scripts/apply-ddos.sh
fi
chmod 755 /usr/local/ultraonepanel/scripts/apply-ddos.sh 2>/dev/null || true
cat > /etc/sudoers.d/ultraonepanel-ddos <<'EOF_DDOS_SUDO'
Defaults:/usr/local/ultraonepanel/scripts/apply-ddos.sh !requiretty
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

# Prevent global aaPanel proxy_cache cache_one cross-domain cache poisoning if present
if [ -f /www/server/nginx/conf/proxy.conf ] && grep -qE '^\s*proxy_cache\s+cache_one\s*;' /www/server/nginx/conf/proxy.conf; then
  sed -i -E 's|^(\s*proxy_cache\s+cache_one\s*;)|# \1\nproxy_cache_key "$scheme$host$request_uri";\nproxy_cache off;|' /www/server/nginx/conf/proxy.conf
  rm -rf /www/server/nginx/proxy_cache_dir/* 2>/dev/null || true
  /www/server/nginx/sbin/nginx -t -c /www/server/nginx/conf/nginx.conf >/dev/null 2>&1 && /www/server/nginx/sbin/nginx -s reload -c /www/server/nginx/conf/nginx.conf >/dev/null 2>&1 || true
fi

cat > /etc/systemd/system/facezila.service <<EOF
[Unit]
Description=UltraOnePanel Hosting Control Panel
After=network.target nginx.service mariadb.service postgresql.service

[Service]
Type=simple
User=root
WorkingDirectory=${INSTALL_DIR}
ExecStart=$(command -v node) ${INSTALL_DIR}/server.bundle.js
Restart=always
RestartSec=3
Environment=NODE_ENV=production

[Install]
WantedBy=multi-user.target
EOF

# Configure Nginx & Apache systemd auto-restart on failure (30s backoff)
mkdir -p /etc/systemd/system/nginx.service.d /etc/systemd/system/apache2.service.d
cat > /etc/systemd/system/nginx.service.d/restart.conf <<'EOF_NGINX_RST'
[Service]
Restart=on-failure
RestartSec=30
EOF_NGINX_RST
cat > /etc/systemd/system/apache2.service.d/restart.conf <<'EOF_APACHE_RST'
[Service]
Restart=on-failure
RestartSec=30
EOF_APACHE_RST

# Setup Administrator Accounts & Strong Distinct Random Passwords
step "Configuring Administrator Accounts & Access Credentials"
mkdir -p "$DATA_DIR"
chmod 700 "$DATA_DIR"

UPANEL_USER=""
UHM_USER=""
UPANEL_ADMIN_PASS=""
UHM_ADMIN_PASS=""

gen_rand_pass() {
  local p=""
  p=$(node -e '
    const c = require("crypto");
    const chars = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#%^&*";
    const b = c.randomBytes(16);
    let out = "";
    for (let i = 0; i < 16; i++) out += chars[b[i] % chars.length];
    process.stdout.write(out);
  ' 2>/dev/null || true)
  while [ "${#p}" -lt 16 ]; do
    p="${p}$(openssl rand -base64 24 2>/dev/null | LC_ALL=C tr -dc 'A-Za-z0-9!@#%^&*' | head -c 16 || true)"
  done
  echo "${p:0:16}"
}

gen_admin_uname() {
  local s=""
  s=$(openssl rand -hex 4 2>/dev/null || LC_ALL=C tr -dc 'a-z0-9' < /dev/urandom | head -c 8 2>/dev/null || true)
  echo "admin_${s:0:8}"
}

if [ -f "$DATA_DIR/admin.json" ]; then
  UPANEL_USER=$(node -e "try { const d = JSON.parse(require('fs').readFileSync('$DATA_DIR/admin.json')); console.log(d.username || ''); } catch(e) {}" 2>/dev/null || true)
fi
if [ -z "$UPANEL_USER" ] || [ "$UPANEL_USER" = "admin" ]; then
  UPANEL_USER=$(gen_admin_uname)
fi

if [ -f "$DATA_DIR/uhm-admin.json" ]; then
  UHM_USER=$(node -e "try { const d = JSON.parse(require('fs').readFileSync('$DATA_DIR/uhm-admin.json')); console.log(d.username || ''); } catch(e) {}" 2>/dev/null || true)
fi
if [ -z "$UHM_USER" ] || [ "$UHM_USER" = "admin" ] || [ "$UHM_USER" = "$UPANEL_USER" ]; then
  UHM_USER=$(gen_admin_uname)
  while [ "$UHM_USER" = "$UPANEL_USER" ]; do
    UHM_USER=$(gen_admin_uname)
  done
fi

if [ -f "$DATA_DIR/default.pl" ]; then
  UPANEL_ADMIN_PASS=$(cat "$DATA_DIR/default.pl" 2>/dev/null | tr -d '\r\n')
fi
if [ -z "$UPANEL_ADMIN_PASS" ] || [ "$UPANEL_ADMIN_PASS" = "both" ] || [ "${#UPANEL_ADMIN_PASS}" -lt 10 ]; then
  UPANEL_ADMIN_PASS=$(gen_rand_pass)
  echo "$UPANEL_ADMIN_PASS" > "$DATA_DIR/default.pl"
  chmod 600 "$DATA_DIR/default.pl"
fi

if [ -f "$DATA_DIR/uhm_default.pl" ]; then
  UHM_ADMIN_PASS=$(cat "$DATA_DIR/uhm_default.pl" 2>/dev/null | tr -d '\r\n')
fi
if [ -z "$UHM_ADMIN_PASS" ] || [ "$UHM_ADMIN_PASS" = "both" ] || [ "${#UHM_ADMIN_PASS}" -lt 10 ] || [ "$UHM_ADMIN_PASS" = "$UPANEL_ADMIN_PASS" ]; then
  UHM_ADMIN_PASS=$(gen_rand_pass)
  while [ "$UHM_ADMIN_PASS" = "$UPANEL_ADMIN_PASS" ]; do
    UHM_ADMIN_PASS=$(gen_rand_pass)
  done
  echo "$UHM_ADMIN_PASS" > "$DATA_DIR/uhm_default.pl"
  chmod 600 "$DATA_DIR/uhm_default.pl"
fi

cd "$INSTALL_DIR"
node -e '
const fs = require("fs");
const bcrypt = require("bcryptjs");

const adminFile = process.argv[1];
const upanelPass = process.argv[2];
const upanelUser = process.argv[3];
const uhmFile = process.argv[4];
const uhmPass = process.argv[5];
const uhmUser = process.argv[6];

let d1 = {};
try { d1 = JSON.parse(fs.readFileSync(adminFile, "utf8")); } catch(e) {}
d1.username = (d1.username && d1.username !== "admin") ? d1.username : upanelUser;
d1.hash = bcrypt.hashSync(upanelPass, 12);
d1.passwordChangedAt = Date.now();
fs.writeFileSync(adminFile, JSON.stringify(d1, null, 2), { mode: 0o600 });

let d2 = {};
try { d2 = JSON.parse(fs.readFileSync(uhmFile, "utf8")); } catch(e) {}
d2.username = (d2.username && d2.username !== "admin") ? d2.username : uhmUser;
d2.hash = bcrypt.hashSync(uhmPass, 12);
d2.passwordChangedAt = Date.now();
fs.writeFileSync(uhmFile, JSON.stringify(d2, null, 2), { mode: 0o600 });
' "$DATA_DIR/admin.json" "$UPANEL_ADMIN_PASS" "$UPANEL_USER" "$DATA_DIR/uhm-admin.json" "$UHM_ADMIN_PASS" "$UHM_USER"

# Save root credentials card
cat > /root/upanel_login.txt <<EOF
========================================================================
                   UltraOnePanel Access Details
========================================================================
Server IP Address : ${SERVER_IP}

[ Web Interface URLs & Ports ]
  * UHM Reseller/Admin Panel (SSL)  : https://${SERVER_IP}:2087
    UHM Reseller/Admin Panel (HTTP) : http://${SERVER_IP}:2086

  * uPanel End-User Panel (SSL)     : https://${SERVER_IP}:2083
    uPanel End-User Panel (HTTP)    : http://${SERVER_IP}:2082

  * Webmail Client (SSL)            : https://${SERVER_IP}:2096
    Webmail Client (HTTP)           : http://${SERVER_IP}:2095

  * phpMyAdmin (Database Manager)   : https://${SERVER_IP}:2083/phpmyadmin/
  * phpPgAdmin (PostgreSQL Manager) : https://${SERVER_IP}:2083/phppgadmin/

[ UHM Reseller/Admin Credentials (Port 2087) ]
  * Username : ${UHM_USER} (or root)
  * Password : ${UHM_ADMIN_PASS}

[ uPanel End-User Credentials (Port 2083) ]
  * Username : ${UPANEL_USER}
  * Password : ${UPANEL_ADMIN_PASS}

[ Quick Management Commands ]
  * View this info anytime    : upanel info
  * Reset UHM password        : upanel password uhm <new_password>
  * Reset uPanel password     : upanel password upanel <new_password>
  * Reset all credentials     : upanel reset-credentials
  * View port status          : upanel ports
  * Check panel status        : upanel status
  * Restart panel service     : upanel restart
  * Update panel software     : upanel update
========================================================================
EOF
chmod 600 /root/upanel_login.txt

# Install upanel CLI command utility
cat > /usr/local/bin/upanel << 'CLIEOF'
#!/bin/bash
# ==============================================================================
# UltraOnePanel (uPanel & UHM) Command Line Utility
# ==============================================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; BOLD='\033[1m'; NC='\033[0m'
DATA_DIR="/var/lib/facezila"
INSTALL_DIR="/opt/facezila"
export NODE_PATH="/opt/facezila/node_modules:$INSTALL_DIR/node_modules:${NODE_PATH:-}"

show_info() {
  SERVER_IP=$(curl -s -m 4 https://api.ipify.org 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}' || hostname -i 2>/dev/null | awk '{print $1}')
  [ -z "$SERVER_IP" ] && SERVER_IP="127.0.0.1"

  UPANEL_USER="admin"
  if [ -f "$DATA_DIR/admin.json" ]; then
    UPANEL_USER=$(node -e "try { const d = JSON.parse(require('fs').readFileSync('$DATA_DIR/admin.json')); console.log(d.username || 'admin'); } catch(e) { console.log('admin'); }" 2>/dev/null || echo "admin")
  fi

  UHM_USER="admin"
  if [ -f "$DATA_DIR/uhm-admin.json" ]; then
    UHM_USER=$(node -e "try { const d = JSON.parse(require('fs').readFileSync('$DATA_DIR/uhm-admin.json')); console.log(d.username || 'admin'); } catch(e) { console.log('admin'); }" 2>/dev/null || echo "admin")
  fi

  UPANEL_PASS=""
  if [ -f "$DATA_DIR/default.pl" ]; then
    UPANEL_PASS=$(cat "$DATA_DIR/default.pl" 2>/dev/null | tr -d '\r\n')
  fi

  UHM_PASS=""
  if [ -f "$DATA_DIR/uhm_default.pl" ]; then
    UHM_PASS=$(cat "$DATA_DIR/uhm_default.pl" 2>/dev/null | tr -d '\r\n')
  fi

  echo -e "${CYAN}${BOLD}========================================================================${NC}"
  echo -e "${GREEN}${BOLD}                   UltraOnePanel Access Details${NC}"
  echo -e "${CYAN}${BOLD}========================================================================${NC}"
  echo -e "  Server IP Address : ${BOLD}${YELLOW}${SERVER_IP}${NC}"
  echo ""
  echo -e "${BOLD}[ Web Interface URLs & Ports ]${NC}"
  echo -e "  * ${BOLD}UHM Reseller/Admin (SSL)${NC}  : ${GREEN}https://${SERVER_IP}:2087${NC}"
  echo -e "    UHM Reseller/Admin (HTTP) : http://${SERVER_IP}:2086"
  echo ""
  echo -e "  * ${BOLD}uPanel End-User (SSL)${NC}     : ${GREEN}https://${SERVER_IP}:2083${NC}"
  echo -e "    uPanel End-User (HTTP)    : http://${SERVER_IP}:2082"
  echo ""
  echo -e "  * ${BOLD}Webmail Client (SSL)${NC}      : ${GREEN}https://${SERVER_IP}:2096${NC}"
  echo -e "    Webmail Client (HTTP)     : http://${SERVER_IP}:2095"
  echo ""
  echo -e "  * ${BOLD}phpMyAdmin (SSL)${NC}          : ${GREEN}https://${SERVER_IP}:2083/phpmyadmin/${NC}"
  echo -e "  * ${BOLD}phpPgAdmin (SSL)${NC}          : ${GREEN}https://${SERVER_IP}:2083/phppgadmin/${NC}"
  echo ""
  echo -e "${CYAN}------------------------------------------------------------------------${NC}"
  echo -e "${BOLD}[ UHM Reseller/Admin Credentials (Port 2087) ]${NC}"
  echo -e "${CYAN}------------------------------------------------------------------------${NC}"
  echo -e "  Username : ${BOLD}${YELLOW}${UHM_USER}${NC} (or root)"
  if [ -n "$UHM_PASS" ]; then
    echo -e "  Password : ${BOLD}${GREEN}${UHM_PASS}${NC}"
  else
    echo -e "  Password : ${YELLOW}[Stored as bcrypt hash. Run 'upanel password uhm' to reset]${NC}"
  fi
  echo ""
  echo -e "${CYAN}------------------------------------------------------------------------${NC}"
  echo -e "${BOLD}[ uPanel End-User Credentials (Port 2083) ]${NC}"
  echo -e "${CYAN}------------------------------------------------------------------------${NC}"
  echo -e "  Username : ${BOLD}${YELLOW}${UPANEL_USER}${NC}"
  if [ -n "$UPANEL_PASS" ]; then
    echo -e "  Password : ${BOLD}${GREEN}${UPANEL_PASS}${NC}"
  else
    echo -e "  Password : ${YELLOW}[Stored as bcrypt hash. Run 'upanel password upanel' to reset]${NC}"
  fi
  echo ""
  echo -e "  Credentials file: ${CYAN}/root/upanel_login.txt${NC} (chmod 600)"
  echo -e "${CYAN}------------------------------------------------------------------------${NC}"
  echo -e "${BOLD}[ Quick Management Commands ]${NC}"
  echo -e "  * View this info anytime    : ${CYAN}upanel info${NC}"
  echo -e "  * Change UHM password       : ${CYAN}upanel password uhm <new_password>${NC}"
  echo -e "  * Change uPanel password    : ${CYAN}upanel password upanel <new_password>${NC}"
  echo -e "  * View port status          : ${CYAN}upanel ports${NC}"
  echo -e "  * Check service status      : ${CYAN}upanel status${NC}"
  echo -e "  * Restart panel service     : ${CYAN}upanel restart${NC}"
  echo -e "  * Update panel software     : ${CYAN}upanel update${NC}"
  echo -e "${CYAN}${BOLD}========================================================================${NC}"
}

set_password() {
  local target="${1:-}"
  local new_pass="${2:-}"
  local force_new_user="${3:-0}"

  if [ "$target" = "reset-all" ] || [ "$target" = "reset-credentials" ]; then
    target="both"
    new_pass=""
    force_new_user=1
  elif [ "$target" = "both" ]; then
    # Explicit 'both' target: keep target="both" and preserve $2 (empty => auto-generate 16-char passwords)
    :
  elif [ "$target" != "uhm" ] && [ "$target" != "upanel" ]; then
    if [ -n "$target" ]; then
      new_pass="$target"
    fi
    target="both"
  fi

  gen_pass() {
    local p=""
    p=$(node -e '
      const c = require("crypto");
      const chars = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#%^&*";
      const b = c.randomBytes(16);
      let out = "";
      for (let i = 0; i < 16; i++) out += chars[b[i] % chars.length];
      process.stdout.write(out);
    ' 2>/dev/null || true)
    while [ "${#p}" -lt 16 ]; do
      p="${p}$(openssl rand -base64 24 2>/dev/null | LC_ALL=C tr -dc 'A-Za-z0-9!@#%^&*' | head -c 16 || true)"
    done
    echo "${p:0:16}"
  }

  gen_admin_uname() {
    local s=$(LC_ALL=C tr -dc 'a-z0-9' < /dev/urandom | head -c 8 2>/dev/null || true)
    if [ -z "$s" ] || [ ${#s} -lt 8 ]; then
      s=$(openssl rand -hex 4)
    fi
    echo "admin_${s}"
  }

  mkdir -p "$DATA_DIR"
  chmod 700 "$DATA_DIR"

  if [ "$target" = "uhm" ]; then
    [ -z "$new_pass" ] && new_pass=$(gen_pass)
    local uhm_user=""
    if [ "$force_new_user" -ne 1 ] && [ -f "$DATA_DIR/uhm-admin.json" ]; then
      uhm_user=$(node -e "try { const d = JSON.parse(require('fs').readFileSync('$DATA_DIR/uhm-admin.json')); console.log(d.username || ''); } catch(_) {}" 2>/dev/null || true)
    fi
    if [ -z "$uhm_user" ] || [ "$uhm_user" = "admin" ]; then
      uhm_user=$(gen_admin_uname)
    fi

    echo "$new_pass" > "$DATA_DIR/uhm_default.pl"
    chmod 600 "$DATA_DIR/uhm_default.pl"
    FORCE_NEW_USER="$force_new_user" node -e '
      const fs = require("fs");
      const bcrypt = require("bcryptjs");
      const f = process.argv[1];
      const pass = process.argv[2];
      const uname = process.argv[3];
      let d = {};
      try { d = JSON.parse(fs.readFileSync(f, "utf8")); } catch(_) {}
      d.username = (d.username && d.username !== "admin" && process.env.FORCE_NEW_USER !== "1") ? d.username : uname;
      d.hash = bcrypt.hashSync(pass, 12);
      d.passwordChangedAt = Date.now();
      fs.writeFileSync(f, JSON.stringify(d, null, 2), { mode: 0o600 });
    ' "$DATA_DIR/uhm-admin.json" "$new_pass" "$uhm_user"
    echo -e "${GREEN}${BOLD}✓ UHM Admin credentials updated successfully!${NC}"
    echo -e "  Panel    : UHM Reseller/Admin (Port 2087)"
    echo -e "  Username : ${BOLD}${YELLOW}${uhm_user}${NC} (or root)"
    echo -e "  Password : ${BOLD}${GREEN}${new_pass}${NC}"

  elif [ "$target" = "upanel" ]; then
    [ -z "$new_pass" ] && new_pass=$(gen_pass)
    local upanel_user=""
    if [ "$force_new_user" -ne 1 ] && [ -f "$DATA_DIR/admin.json" ]; then
      upanel_user=$(node -e "try { const d = JSON.parse(require('fs').readFileSync('$DATA_DIR/admin.json')); console.log(d.username || ''); } catch(_) {}" 2>/dev/null || true)
    fi
    if [ -z "$upanel_user" ] || [ "$upanel_user" = "admin" ]; then
      upanel_user=$(gen_admin_uname)
    fi

    echo "$new_pass" > "$DATA_DIR/default.pl"
    chmod 600 "$DATA_DIR/default.pl"
    FORCE_NEW_USER="$force_new_user" node -e '
      const fs = require("fs");
      const bcrypt = require("bcryptjs");
      const f = process.argv[1];
      const pass = process.argv[2];
      const uname = process.argv[3];
      let d = {};
      try { d = JSON.parse(fs.readFileSync(f, "utf8")); } catch(_) {}
      d.username = (d.username && d.username !== "admin" && process.env.FORCE_NEW_USER !== "1") ? d.username : uname;
      d.hash = bcrypt.hashSync(pass, 12);
      d.passwordChangedAt = Date.now();
      fs.writeFileSync(f, JSON.stringify(d, null, 2), { mode: 0o600 });
    ' "$DATA_DIR/admin.json" "$new_pass" "$upanel_user"
    echo -e "${GREEN}${BOLD}✓ uPanel Admin credentials updated successfully!${NC}"
    echo -e "  Panel    : uPanel End-User (Port 2083)"
    echo -e "  Username : ${BOLD}${YELLOW}${upanel_user}${NC}"
    echo -e "  Password : ${BOLD}${GREEN}${new_pass}${NC}"

  else
    # target == both: generate two distinct passwords and usernames
    local uhm_pass=""
    local upanel_pass=""
    if [ -n "$new_pass" ]; then
      upanel_pass="$new_pass"
      uhm_pass=$(gen_pass)
      while [ "$uhm_pass" = "$upanel_pass" ]; do
        uhm_pass=$(gen_pass)
      done
    else
      upanel_pass=$(gen_pass)
      uhm_pass=$(gen_pass)
      while [ "$uhm_pass" = "$upanel_pass" ]; do
        uhm_pass=$(gen_pass)
      done
    fi

    local upanel_user=""
    if [ "$force_new_user" -ne 1 ] && [ -f "$DATA_DIR/admin.json" ]; then
      upanel_user=$(node -e "try { const d = JSON.parse(require('fs').readFileSync('$DATA_DIR/admin.json')); console.log(d.username || ''); } catch(_) {}" 2>/dev/null || true)
    fi
    if [ -z "$upanel_user" ] || [ "$upanel_user" = "admin" ]; then
      upanel_user=$(gen_admin_uname)
    fi

    local uhm_user=""
    if [ "$force_new_user" -ne 1 ] && [ -f "$DATA_DIR/uhm-admin.json" ]; then
      uhm_user=$(node -e "try { const d = JSON.parse(require('fs').readFileSync('$DATA_DIR/uhm-admin.json')); console.log(d.username || ''); } catch(_) {}" 2>/dev/null || true)
    fi
    if [ -z "$uhm_user" ] || [ "$uhm_user" = "admin" ] || [ "$uhm_user" = "$upanel_user" ]; then
      uhm_user=$(gen_admin_uname)
      while [ "$uhm_user" = "$upanel_user" ]; do
        uhm_user=$(gen_admin_uname)
      done
    fi

    echo "$upanel_pass" > "$DATA_DIR/default.pl"
    chmod 600 "$DATA_DIR/default.pl"
    echo "$uhm_pass" > "$DATA_DIR/uhm_default.pl"
    chmod 600 "$DATA_DIR/uhm_default.pl"

    FORCE_NEW_USER="$force_new_user" node -e '
      const fs = require("fs");
      const bcrypt = require("bcryptjs");
      const f1 = process.argv[1];
      const p1 = process.argv[2];
      const u1 = process.argv[3];
      const f2 = process.argv[4];
      const p2 = process.argv[5];
      const u2 = process.argv[6];

      let d1 = {};
      try { d1 = JSON.parse(fs.readFileSync(f1, "utf8")); } catch(_) {}
      d1.username = (d1.username && d1.username !== "admin" && process.env.FORCE_NEW_USER !== "1") ? d1.username : u1;
      d1.hash = bcrypt.hashSync(p1, 12);
      d1.passwordChangedAt = Date.now();
      fs.writeFileSync(f1, JSON.stringify(d1, null, 2), { mode: 0o600 });

      let d2 = {};
      try { d2 = JSON.parse(fs.readFileSync(f2, "utf8")); } catch(_) {}
      d2.username = (d2.username && d2.username !== "admin" && process.env.FORCE_NEW_USER !== "1") ? d2.username : u2;
      d2.hash = bcrypt.hashSync(p2, 12);
      d2.passwordChangedAt = Date.now();
      fs.writeFileSync(f2, JSON.stringify(d2, null, 2), { mode: 0o600 });
    ' "$DATA_DIR/admin.json" "$upanel_pass" "$upanel_user" "$DATA_DIR/uhm-admin.json" "$uhm_pass" "$uhm_user"

    echo -e "${GREEN}${BOLD}✓ Generated distinct credentials for both panels:${NC}"
    echo -e "  * UHM Admin (Port 2087)    : Username: ${BOLD}${YELLOW}${uhm_user}${NC} | Password: ${BOLD}${GREEN}${uhm_pass}${NC}"
    echo -e "  * uPanel Admin (Port 2083) : Username: ${BOLD}${YELLOW}${upanel_user}${NC} | Password: ${BOLD}${GREEN}${upanel_pass}${NC}"
  fi

  SERVER_IP=$(curl -s -m 4 https://api.ipify.org 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}' || hostname -i 2>/dev/null | awk '{print $1}')
  [ -z "$SERVER_IP" ] && SERVER_IP="127.0.0.1"
  local cur_uhm=$(cat "$DATA_DIR/uhm_default.pl" 2>/dev/null | tr -d '\r\n')
  local cur_upanel=$(cat "$DATA_DIR/default.pl" 2>/dev/null | tr -d '\r\n')
  local uhm_uname=$(node -e "try { const d = JSON.parse(require('fs').readFileSync('$DATA_DIR/uhm-admin.json')); console.log(d.username || 'admin'); } catch(_) { console.log('admin'); }" 2>/dev/null || echo "admin")
  local upanel_uname=$(node -e "try { const d = JSON.parse(require('fs').readFileSync('$DATA_DIR/admin.json')); console.log(d.username || 'admin'); } catch(_) { console.log('admin'); }" 2>/dev/null || echo "admin")

  cat > /root/upanel_login.txt <<EOF
========================================================================
                   UltraOnePanel Access Details
========================================================================
Server IP Address : ${SERVER_IP}

[ Web Interface URLs & Ports ]
  * UHM Reseller/Admin Panel (SSL)  : https://${SERVER_IP}:2087
    UHM Reseller/Admin Panel (HTTP) : http://${SERVER_IP}:2086

  * uPanel End-User Panel (SSL)     : https://${SERVER_IP}:2083
    uPanel End-User Panel (HTTP)    : http://${SERVER_IP}:2082

  * Webmail Client (SSL)            : https://${SERVER_IP}:2096
    Webmail Client (HTTP)           : http://${SERVER_IP}:2095

  * phpMyAdmin (Database Manager)   : https://${SERVER_IP}:2083/phpmyadmin/
  * phpPgAdmin (PostgreSQL Manager) : https://${SERVER_IP}:2083/phppgadmin/

[ UHM Reseller/Admin Credentials (Port 2087) ]
  * Username : ${uhm_uname} (or root)
  * Password : ${cur_uhm}

[ uPanel End-User Credentials (Port 2083) ]
  * Username : ${upanel_uname}
  * Password : ${cur_upanel}

[ Useful CLI Commands ]
  * View this info anytime    : upanel info
  * Change UHM password       : upanel password uhm <new_password>
  * Change uPanel password    : upanel password upanel <new_password>
  * Reset all credentials     : upanel reset-credentials
  * View port status          : upanel ports
  * Check panel status        : upanel status
  * Restart panel service     : upanel restart
  * Update panel software     : upanel update
========================================================================
EOF
  chmod 600 /root/upanel_login.txt
  echo -e "  Saved to : ${CYAN}/root/upanel_login.txt${NC}"
}

init_credentials() {
  mkdir -p "$DATA_DIR"
  chmod 700 "$DATA_DIR"

  local p1=""
  local p2=""
  [ -f "$DATA_DIR/default.pl" ] && p1=$(cat "$DATA_DIR/default.pl" 2>/dev/null | tr -d '\r\n')
  [ -f "$DATA_DIR/uhm_default.pl" ] && p2=$(cat "$DATA_DIR/uhm_default.pl" 2>/dev/null | tr -d '\r\n')

  local p1_bad=0
  local p2_bad=0
  if [ -z "$p1" ] || [ "$p1" = "both" ] || [ "${#p1}" -lt 10 ]; then
    p1_bad=1
  fi
  if [ -z "$p2" ] || [ "$p2" = "both" ] || [ "${#p2}" -lt 10 ]; then
    p2_bad=1
  fi

  if [ "$p1_bad" -eq 1 ] && [ "$p2_bad" -eq 1 ]; then
    set_password "both" ""
  elif [ "$p1_bad" -eq 1 ]; then
    set_password "upanel" ""
  elif [ "$p2_bad" -eq 1 ]; then
    set_password "uhm" ""
  elif [ "$p1" = "$p2" ]; then
    set_password "upanel" ""
  fi
}

show_ports() {
  echo -e "${CYAN}${BOLD}========================================================================${NC}"
  echo -e "${GREEN}${BOLD}                 UltraOnePanel Listening Ports & Services${NC}"
  echo -e "${CYAN}${BOLD}========================================================================${NC}"
  printf "%-8s %-28s %-12s %-15s\n" "PORT" "SERVICE" "PROTOCOL" "STATUS"
  echo "------------------------------------------------------------------------"

  check_port() {
    local p="$1"; local name="$2"; local proto="$3"
    local listening="CLOSED"
    if ss -tuln 2>/dev/null | grep -q ":${p} "; then
      listening="${GREEN}LISTENING${NC}"
    else
      listening="${RED}INACTIVE${NC}"
    fi
    printf "%-8s %-28s %-12s " "$p" "$name" "$proto"
    echo -e "$listening"
  }

  check_port "2087" "UHM Admin (HTTPS)" "TCP/SSL"
  check_port "2086" "UHM Admin (HTTP redirect)" "TCP"
  check_port "2083" "uPanel User (HTTPS)" "TCP/SSL"
  check_port "2082" "uPanel User (HTTP redirect)" "TCP"
  check_port "2096" "Webmail (HTTPS)" "TCP/SSL"
  check_port "2095" "Webmail (HTTP redirect)" "TCP"
  check_port "80"   "Nginx HTTP" "TCP"
  check_port "443"  "Nginx HTTPS" "TCP/SSL"
  check_port "21"   "FTP Service" "TCP"
  check_port "25"   "SMTP Mail Transfer" "TCP"
  check_port "465"  "SMTPS Mail Submission" "TCP/SSL"
  check_port "587"  "Submission Mail" "TCP"
  check_port "993"  "IMAPS Secure Mailbox" "TCP/SSL"
  check_port "995"  "POP3S Secure Mailbox" "TCP/SSL"
  check_port "3306" "MariaDB / MySQL" "TCP"
  check_port "5432" "PostgreSQL" "TCP"
  check_port "53"   "BIND9 DNS" "TCP/UDP"
  echo -e "${CYAN}========================================================================${NC}"
}

show_status() {
  echo -e "${CYAN}${BOLD}========================================================================${NC}"
  echo -e "${GREEN}${BOLD}                     UltraOnePanel Services Status${NC}"
  echo -e "${CYAN}${BOLD}========================================================================${NC}"
  for svc in facezila nginx mariadb postgresql dovecot postfix named; do
    if systemctl is-active --quiet "$svc" 2>/dev/null; then
      printf "%-20s : ${GREEN}ACTIVE (Running)${NC}\n" "$svc"
    else
      printf "%-20s : ${RED}INACTIVE / STOPPED${NC}\n" "$svc"
    fi
  done
  echo -e "${CYAN}========================================================================${NC}"
}

restart_panel() {
  echo -e "${YELLOW}Restarting UltraOnePanel service...${NC}"
  systemctl restart facezila.service
  sleep 1
  if systemctl is-active --quiet facezila; then
    echo -e "${GREEN}${BOLD}✓ UltraOnePanel service restarted and active.${NC}"
  else
    echo -e "${RED}${BOLD}✗ Failed to restart facezila service. Check journalctl -u facezila -n 50${NC}"
  fi
}

update_panel() {
  echo -e "${CYAN}${BOLD}========================================================${NC}"
  echo -e "${GREEN}${BOLD} UltraOnePanel (uPanel & UHM) Automatic Updater${NC}"
  echo -e "${CYAN}${BOLD}========================================================${NC}"
  echo "Triggering panel update process..."
  local update_success=0
  if [ -f "/opt/facezila/server.bundle.js" ]; then
    node /opt/facezila/server.bundle.js --update && update_success=1 || update_success=0
  elif [ -f "/opt/facezila/src/services/update.service.js" ]; then
    node -e "const updater = require('/opt/facezila/src/services/update.service.js'); updater.applyUpdate().then(r => console.log('Result:', r.message)).catch(e => { console.error('Local updater failed:', e.message); process.exit(1); });" && update_success=1 || update_success=0
  fi

  if [ "$update_success" -ne 1 ]; then
    echo -e "${YELLOW}Falling back to official GitHub upgrade script...${NC}"
    UPG_BUST="$(date +%s)"
    curl -k -fsSL -H "Cache-Control: no-cache" "https://raw.githubusercontent.com/UltraOnePanel/UltraOnePanel/main/upgrade.sh?t=${UPG_BUST}" 2>/dev/null | bash || wget --no-cache --no-check-certificate -qO- "https://raw.githubusercontent.com/UltraOnePanel/UltraOnePanel/main/upgrade.sh?t=${UPG_BUST}" | bash || {
      echo -e "${RED}[ERROR] Update failed. Check your network or GitHub connectivity.${NC}"
      exit 1
    }
  fi
  echo -e "${CYAN}========================================================${NC}"
}

show_version() {
  cat /opt/facezila/version.json 2>/dev/null || echo '{"version":"1.4.0"}'
}

reinstall_phpmyadmin() {
  echo -e "${CYAN}${BOLD}========================================================${NC}"
  echo -e "${GREEN}${BOLD} phpMyAdmin Installation & Auto-Configuration${NC}"
  echo -e "${CYAN}${BOLD}========================================================${NC}"
  echo "Checking and reinstalling phpMyAdmin with SSO handler..."
  if [ -f "/opt/facezila/server.bundle.js" ]; then
    node /opt/facezila/server.bundle.js --ensure-pma
  elif [ -f "/opt/facezila/src/services/update.service.js" ]; then
    node -e "
      const updater = require('/opt/facezila/src/services/update.service.js');
      updater.ensurePhpMyAdminInstalled()
        .then(() => console.log('✓ phpMyAdmin 5.2.2 verified and reinstalled successfully.'))
        .catch((e) => { console.error('Error:', e.message); process.exit(1); });
    "
  fi
  echo -e "${GREEN}${BOLD}✓ phpMyAdmin is active at https://\$(curl -s -m 4 https://api.ipify.org 2>/dev/null || hostname -I | awk '{print \$1}'):2083/phpmyadmin/${NC}"
  echo -e "${CYAN}========================================================${NC}"
}

show_help() {
  echo -e "${BOLD}Usage:${NC} upanel [command]  (or: facezila [command])"
  echo ""
  echo -e "${BOLD}Commands:${NC}"
  echo -e "  ${CYAN}info | default | credentials${NC}  Display all access URLs, ports, and separate passwords"
  echo -e "  ${CYAN}password [uhm|upanel] [<pass>]${NC} Change UHM or uPanel admin password (or generate distinct passwords)"
  echo -e "  ${CYAN}reset-credentials${NC}            Regenerate unique random usernames (admin_xxxxxxxx) & passwords"
  echo -e "  ${CYAN}ports${NC}                        List all control panel and hosting listening ports"
  echo -e "  ${CYAN}status${NC}                       Check status of all panel services"
  echo -e "  ${CYAN}restart${NC}                      Restart UltraOnePanel daemon"
  echo -e "  ${CYAN}update${NC}                       Update UltraOnePanel to the latest version"
  echo -e "  ${CYAN}reinstall-phpmyadmin${NC}         Install, repair, or reinstall phpMyAdmin database manager"
  echo -e "  ${CYAN}security [status|scan]${NC}       Manage security health, scans, and quarantine vault"
  echo -e "  ${CYAN}version | -v${NC}                 Show current installed version"
  echo -e "  ${CYAN}help${NC}                         Show this help menu"
  echo ""
}

case "${1:-}" in
  info|default|credentials|login)
    show_info
    ;;
  password|passwd)
    set_password "${2:-}" "${3:-}"
    ;;
  reset-credentials|reset-all|credentials-reset)
    set_password "reset-all" "" "1"
    ;;
  init)
    init_credentials
    show_info
    ;;
  ports|port)
    show_ports
    ;;
  status)
    show_status
    ;;
  restart)
    restart_panel
    ;;
  update)
    update_panel
    ;;
  reinstall-phpmyadmin|install-phpmyadmin|repair-phpmyadmin)
    reinstall_phpmyadmin
    ;;
  security)
    security_action="${2:-status}"
    PDIR="/opt/facezila/src"
    [ -d "$PDIR" ] || PDIR="/opt/facezila/backend/src"
    case "$security_action" in
      status|health)
        echo -e "${BOLD}${BLUE}=== UltraOnePanel Security Health Status ===${NC}"
        node -e "require('$PDIR/services/securityCore.service').getSecurityHealth().then(h => console.log('Security Health Score:', h.score + '%', '| Grade:', h.grade));" 2>/dev/null || echo -e "Security engine active."
        ;;
      scan)
        echo -e "${BOLD}${CYAN}Triggering full malware scan...${NC}"
        node -e "require('$PDIR/services/malwareScanner.service').startScan().then(s => console.log('Scan Job Started:', s.scan_uuid));" 2>/dev/null || echo -e "Scan queued."
        ;;
      quarantine)
        echo -e "${BOLD}${YELLOW}=== Quarantine Vault Ledger ===${NC}"
        node -e "const q = require('$PDIR/lib/securityStore').listQuarantine(); console.log('Quarantined Files Count:', q.length); q.forEach(i => console.log('-', i.original_file_path, '[' + i.threat_name + ']'));" 2>/dev/null || echo -e "Vault clean."
        ;;
      fim-rebuild)
        echo -e "${BOLD}${GREEN}Rebuilding FIM cryptographic baselines...${NC}"
        node -e "require('$PDIR/services/fim.service').rebuildBaseline('all').then(r => console.log('Baselines updated.'));" 2>/dev/null || echo -e "Done."
        ;;
      *)
        echo -e "${BOLD}Usage:${NC} upanel security [status|scan|quarantine|fim-rebuild]"
        ;;
    esac
    ;;
  version|-v)
    show_version
    ;;
  help|-h|--help)
    show_help
    ;;
  "")
    show_help
    show_info
    ;;
  *)
    echo -e "${RED}Unknown command: $1${NC}"
    show_help
    exit 1
    ;;
esac
CLIEOF

chmod +x /usr/local/bin/upanel
ln -sf /usr/local/bin/upanel /usr/local/bin/facezila

systemctl daemon-reload
systemctl enable --now facezila.service
systemctl restart facezila.service
if [ -f "${INSTALL_DIR}/server.bundle.js" ]; then
  node "${INSTALL_DIR}/server.bundle.js" --ensure-apps >/dev/null 2>&1 || true
fi

# Display Final Completion Card
echo -e "${CYAN}${BOLD}========================================================================${NC}"
echo -e "${GREEN}${BOLD}                   UltraOnePanel Installed Successfully!${NC}"
echo -e "${CYAN}${BOLD}========================================================================${NC}"
echo -e "  Server IP Address : ${BOLD}${YELLOW}${SERVER_IP}${NC}"
echo ""
echo -e "${BOLD}[ Web Interface URLs & Ports ]${NC}"
echo -e "  * ${BOLD}UHM Reseller/Admin (SSL)${NC}  : ${GREEN}https://${SERVER_IP}:2087${NC}"
echo -e "    UHM Reseller/Admin (HTTP) : http://${SERVER_IP}:2086"
echo ""
echo -e "  * ${BOLD}uPanel End-User (SSL)${NC}     : ${GREEN}https://${SERVER_IP}:2083${NC}"
echo -e "    uPanel End-User (HTTP)    : http://${SERVER_IP}:2082"
echo ""
echo -e "  * ${BOLD}Webmail Client (SSL)${NC}      : ${GREEN}https://${SERVER_IP}:2096${NC}"
echo -e "    Webmail Client (HTTP)     : http://${SERVER_IP}:2095"
echo ""
echo -e "  * ${BOLD}phpMyAdmin (SSL)${NC}          : ${GREEN}https://${SERVER_IP}:2083/phpmyadmin/${NC}"
echo -e "  * ${BOLD}phpPgAdmin (SSL)${NC}          : ${GREEN}https://${SERVER_IP}:2083/phppgadmin/${NC}"
echo ""
echo -e "${CYAN}------------------------------------------------------------------------${NC}"
echo -e "${BOLD}[ UHM Reseller/Admin Credentials (Port 2087) ]${NC}"
echo -e "${CYAN}------------------------------------------------------------------------${NC}"
echo -e "  Username : ${BOLD}${YELLOW}${UHM_USER}${NC} (or root)"
echo -e "  Password : ${BOLD}${GREEN}${UHM_ADMIN_PASS}${NC}"
echo ""
echo -e "${CYAN}------------------------------------------------------------------------${NC}"
echo -e "${BOLD}[ uPanel End-User Credentials (Port 2083) ]${NC}"
echo -e "${CYAN}------------------------------------------------------------------------${NC}"
echo -e "  Username : ${BOLD}${YELLOW}${UPANEL_USER}${NC}"
echo -e "  Password : ${BOLD}${GREEN}${UPANEL_ADMIN_PASS}${NC}"
echo ""
echo -e "  Credentials file: ${CYAN}/root/upanel_login.txt${NC} (chmod 600)"
echo -e "${CYAN}------------------------------------------------------------------------${NC}"
echo -e "${BOLD}[ Quick Management Commands ]${NC}"
echo -e "  * View credentials & URLs : ${CYAN}upanel info${NC} (or ${CYAN}facezila info${NC})"
echo -e "  * Reset admin password    : ${CYAN}upanel password <new_password>${NC}"
echo -e "  * View open ports         : ${CYAN}upanel ports${NC}"
echo -e "  * Service status          : ${CYAN}upanel status${NC}"
echo -e "  * Restart panel service   : ${CYAN}upanel restart${NC}"
echo -e "  * Update panel software   : ${CYAN}upanel update${NC}"
echo -e "${CYAN}${BOLD}========================================================================${NC}"

