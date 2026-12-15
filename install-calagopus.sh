set -uo pipefail

err_trap() {
    local code=$?
    echo "ERROR: uncaught failure at line $LINENO exit code $code"
    exit $code
}
trap 'err_trap' ERR

SCRIPT_NAME="install-calagopus.sh"
SCRIPT_VERSION="1.0.0"
AIO=0
DOCKER_AVAILABLE=0
METHOD=""
PACKAGE_MODE="standard"
OS_ID=""
OS_ID_LIKE=""
OS_VERSION_ID=""
OS_PRETTY_NAME=""
ARCH=""
ARCH_RAW=""
PANEL_PKG=""
APP_ENCRYPTION_KEY=""
DATABASE_URL=""

usage() {
    echo "Usage: bash $SCRIPT_NAME [--aio] [--help]"
    echo "  --aio   Deploy All-in-One package (Panel + Wings on one host)"
    echo "  --help  Show this help message"
    echo "Version: $SCRIPT_VERSION"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --aio)
            AIO=1
            shift
            ;;
        --help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: unknown option $1"
            usage
            exit 1
            ;;
    esac
done

detect_os() {
    echo "STEP: detect operating system"
    echo "CMD: cat /etc/os-release"
    if [ ! -f /etc/os-release ]; then
        echo "ERROR: /etc/os-release not found; automatic installation is not supported on this platform"
        echo "Windows: download panel-rs-x86_64-pc-windows-msvc.exe from https://github.com/calagopus/panel/releases/latest and run manually"
        echo "Configure postgresql and .env manually"
        exit 0
    fi
    OS_ID=$(grep '^ID=' /etc/os-release | head -n 1 | cut -d= -f2 | tr -d '"')
    OS_ID_LIKE=$(grep '^ID_LIKE=' /etc/os-release | head -n 1 | cut -d= -f2 | tr -d '"')
    OS_VERSION_ID=$(grep '^VERSION_ID=' /etc/os-release | head -n 1 | cut -d= -f2 | tr -d '"')
    OS_PRETTY_NAME=$(grep '^PRETTY_NAME=' /etc/os-release | head -n 1 | cut -d= -f2- | tr -d '"')
    echo "RESULT: ID=$OS_ID ID_LIKE=$OS_ID_LIKE VERSION_ID=$OS_VERSION_ID PRETTY_NAME=$OS_PRETTY_NAME"
}

detect_external_platforms() {
    echo "STEP: check external platforms"
    echo "CMD: match PRETTY_NAME against TrueNAS Unraid umbrelOS Runtipi ZimaOS Proxmox VE"
    case "$OS_PRETTY_NAME" in
        *TrueNAS*|*Unraid*|*umbrel*|*Runtipi*|*ZimaOS*|*Proxmox*)
            echo "RESULT: external platform detected: $OS_PRETTY_NAME"
            echo "Reference: https://github.com/Lumix-Team/CologopusAutoInstall/docs/external-platforms"
            echo "Installation on external platforms is not automated by this script"
            exit 0
            ;;
        *)
            echo "RESULT: not an external platform; proceeding with standard detection"
            ;;
    esac
}

detect_arch() {
    echo "STEP: detect architecture"
    echo "CMD: uname -m"
    ARCH_RAW=$(uname -m)
    case "$ARCH_RAW" in
        x86_64)
            ARCH="x86_64"
            ;;
        aarch64|arm64)
            ARCH="aarch64"
            ;;
        riscv64)
            ARCH="riscv64"
            ;;
        ppc64le)
            ARCH="ppc64le"
            ;;
        *)
            echo "ERROR: unsupported architecture $ARCH_RAW"
            exit 1
            ;;
    esac
    echo "RESULT: ARCH=$ARCH"
}

detect_docker() {
    echo "STEP: detect docker"
    echo "CMD: command -v docker && docker info"
    if command -v docker >/dev/null 2>&1; then
        if docker info >/dev/null 2>&1; then
            DOCKER_AVAILABLE=1
            echo "RESULT: docker available"
        else
            DOCKER_AVAILABLE=0
            echo "RESULT: docker command present but daemon is not running"
        fi
    else
        DOCKER_AVAILABLE=0
        echo "RESULT: docker not installed"
    fi
}

