#!/bin/bash
# ==============================================================================
# Radius-Streamnet One-Line Fast Installer
# ==============================================================================
set -e

GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

echo -e "${BLUE}=================================================================${NC}"
echo -e "${BLUE}   🚀 جاري بدء تثبيت نظام Radius-Streamnet المحصن (نسخة Linux)   ${NC}"
echo -e "${BLUE}=================================================================${NC}"

if [ "$(id -u)" -ne 0 ]; then
    echo -e "${RED}❌ خطأ: يجب تشغيل التثبيت بصلاحيات الـ root (استخدم sudo bash)${NC}"
    exit 1
fi

if [ ! -f /etc/debian_version ]; then
    echo -e "${RED}❌ خطأ: هذا المثبت مخصص لتوزيعات Debian و Ubuntu فقط!${NC}"
    exit 1
fi


# ---------------------------------------------------------------------------
# Preflight: adapt to the server this lands on (memory, swap, disk, apt locks, interrupted dpkg)
# ---------------------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1 APT_LISTCHANGES_FRONTEND=none
APT_OPTS="-o DPkg::Lock::Timeout=900 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -o Acquire::Retries=5"

MEM_MB="$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"
SWAP_MB="$(awk '/SwapTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"
FREE_MB="$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}')"; FREE_MB="${FREE_MB:-0}"
echo -e "${YELLOW}🔎 فحص السيرفر: رام ${MEM_MB}MB، swap ${SWAP_MB}MB، مساحة فاضية ${FREE_MB}MB${NC}"

if [ "${FREE_MB}" -lt 2500 ]; then
    echo -e "${RED}❌ المساحة الفاضية على القرص (${FREE_MB}MB) أقل من 2.5GB — النظام مش هيتثبت. وسّع القرص أو فضّي مساحة وشغّل المثبت تاني.${NC}"
    exit 1
fi

# swap: a small server gets one so apt / MariaDB are not killed by the OOM killer
if [ "$((MEM_MB + SWAP_MB))" -lt 3000 ] && ! swapon --show 2>/dev/null | grep -q '/swapfile'; then
    NEED_MB=$((3000 - MEM_MB - SWAP_MB)); [ "${NEED_MB}" -lt 1024 ] && NEED_MB=1024; [ "${NEED_MB}" -gt 4096 ] && NEED_MB=4096
    # keep at least 1.5GB of the disk free after the swap file
    while [ "${NEED_MB}" -gt 512 ] && [ "$((FREE_MB - NEED_MB))" -lt 1500 ]; do NEED_MB=$((NEED_MB / 2)); done
    if [ ! -f /swapfile ] && [ "${NEED_MB}" -ge 512 ]; then
        echo -e "${YELLOW}💾 الرام قليلة — إنشاء swap ${NEED_MB}MB...${NC}"
        if fallocate -l "${NEED_MB}M" /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count="${NEED_MB}" status=none 2>/dev/null; then
            chmod 600 /swapfile
            if mkswap /swapfile >/dev/null 2>&1 && swapon /swapfile 2>/dev/null; then
                grep -q '^/swapfile ' /etc/fstab 2>/dev/null || echo '/swapfile none swap sw 0 0' >> /etc/fstab
            else
                rm -f /swapfile
                echo -e "${YELLOW}⚠️  تعذّر تفعيل الـ swap على السيرفر ده (حاوية؟) — هكمّل من غيره${NC}"
            fi
        fi
    elif [ -f /swapfile ]; then
        swapon /swapfile 2>/dev/null || true
    fi
    SWAP_MB="$(awk '/SwapTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"
fi
sysctl -w vm.swappiness=20 >/dev/null 2>&1 || true

# a small server gets a small MariaDB (before it is installed, so its first start fits in memory)
if [ "${MEM_MB}" -lt 1800 ]; then
    mkdir -p /etc/mysql/mariadb.conf.d
    cat > /etc/mysql/mariadb.conf.d/99-streamnet-lowmem.cnf <<'MYEOF'
[mysqld]
innodb_buffer_pool_size = 96M
innodb_log_buffer_size = 8M
performance_schema = OFF
max_connections = 80
key_buffer_size = 8M
table_open_cache = 400
MYEOF
fi

# finish anything a previous (interrupted) run left half-installed, and wait for apt to be free
pkill -f unattended-upgrade >/dev/null 2>&1 || true
dpkg --configure -a >/dev/null 2>&1 || true
apt-get ${APT_OPTS} install -f -y >/dev/null 2>&1 || true