select_method() {
    echo "STEP: select installation method"
    if [ "$DOCKER_AVAILABLE" -eq 1 ]; then
        METHOD="docker"
    elif [ "$OS_ID" = "debian" ] || [ "$OS_ID" = "ubuntu" ]; then
        METHOD="apt"
    elif [ "$OS_ID" = "fedora" ] || [ "$OS_ID" = "rhel" ] || [ "$OS_ID" = "centos" ]; then
        METHOD="rpm"
    elif [ "$OS_ID" = "alpine" ]; then
        METHOD="apk"
    elif [ "$OS_ID" = "arch" ]; then
        METHOD="aur"
    else
        METHOD="binary"
    fi
    if [ "$AIO" -eq 1 ]; then
        PACKAGE_MODE="aio"
    elif [ -t 0 ]; then
        echo "Interactive: choose package type (1) standard panel (2) all-in-one panel+wings"
        read -r aio_choice
        if [ "$aio_choice" = "2" ]; then
            PACKAGE_MODE="aio"
        else
            PACKAGE_MODE="standard"
        fi
    else
        PACKAGE_MODE="standard"
    fi
    echo "RESULT: METHOD=$METHOD PACKAGE_MODE=$PACKAGE_MODE"
}

check_requirements() {
    echo "STEP: check hardware requirements"
    echo "CMD: free -m && df -h /"
    RAM_MB=$(free -m | awk '/Mem:/ {print $2}')
    DISK_FREE_GB=$(df -h / | awk 'NR==2 {print $4}' | tr -d 'G')
    echo "RESULT: RAM=${RAM_MB:-0} MB disk_free=${DISK_FREE_GB:-0} GB"
    if [ "${RAM_MB:-0}" -lt 512 ]; then
        echo "WARNING: RAM below minimum 512 MB; installation may fail"
    fi
}

generate_encryption_key() {
    echo "STEP: generate APP_ENCRYPTION_KEY"
    echo "CMD: openssl rand -hex 32"
    if command -v openssl >/dev/null 2>&1; then
        APP_ENCRYPTION_KEY=$(openssl rand -hex 32)
    else
        APP_ENCRYPTION_KEY=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
    fi
    echo "RESULT: APP_ENCRYPTION_KEY generated"
}

pg_run() {
    if command -v sudo >/dev/null 2>&1; then
        sudo -u postgres "$@"
    else
        su postgres -c "$(printf '%q ' "$@")"
    fi
}

setup_database_and_env() {
    echo "STEP: create postgresql user and database"
    echo "CMD: createuser calagopus"
    pg_run createuser calagopus || true
    echo "CMD: createdb -O calagopus calagopus"
    pg_run createdb -O calagopus calagopus || true
    echo "RESULT: postgresql user and database ready"

    generate_encryption_key
    DATABASE_URL="postgresql://calagopus:calagopus@localhost:5432/calagopus"
    echo "STEP: write /etc/calagopus/.env"
    echo "CMD: install -d /etc/calagopus && cp /usr/share/$PANEL_PKG/.env.example /etc/calagopus/.env"
    install -d /etc/calagopus
    cp "/usr/share/$PANEL_PKG/.env.example" /etc/calagopus/.env
    sed -i "s/^APP_ENCRYPTION_KEY=.*/APP_ENCRYPTION_KEY=$APP_ENCRYPTION_KEY/" /etc/calagopus/.env
    sed -i "s#^DATABASE_URL=.*#DATABASE_URL=$DATABASE_URL#" /etc/calagopus/.env
    echo "RESULT: /etc/calagopus/.env configured"

    echo "STEP: run service install"
    echo "CMD: calagopus-panel service-install"
    calagopus-panel service-install
    echo "RESULT: service installed"
}

install_docker() {
    echo "STEP: install method docker"
    if [ "$DOCKER_AVAILABLE" -eq 0 ]; then
        echo "STEP: install docker"
        echo "CMD: curl -fsSL https://get.docker.com | sh"
        if command -v curl >/dev/null 2>&1; then
            curl -fsSL https://get.docker.com | sh
        else
            echo "ERROR: curl not available; cannot install docker"
            exit 1
        fi
        if ! docker info >/dev/null 2>&1; then
            echo "ERROR: docker daemon is not running after installation"
            exit 1
        fi
        echo "RESULT: docker installed and running"
    fi

    echo "STEP: download compose file"
    if [ "$PACKAGE_MODE" = "aio" ]; then
        COMPOSE_FILE="compose.aio.yml"
    else
        COMPOSE_FILE="compose.yml"
    fi
    COMPOSE_URL="https://raw.githubusercontent.com/Lumix-Team/CologopusAutoInstall/main/$COMPOSE_FILE"
    echo "CMD: curl -fsSL $COMPOSE_URL -o $COMPOSE_FILE"
    curl -fsSL "$COMPOSE_URL" -o "$COMPOSE_FILE"
    echo "RESULT: downloaded $COMPOSE_FILE"

    echo "STEP: generate encryption key and update compose file"
    generate_encryption_key
    echo "CMD: sed -i s/CHANGEME/$APP_ENCRYPTION_KEY/g $COMPOSE_FILE"
    sed -i "s/CHANGEME/$APP_ENCRYPTION_KEY/g" "$COMPOSE_FILE"
    echo "RESULT: APP_ENCRYPTION_KEY replaced in $COMPOSE_FILE"

    echo "STEP: start services"
    echo "CMD: docker compose -f $COMPOSE_FILE up -d"
    docker compose -f "$COMPOSE_FILE" up -d
    echo "RESULT: services started"

    echo "STEP: get panel address"
    echo "CMD: hostname -I"
    PANEL_IP=$(hostname -I | awk '{print $1}')
    if [ -z "$PANEL_IP" ]; then
        echo "CMD: ip route get 1"
        PANEL_IP=$(ip route get 1 2>/dev/null | awk '{print $7; exit}')
    fi
    if [ -z "$PANEL_IP" ]; then
        PANEL_IP="localhost"
    fi
    echo "RESULT: panel available at http://$PANEL_IP:8000"
}