# apt with retries: repairs dpkg and tries again instead of stopping on the first hiccup
aptr() {
    local n
    for n in 1 2 3 4; do
        if apt-get ${APT_OPTS} "$@"; then return 0; fi
        echo -e "${YELLOW}⚠️  محاولة ${n} فشلت — إصلاح وإعادة...${NC}"
        dpkg --configure -a >/dev/null 2>&1 || true
        apt-get ${APT_OPTS} install -f -y >/dev/null 2>&1 || true
        sleep $((n * 5))
    done
    return 1
}

# Detect if local .deb exists in current folder, otherwise download
LOCAL_DEB="$(ls -t ./radius-streamnet_*.deb 2>/dev/null | head -n 1 || true)"
TMP_DEB="/tmp/radius-streamnet_latest.deb"

echo -e "${YELLOW}📦 1. تحديث الحزم وتثبيت التبعيات الأساسية (MariaDB, Curl, Systemd)...${NC}"
aptr update -y
aptr install -y mariadb-server curl systemd libssl-dev ca-certificates fail2ban python3-pil python3-reportlab python3-qrcode python3-pip fonts-dejavu-core fonts-liberation || { echo -e "${RED}❌ تعذّر تثبيت المتطلبات (تأكد من الإنترنت والمساحة) — شغّل المثبت تاني${NC}"; exit 1; }

# Ensure MariaDB is running and create streamnet database & socket user
systemctl start mariadb >/dev/null 2>&1 || systemctl start mysql >/dev/null 2>&1 || true
if command -v mariadb >/dev/null 2>&1 || command -v mysql >/dev/null 2>&1; then
    SQL_CLI="$(command -v mariadb || command -v mysql)"
    ${SQL_CLI} -e "
    CREATE DATABASE IF NOT EXISTS streamnet CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
    CREATE USER IF NOT EXISTS 'streamnet'@'localhost' IDENTIFIED VIA unix_socket;
    GRANT ALL PRIVILEGES ON streamnet.* TO 'streamnet'@'localhost';
    GRANT ALL PRIVILEGES ON streamnet.* TO 'root'@'localhost';
    FLUSH PRIVILEGES;
    " >/dev/null 2>&1 || true
fi

if [ -n "${LOCAL_DEB}" ] && [ -f "${LOCAL_DEB}" ]; then
    echo -e "${YELLOW}📁 استخدام الحزمة المحلية: ${LOCAL_DEB}${NC}"
    INSTALL_TARGET="${LOCAL_DEB}"
else
    # always the latest release (was pinned to 2.4.0, so new installs got an old version without FreeRADIUS)
    ver_of() { grep -m1 -oE '"version": *"[0-9]+\.[0-9]+\.[0-9]+"' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+'; }
    LATEST_VER="$(curl -fsSL --max-time 20 "https://raw.githubusercontent.com/haitham200711/RadiusDeploy/main/version.json?t=$(date +%s)" 2>/dev/null | ver_of || true)"
    [ -n "${LATEST_VER}" ] || LATEST_VER="$(curl -fsSLk --max-time 20 https://197-164-101-4.sslip.io/dist/version.json 2>/dev/null | ver_of || true)"
    LATEST_VER="${LATEST_VER:-2.6.68}"
    echo -e "${YELLOW}   الإصدار: ${LATEST_VER}${NC}"
    GH_DEB_URL="https://github.com/haitham200711/RadiusDeploy/releases/download/v${LATEST_VER}/radius-streamnet_${LATEST_VER}_amd64.deb"
    MIRROR_DEB_URL="https://197-164-101-4.sslip.io/dist/radius-streamnet_${LATEST_VER}_amd64.deb"
    echo -e "${YELLOW}📥 2. جاري تنزيل أحدث حزمة محصنة من GitHub...${NC}"
    deb_ok() { [ -s "${TMP_DEB}" ] && dpkg-deb -I "${TMP_DEB}" >/dev/null 2>&1; }
    rm -f "${TMP_DEB}"
    curl -f -sSL -L --retry 5 --retry-delay 5 --retry-all-errors --connect-timeout 20 -C - -o "${TMP_DEB}" "${GH_DEB_URL}" || true
    if ! deb_ok; then
        echo -e "${YELLOW}🔄 جاري التنزيل من السيرفر البديل (Mirror)...${NC}"
        rm -f "${TMP_DEB}"
        curl -f -k -sSL -L --retry 5 --retry-delay 5 --retry-all-errors --connect-timeout 20 -C - -o "${TMP_DEB}" "${MIRROR_DEB_URL}" || true
    fi
    if ! deb_ok; then
        echo -e "${RED}❌ فشل تنزيل الحزمة (الإنترنت أو GitHub) — شغّل المثبت تاني${NC}"
        exit 1
    fi
    INSTALL_TARGET="${TMP_DEB}"
fi

echo -e "${YELLOW}⚙️  3. جاري تثبيت الحزمة وتهيئة النظام...${NC}"
dpkg -i "${INSTALL_TARGET}" || aptr install -f -y || { echo -e "${RED}❌ فشل تثبيت الحزمة${NC}"; exit 1; }

if [ "${INSTALL_TARGET}" = "${TMP_DEB}" ]; then
    rm -f "${TMP_DEB}"
fi

# FreeRADIUS on the same server: packages + sql module + café / license / simultaneous-use policies.
# It needs the panel's tables, which the panel creates on its first start (postinst started it).
if [ -x /usr/lib/streamnet/freeradius/freeradius-all.sh ]; then
    echo -e "${YELLOW}📡 تثبيت وتهيئة FreeRADIUS...${NC}"
    for i in $(seq 60); do
        mysql -N -e "SELECT 1 FROM information_schema.tables WHERE table_schema='streamnet' AND table_name='radacct'" 2>/dev/null | grep -q 1 && break
        sleep 2
    done
    bash /usr/lib/streamnet/freeradius/freeradius-all.sh || echo -e "${YELLOW}⚠️  FreeRADIUS لم يكتمل — شغّل لاحقاً: bash /usr/lib/streamnet/freeradius/freeradius-all.sh${NC}"
fi

# Detect if custom domain or IP was passed
CUSTOM_TARGET="${1:-${DOMAIN:-${IP}}}"
CUSTOM_PORT="${2:-${PORT:-8080}}"
# panel admin password: given by the installer, else the panel makes a random one (admin-password.txt)
CUSTOM_PASS="${3:-${PASS:-${ADMIN_PASS:-}}}"

if [ -n "${CUSTOM_TARGET}" ] && [[ "${CUSTOM_TARGET}" =~ [a-zA-Z] ]]; then
    DOMAIN="${CUSTOM_TARGET}"
    SERVER_IP="$(curl -s -4 --max-time 3 https://ifconfig.me 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}' || echo '')"
else
    if [ -n "${CUSTOM_TARGET}" ]; then
        SERVER_IP="${CUSTOM_TARGET}"
    else
        SERVER_IP="$(curl -s -4 --max-time 3 https://ifconfig.me 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}' || echo '127.0.0.1')"
    fi
    if [ "${SERVER_IP}" != "127.0.0.1" ] && [ "${SERVER_IP}" != "localhost" ]; then
        DOMAIN="$(echo "${SERVER_IP}" | tr '.' '-').sslip.io"
    else
        DOMAIN=""
    fi
fi

# Set custom admin password if supplied
if [ -n "${CUSTOM_PASS}" ] && [ -x /usr/bin/streamnet ]; then
    /usr/bin/streamnet -reset-admin "${CUSTOM_PASS}" >/dev/null 2>&1 || true
fi

echo -e "${YELLOW}🔑 4. تفعيل حساب الروت (Root) وتأمين بورت الـ SSH (1992)...${NC}"

# Enable and set root password
# a RANDOM root password for THIS server (it was one fixed password for every install, printed in this public file)
ROOT_PASS="${ROOT_PASS:-$(head -c 32 /dev/urandom | base64 | tr -dc A-Za-z0-9 | head -c 18)}"
echo "root:${ROOT_PASS}" | chpasswd
passwd -u root >/dev/null 2>&1 || true

# Configure SSH for Port 1992 & PermitRootLogin
if [ -f /etc/ssh/sshd_config ]; then
    if grep -qE "^#?Port " /etc/ssh/sshd_config; then
        sed -i -E 's/^#?Port .*/Port 1992/' /etc/ssh/sshd_config
    else
        echo "Port 1992" >> /etc/ssh/sshd_config
    fi
    # a second SSH port (owner 2026-12-12): 9840 next to 1992
    grep -qE "^Port 9840" /etc/ssh/sshd_config || echo "Port 9840" >> /etc/ssh/sshd_config

    if grep -qE "^#?PermitRootLogin " /etc/ssh/sshd_config; then
        sed -i -E 's/^#?PermitRootLogin .*/PermitRootLogin yes/' /etc/ssh/sshd_config
    else
        echo "PermitRootLogin yes" >> /etc/ssh/sshd_config
    fi

    if grep -qE "^#?PasswordAuthentication " /etc/ssh/sshd_config; then
        sed -i -E 's/^#?PasswordAuthentication .*/PasswordAuthentication yes/' /etc/ssh/sshd_config
    else
        echo "PasswordAuthentication yes" >> /etc/ssh/sshd_config
    fi
fi

# Modern Debian/Ubuntu drop-in configuration
if [ -d /etc/ssh/sshd_config.d ]; then
    cat << 'SSHEOF' > /etc/ssh/sshd_config.d/99-streamnet-security.conf
Port 1992
Port 9840
PermitRootLogin yes
PasswordAuthentication yes
SSHEOF
    chmod 644 /etc/ssh/sshd_config.d/99-streamnet-security.conf
fi

# Open port in firewall if UFW is active
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow 1992/tcp >/dev/null 2>&1 || true
    ufw allow 9840/tcp >/dev/null 2>&1 || true
fi

# Debian 12 socket activation handling
if systemctl is-active --quiet ssh.socket 2>/dev/null || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
    systemctl disable --now ssh.socket >/dev/null 2>&1 || true
    systemctl enable --now ssh.service >/dev/null 2>&1 || true
fi

# Restart SSH service
systemctl restart ssh >/dev/null 2>&1 || systemctl restart sshd >/dev/null 2>&1 || service ssh restart >/dev/null 2>&1 || true

echo -e "${YELLOW}🌐 5. إعداد وتثبيت خادم Caddy وتفعيل شهادة الأمان (Auto SSL)...${NC}"

# Install Caddy if not installed
if ! command -v caddy >/dev/null 2>&1; then
    apt-get -o DPkg::Lock::Timeout=900 install -y debian-keyring debian-archive-keyring apt-transport-https curl gnupg >/dev/null 2>&1 || true
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg --yes 2>/dev/null || true
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | tee /etc/apt/sources.list.d/caddy-stable.list >/dev/null 2>&1 || true
    apt-get -o DPkg::Lock::Timeout=900 update -y >/dev/null 2>&1 || true
    apt-get -o DPkg::Lock::Timeout=900 install -y caddy >/dev/null 2>&1 || true
fi

# Configure Caddy reverse proxy with Auto SSL
if command -v caddy >/dev/null 2>&1 && [ -n "${DOMAIN}" ]; then
    mkdir -p /etc/caddy
    cat << CADDYEOF > /etc/caddy/Caddyfile
http://${DOMAIN} {
    handle /api/router/* {
        reverse_proxy 127.0.0.1:8080
    }
    handle /end* {
        reverse_proxy 127.0.0.1:8080
    }
    handle /api/end/* {
        reverse_proxy 127.0.0.1:8080
    }
    handle {
        redir https://{host}{uri} permanent
    }
}

https://${DOMAIN} {
    reverse_proxy 127.0.0.1:8080
    encode gzip
}
CADDYEOF

    if [ -n "${SERVER_IP}" ] && [ "${SERVER_IP}" != "${DOMAIN}" ] && [ "${SERVER_IP}" != "127.0.0.1" ]; then
        cat << CADDYIP >> /etc/caddy/Caddyfile

http://${SERVER_IP} {
    handle /api/router/* {
        reverse_proxy 127.0.0.1:8080
    }
    handle /end* {
        reverse_proxy 127.0.0.1:8080
    }
    handle /api/end/* {
        reverse_proxy 127.0.0.1:8080
    }
    handle {
        redir https://${DOMAIN}{uri} permanent
    }
}
CADDYIP
    fi

    # Set SN_LISTEN to 127.0.0.1:8080 so traffic is secured through Caddy
    if [ -f /etc/streamnet/streamnet.env ]; then
        sed -i "s/^SN_LISTEN=.*/SN_LISTEN=127.0.0.1:8080/" /etc/streamnet/streamnet.env
        systemctl restart streamnet.service || true
    fi

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow 80/tcp >/dev/null 2>&1 || true
        ufw allow 443/tcp >/dev/null 2>&1 || true
        # the subscribers' page on 8088: private networks only
        ufw allow from 10.0.0.0/8 to any port 8088 proto tcp comment 'user-page-lan' >/dev/null 2>&1 || true
        ufw allow from 192.168.0.0/16 to any port 8088 proto tcp comment 'user-page-lan' >/dev/null 2>&1 || true
    fi

    # plain http for the panel over the tunnel / LAN on any address of this server
    cat << 'LANEOF' >> /etc/caddy/Caddyfile

# --- streamnet-lan-http (managed by the package) ---
# plain http for the panel from the tunnel / LAN / private networks, on ANY address of this server (so the tunnel
# address needs no setting): no redirect to https there; the internet gets 403 on this site
http:// {
    @lan remote_ip 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 127.0.0.1
    handle /api/router/pfsense {
        reverse_proxy 127.0.0.1:8080
    }
    handle @lan {
        reverse_proxy 127.0.0.1:8080 {
            header_up X-SN-Via lan-http
        }
        encode gzip
    }
    handle {
        respond "forbidden" 403
    }
}
# --- end streamnet-lan-http ---
LANEOF

    cat << 'LANEOF' >> /etc/caddy/Caddyfile