install_apt() {
    echo "STEP: install method apt (debian ubuntu)"
    echo "CMD: apt-get update"
    apt-get update
    echo "RESULT: apt-get update completed"

    echo "STEP: install postgresql-18 and valkey"
    echo "CMD: apt-get install -y postgresql-18 valkey"
    apt-get install -y postgresql-18 valkey
    echo "RESULT: postgresql-18 and valkey installed"

    echo "STEP: add calagopus gpg key and repository"
    echo "CMD: curl -fsSL https://repo.calagopus.org/gpg.key | gpg --dearmor -o /usr/share/keyrings/calagopus.gpg"
    curl -fsSL https://repo.calagopus.org/gpg.key | gpg --dearmor -o /usr/share/keyrings/calagopus.gpg
    echo "deb [signed-by=/usr/share/keyrings/calagopus.gpg] https://repo.calagopus.org/apt $OS_ID $OS_VERSION_ID main" > /etc/apt/sources.list.d/calagopus.list
    echo "CMD: apt-get update"
    apt-get update
    echo "RESULT: calagopus repository added"

    echo "STEP: install calagopus panel package"
    if [ "$PACKAGE_MODE" = "aio" ]; then
        PANEL_PKG="calagopus-panel-aio"
    else
        PANEL_PKG="calagopus-panel"
    fi
    echo "CMD: apt-get install -y $PANEL_PKG"
    apt-get install -y "$PANEL_PKG"
    echo "RESULT: $PANEL_PKG installed"

    setup_database_and_env
}

install_rpm() {
    echo "STEP: install method rpm (rhel fedora)"
    if command -v dnf >/dev/null 2>&1; then
        PKG_MGR="dnf"
    else
        PKG_MGR="yum"
    fi
    echo "STEP: add postgresql repository"
    echo "CMD: $PKG_MGR install -y https://download.postgresql.org/pub/repos/yum/reporpms/EL-9-x86_64/pgdg-redhat-repo-latest.noarch.rpm"
    $PKG_MGR install -y https://download.postgresql.org/pub/repos/yum/reporpms/EL-9-x86_64/pgdg-redhat-repo-latest.noarch.rpm || true
    echo "STEP: install postgresql18-server and valkey"
    echo "CMD: $PKG_MGR install -y postgresql18-server valkey"
    $PKG_MGR install -y postgresql18-server valkey
    echo "RESULT: postgresql18-server and valkey installed"

    echo "STEP: add calagopus rpm repository"
    echo "CMD: rpm --import https://repo.calagopus.org/gpg.key"
    rpm --import https://repo.calagopus.org/gpg.key || true
    echo "CMD: write /etc/yum.repos.d/calagopus.repo"
    printf '[calagopus]\nname=Calagopus\nbaseurl=https://repo.calagopus.org/rpm/%s/%s\nenabled=1\ngpgcheck=1\n' "$OS_VERSION_ID" "$ARCH" > /etc/yum.repos.d/calagopus.repo

    if [ "$PACKAGE_MODE" = "aio" ]; then
        PANEL_PKG="calagopus-panel-aio"
    else
        PANEL_PKG="calagopus-panel"
    fi
    echo "CMD: $PKG_MGR install -y $PANEL_PKG"
    $PKG_MGR install -y "$PANEL_PKG"
    echo "RESULT: $PANEL_PKG installed"

    setup_database_and_env
}