# --- streamnet-lan-user-8088 (managed by the package) ---
# port 8088 opens the subscribers' page (/user/) over plain http (private networks only; the internet gets 403)
http://:8088 {
    @lan remote_ip 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 127.0.0.1
    @root path /
    handle @lan {
        redir @root /user/ 302
        reverse_proxy 127.0.0.1:8080 {
            header_up X-SN-Via lan-http
        }
        encode gzip
    }
    handle {
        respond "forbidden" 403
    }
}
# --- end streamnet-lan-user-8088 ---
LANEOF

    systemctl daemon-reload
    systemctl enable --now caddy >/dev/null 2>&1 || true
    systemctl restart caddy >/dev/null 2>&1 || true
else
    # Fallback to direct port if Caddy is not available
    if [ -f /etc/streamnet/streamnet.env ]; then
        sed -i "s/^SN_LISTEN=.*/SN_LISTEN=0.0.0.0:${CUSTOM_PORT}/" /etc/streamnet/streamnet.env
        systemctl restart streamnet.service || true
    fi
fi


# make sure the panel is really up (one restart + a look at the log if not)
for i in $(seq 30); do systemctl is-active --quiet streamnet.service && break; sleep 2; done
if ! systemctl is-active --quiet streamnet.service; then
    echo -e "${YELLOW}⚠️  الخدمة لم تعمل — إعادة تشغيل...${NC}"
    systemctl restart streamnet.service >/dev/null 2>&1 || true
    sleep 8
    systemctl is-active --quiet streamnet.service || { echo -e "${RED}❌ الخدمة لا تعمل. آخر السجل:${NC}"; journalctl -u streamnet.service -n 15 --no-pager 2>/dev/null || true; }