install_apk() {
    echo "STEP: install method apk (alpine)"
    echo "CMD: apk update"
    apk update
    echo "CMD: apk add postgresql valkey"
    apk add postgresql valkey
    echo "RESULT: postgresql and valkey installed"

    echo "STEP: add calagopus apk repository"
    echo "CMD: echo https://repo.calagopus.org/apk/$OS_VERSION_ID/main >> /etc/apk/repositories"
    echo "https://repo.calagopus.org/apk/$OS_VERSION_ID/main" >> /etc/apk/repositories
    echo "CMD: apk update"
    apk update
    echo "RESULT: calagopus apk repository added"

    if [ "$PACKAGE_MODE" = "aio" ]; then
        PANEL_PKG="calagopus-panel-aio"
    else
        PANEL_PKG="calagopus-panel"
    fi
    echo "CMD: apk add $PANEL_PKG"
    apk add "$PANEL_PKG"
    echo "RESULT: $PANEL_PKG installed"

    setup_database_and_env
}

install_aur() {
    echo "STEP: install method aur (arch linux)"
    echo "CMD: pacman -Sy --needed --noconfirm postgresql valkey base-devel git"
    pacman -Sy --needed --noconfirm postgresql valkey base-devel git
    echo "RESULT: postgresql valkey base-devel git installed"

    echo "STEP: initialize postgresql database"
    echo "CMD: postgresql-setup initdb"
    postgresql-setup initdb || initdb -D /var/lib/postgres/data || true
    echo "CMD: systemctl enable --now postgresql"
    systemctl enable --now postgresql || true
    echo "RESULT: postgresql initialized"

    echo "STEP: ensure aur helper yay or paru"
    if command -v yay >/dev/null 2>&1; then
        AUR_HELPER="yay"
    elif command -v paru >/dev/null 2>&1; then
        AUR_HELPER="paru"
    else
        echo "CMD: install yay from aur"
        AUR_TMP=$(mktemp -d)
        git clone https://aur.archlinux.org/yay-bin.git "$AUR_TMP/yay"
        (cd "$AUR_TMP/yay" && makepkg -si --noconfirm)
        AUR_HELPER="yay"
        rm -rf "$AUR_TMP"
    fi
    echo "RESULT: aur helper $AUR_HELPER ready"

    if [ "$PACKAGE_MODE" = "aio" ]; then
        PANEL_PKG="calagopus-panel-aio-bin"
    else
        PANEL_PKG="calagopus-panel-bin"
    fi
    echo "CMD: $AUR_HELPER -S --needed --noconfirm $PANEL_PKG"
    $AUR_HELPER -S --needed --noconfirm "$PANEL_PKG"
    echo "RESULT: $PANEL_PKG installed"

    setup_database_and_env
}

install_binary() {
    echo "STEP: install method binary (fallback)"
    case "$ARCH" in
        x86_64) BIN_ARCH="x86_64" ;;
        aarch64) BIN_ARCH="aarch64" ;;
        riscv64) BIN_ARCH="riscv64" ;;
        ppc64le) BIN_ARCH="ppc64le" ;;
    esac
    BIN_NAME="panel-rs-${BIN_ARCH}-linux"
    echo "STEP: fetch latest release from github"
    echo "CMD: curl -s https://api.github.com/repos/calagopus/panel/releases/latest"
    LATEST_RELEASE=$(curl -s https://api.github.com/repos/calagopus/panel/releases/latest || echo "{}")
    echo "RESULT: $LATEST_RELEASE"
    echo "STEP: download binary"
    echo "CMD: curl -fsSL https://github.com/calagopus/panel/releases/latest/download/$BIN_NAME -o /usr/local/bin/calagopus-panel"
    curl -fsSL "https://github.com/calagopus/panel/releases/latest/download/$BIN_NAME" -o /usr/local/bin/calagopus-panel
    chmod +x /usr/local/bin/calagopus-panel
    echo "RESULT: installed /usr/local/bin/calagopus-panel"
    echo "STEP: manual setup instructions"
    echo "RESULT: install postgresql and valkey manually create calagopus user and database create /etc/calagopus/.env with APP_ENCRYPTION_KEY and DATABASE_URL then run calagopus-panel service-install"
}

main() {
    detect_os
    detect_external_platforms
    detect_arch
    detect_docker
    select_method
    check_requirements
    case "$METHOD" in
        docker)
            install_docker
            ;;
        apt)
            install_apt
            ;;
        rpm)
            install_rpm
            ;;
        apk)
            install_apk
            ;;
        aur)
            install_aur
            ;;
        binary)
            install_binary
            ;;
        *)
            echo "ERROR: unknown installation method $METHOD"
            exit 1
            ;;
    esac
    echo "INSTALLATION COMPLETE"
}

main "$@"