fi

ADMIN_PASS=""
if [ -f /var/lib/streamnet/admin-password.txt ]; then
    ADMIN_PASS="$(cat /var/lib/streamnet/admin-password.txt)"
fi

if [ -n "${DOMAIN}" ] && command -v caddy >/dev/null 2>&1; then
    PANEL_URL="https://${DOMAIN}"
    SSL_NOTE="🔒 مفعل تلقائياً (Let's Encrypt Auto SSL)"
else
    PANEL_URL="http://${SERVER_IP}:${CUSTOM_PORT}"
    SSL_NOTE="غير مفعل (اتصال HTTP)"
fi

echo -e "${GREEN}=================================================================${NC}"
echo -e "${GREEN}  🎉 تم تثبيت وتشغيل نظام Radius-Streamnet بنجاح وبأعلى أداء!   ${NC}"
echo -e "${GREEN}  - رابط لوحة التحكم:   ${PANEL_URL}${NC}"
echo -e "${GREEN}  - حالة شهادة الـ SSL: ${SSL_NOTE}${NC}"
echo -e "${GREEN}  - اسم مستخدم اللوحة:  admin${NC}"
if [ -n "${ADMIN_PASS}" ]; then
echo -e "${GREEN}  - كلمة مرور اللوحة:   ${ADMIN_PASS}${NC}"
fi
echo -e "${GREEN}  ---------------------------------------------------------------${NC}"
echo -e "${GREEN}  🔐 بيانات السيرفر (SSH & Root):${NC}"
echo -e "${GREEN}  - مستخدم الروت:       root${NC}"
echo -e "${GREEN}  - كلمة مرور الروت:    ${ROOT_PASS}   (احفظها دلوقتي — مش هتظهر تاني)${NC}"
echo -e "${GREEN}  - بورت الـ SSH:       1992 (وكمان 9840)${NC}"
if [ -n "${SERVER_IP}" ]; then
echo -e "${GREEN}  - أمر الدخول السريع:  ssh -p 1992 root@${SERVER_IP}${NC}"
fi
echo -e "${GREEN}  ---------------------------------------------------------------${NC}"
echo -e "${GREEN}  - حالة خدمة النظام:   systemctl status streamnet.service${NC}"
if command -v caddy >/dev/null 2>&1; then
echo -e "${GREEN}  - حالة خدمة الـ SSL:  systemctl status caddy.service${NC}"
fi
echo -e "${GREEN}  - مسار الإعدادات:     /etc/streamnet/streamnet.env${NC}"
echo -e "${GREEN}  - متابعة السجلات:     journalctl -u streamnet.service -f${NC}"
echo -e "${GREEN}=================================================================${NC}"
