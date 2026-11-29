#!/bin/sh
set -eu

# Ensure sbin directories are in PATH (handles `su` without `-` on Debian/Ubuntu)
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
export PATH

SYSCTL_CONF_DIR="/etc/sysctl.d"
SYSCTL_FILE="${SYSCTL_CONF_DIR}/99-bbr-high-bdp.conf"
MODULES_LOAD_DIR="/etc/modules-load.d"
MODULES_LOAD_FILE="${MODULES_LOAD_DIR}/99-bbr.conf"
LEGACY_MODULES_FILE="/etc/modules"
MAIN_SYSCTL_CONF="/etc/sysctl.conf"

SSHD_CONF="/etc/ssh/sshd_config"
SSHD_CONF_DIR="/etc/ssh/sshd_config.d"
SSH_OPT_BEGIN="# BEGIN vps-optimize managed SSH settings"
SSH_OPT_END="# END vps-optimize managed SSH settings"

TTY_ECHO_DISABLED=0
CHOSEN_SSH_PORT=""
SSH_PORT_CHANGED=0

# Color helpers (only when stdout is a TTY)
if [ -t 1 ]; then
    C_GREEN='\033[0;32m'
    C_YELLOW='\033[1;33m'
    C_RED='\033[0;31m'
    C_BLUE='\033[0;34m'
    C_CYAN='\033[0;36m'
    C_RESET='\033[0m'
else
    C_GREEN=''
    C_YELLOW=''
    C_RED=''
    C_BLUE=''
    C_CYAN=''
    C_RESET=''
fi

cleanup_tty() {
    if [ "$TTY_ECHO_DISABLED" -eq 1 ]; then
        stty echo </dev/tty 2>/dev/null || stty echo 2>/dev/null || true
        TTY_ECHO_DISABLED=0
    fi
}
trap cleanup_tty EXIT INT TERM

log_info() {
    printf "%b[INFO]%b %s\n" "$C_BLUE" "$C_RESET" "$1"
}

log_ok() {
    printf "%b[ OK ]%b %s\n" "$C_GREEN" "$C_RESET" "$1"
}

log_warn() {
    printf "%b[WARN]%b %s\n" "$C_YELLOW" "$C_RESET" "$1" >&2
}

log_err() {
    printf "%b[ERR ]%b %s\n" "$C_RED" "$C_RESET" "$1" >&2
}

log_section() {
    printf "\n%b========== %s ==========%b\n" "$C_CYAN" "$1" "$C_RESET"
}

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

One-click VPS usability & network optimization script:
  1. Check/unlock root account and interactively set root password
  2. Configure SSH (allow pubkey, root login, password auth, custom port)
  3. Check firewall and optionally open all ports
  4. Enable BBR + High-BDP TCP sysctl tuning

Options:
  --network-only  Skip interactive usability steps (root/SSH/firewall), run BBR + High-BDP only
  --uninstall     Remove generated BBR high-BDP sysctl and module-load configs
  -h, --help      Show this help message
EOF
}

# Read a line from /dev/tty when available (supports `curl ... | sh`), fallback to stdin
prompt_read() {
    prompt_msg="$1"
    printf "%s" "$prompt_msg" >/dev/tty 2>/dev/null || printf "%s" "$prompt_msg"
    if [ -r /dev/tty ] && sh -c ': </dev/tty' 2>/dev/null; then
        IFS= read -r PROMPT_REPLY </dev/tty || PROMPT_REPLY=""
    else
        IFS= read -r PROMPT_REPLY || PROMPT_REPLY=""
    fi
}

prompt_read_secret() {
    prompt_msg="$1"
    printf "%s" "$prompt_msg" >/dev/tty 2>/dev/null || printf "%s" "$prompt_msg"
    if [ -r /dev/tty ] && sh -c ': </dev/tty' 2>/dev/null; then
        TTY_ECHO_DISABLED=1
        stty -echo </dev/tty 2>/dev/null || true
        IFS= read -r PROMPT_REPLY </dev/tty || PROMPT_REPLY=""
        stty echo </dev/tty 2>/dev/null || true
        TTY_ECHO_DISABLED=0
        printf "\n" >/dev/tty 2>/dev/null || printf "\n"
    else
        stty -echo 2>/dev/null || true
        IFS= read -r PROMPT_REPLY || PROMPT_REPLY=""
        stty echo 2>/dev/null || true
        printf "\n"
    fi
}

require_linux_and_root() {
    OS_TYPE=$(uname -s 2>/dev/null || echo "Unknown")
    if [ "$OS_TYPE" != "Linux" ]; then
        log_err "Unsupported OS: ${OS_TYPE}. This script only supports Linux."
        exit 1
    fi

    if [ "$(id -u)" -ne 0 ]; then
        log_err "This script must be run as root (try: sudo $0)."
        exit 1
    fi
}

detect_distro() {
    DISTRO_ID="unknown"
    DISTRO_LIKE=""
    DISTRO_NAME="Unknown Linux"
    DISTRO_FAMILY="unknown"

    if [ -r /etc/os-release ]; then
        DISTRO_ID=$(awk -F= '$1=="ID"{gsub(/"/,"",$2); print tolower($2); exit}' /etc/os-release 2>/dev/null || echo "unknown")
        DISTRO_LIKE=$(awk -F= '$1=="ID_LIKE"{gsub(/"/,"",$2); print tolower($2); exit}' /etc/os-release 2>/dev/null || echo "")
        DISTRO_NAME=$(awk -F= '$1=="PRETTY_NAME"{gsub(/"/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null || echo "Linux")
    elif [ -r /etc/alpine-release ]; then
        DISTRO_ID="alpine"
        DISTRO_NAME="Alpine Linux $(cat /etc/alpine-release 2>/dev/null || true)"
    elif [ -r /etc/redhat-release ]; then
        DISTRO_ID="rhel"
        DISTRO_NAME=$(cat /etc/redhat-release 2>/dev/null || echo "Red Hat")
    elif [ -r /etc/debian_version ]; then
        DISTRO_ID="debian"
        DISTRO_NAME="Debian $(cat /etc/debian_version 2>/dev/null || true)"
    fi

    case " ${DISTRO_ID} ${DISTRO_LIKE} " in
        *" alpine "*)
            DISTRO_FAMILY="alpine"
            ;;
        *" debian "*|*" ubuntu "*)
            DISTRO_FAMILY="debian"
            ;;
        *" rhel "*|*" centos "*|*" rocky "*|*" almalinux "*|*" fedora "*|*" ol "*|*" amzn "*)
            DISTRO_FAMILY="rhel"
            ;;
        *" arch "*|*" manjaro "*)
            DISTRO_FAMILY="arch"
            ;;
        *" suse "*|*" opensuse "*|*" sles "*)
            DISTRO_FAMILY="suse"
            ;;
        *)
            DISTRO_FAMILY="other"
            ;;
    esac
}

detect_virt() {
    VIRT_TYPE="none"
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        VIRT_TYPE=$(systemd-detect-virt 2>/dev/null || echo "unknown")
    elif [ -f /proc/user_beancounters ]; then
        VIRT_TYPE="openvz"
    elif [ -f /.dockerenv ] || [ -f /run/.containerenv ]; then
        VIRT_TYPE="container"
    fi
}

# ==============================================================================
# Step 1: Root Account & Password Setup
# ==============================================================================
setup_root_account() {
    log_section "1/4 检查并配置 root 用户与密码"

    ROOT_SHELL=$(awk -F: '$1=="root"{print $7; exit}' /etc/passwd 2>/dev/null || echo "")
    SHADOW_FIELD=""
    if [ -r /etc/shadow ]; then
        SHADOW_FIELD=$(awk -F: '$1=="root"{print $2; exit}' /etc/shadow 2>/dev/null || echo "")
    fi

    ROOT_SHELL_OK=1
    case "$ROOT_SHELL" in
        ""|*"nologin"*|*"false"*)
            ROOT_SHELL_OK=0
            ;;
    esac

    ROOT_PASS_STATE="unknown"
    ROOT_LOCKED=0
    case "$SHADOW_FIELD" in
        "" )
            ROOT_PASS_STATE="未设置密码（空）"
            ROOT_LOCKED=1
            ;;
        "!"|"!!"|"*"|"!*"|"x")
            ROOT_PASS_STATE="未设置密码或已锁定 (${SHADOW_FIELD})"
            ROOT_LOCKED=1
            ;;
        "!"*)
            ROOT_PASS_STATE="账户已锁定（但存在旧哈希）"
            ROOT_LOCKED=1
            ;;
        *)
            ROOT_PASS_STATE="已设置密码"
            ;;
    esac

    log_info "root 登录 Shell: ${ROOT_SHELL:-未知}"
    log_info "root 密码状态  : ${ROOT_PASS_STATE}"

    # Ensure root has a usable interactive shell
    if [ "$ROOT_SHELL_OK" -eq 0 ]; then
        TARGET_SHELL="/bin/sh"
        if [ -x /bin/bash ]; then
            TARGET_SHELL="/bin/bash"
        elif [ -x /bin/ash ]; then
            TARGET_SHELL="/bin/ash"
        fi

        if command -v usermod >/dev/null 2>&1; then
            usermod -s "$TARGET_SHELL" root
        else
            TMP_PASSWD="/etc/passwd.tmp.$$"
            awk -F: -v OFS=: -v sh="$TARGET_SHELL" '$1=="root"{$7=sh} {print}' /etc/passwd > "$TMP_PASSWD"
            mv "$TMP_PASSWD" /etc/passwd
        fi
        log_ok "已将 root 登录 Shell 修复为: ${TARGET_SHELL}"
    fi

    if [ "$ROOT_LOCKED" -eq 1 ]; then
        log_warn "当前 root 用户未设置密码或处于锁定状态，必须设置一个新的 root 密码以启用。"
    fi

    while :; do
        if [ "$ROOT_LOCKED" -eq 1 ]; then
            prompt_read_secret "请输入新的 root 密码（输入时不可见）: "
            PASS1="$PROMPT_REPLY"
            if [ -z "$PASS1" ]; then
                log_warn "密码不能为空，请重新输入。"
                continue
            fi
        else
            prompt_read_secret "请输入新的 root 密码（输入时不可见，直接回车跳过保持当前密码）: "
            PASS1="$PROMPT_REPLY"
            if [ -z "$PASS1" ]; then
                log_info "已保留当前 root 密码。"
                break
            fi
        fi

        prompt_read_secret "请再次输入确认 root 密码: "
        PASS2="$PROMPT_REPLY"
        if [ "$PASS1" != "$PASS2" ]; then
            log_warn "两次输入的密码不一致，请重试。"
            continue
        fi

        if command -v chpasswd >/dev/null 2>&1; then
            printf 'root:%s\n' "$PASS1" | chpasswd
        elif command -v passwd >/dev/null 2>&1; then
            printf '%s\n%s\n' "$PASS1" "$PASS1" | passwd root >/dev/null
        else
            log_err "系统缺少 chpasswd 与 passwd 命令，无法修改 root 密码。"
            exit 1
        fi

        # Ensure account is unlocked in shadow/usermod if needed
        if command -v usermod >/dev/null 2>&1; then
            usermod -U root >/dev/null 2>&1 || true
        elif command -v passwd >/dev/null 2>&1; then
            passwd -u root >/dev/null 2>&1 || true
        fi

        PASS1=""
        PASS2=""
        log_ok "root 密码修改成功，root 账户已可用。"
        break
    done
}

# ==============================================================================
# Step 2: SSH Configuration
# ==============================================================================
get_current_ssh_port() {
    detected_port=""
    if command -v sshd >/dev/null 2>&1; then
        detected_port=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}' || true)
    fi
    if [ -z "$detected_port" ] && [ -r "$SSHD_CONF" ]; then
        detected_port=$(awk 'tolower($1)=="port" && $2 ~ /^[0-9]+$/ {print $2; exit}' "$SSHD_CONF" 2>/dev/null || true)
    fi
    echo "${detected_port:-22}"
}

backup_file_once() {
    target="$1"
    ts="$2"
    if [ -f "$target" ]; then
        cp "$target" "${target}.bak.${ts}"
    fi
}

configure_ubuntu_ssh_socket() {
    new_port="$1"
    if ! command -v systemctl >/dev/null 2>&1; then
        return 0
    fi

    if systemctl list-unit-files ssh.socket >/dev/null 2>&1 || systemctl is-active ssh.socket >/dev/null 2>&1; then
        SOCKET_ACTIVE=0
        if systemctl is-enabled ssh.socket >/dev/null 2>&1 || systemctl is-active ssh.socket >/dev/null 2>&1; then
            SOCKET_ACTIVE=1
        fi
        if [ "$SOCKET_ACTIVE" -eq 1 ]; then
            mkdir -p /etc/systemd/system/ssh.socket.d
            cat > /etc/systemd/system/ssh.socket.d/override.conf <<EOF
[Socket]
ListenStream=
ListenStream=${new_port}
EOF
            systemctl daemon-reload
            systemctl restart ssh.socket
            log_ok "已更新 systemd ssh.socket 监听端口为 ${new_port}"
        fi
    fi
}

configure_selinux_ssh_port() {
    new_port="$1"
    if [ "$new_port" = "22" ]; then
        return 0
    fi
    if command -v getenforce >/dev/null 2>&1; then
        se_state=$(getenforce 2>/dev/null || echo "Disabled")
        if [ "$se_state" = "Enforcing" ] || [ "$se_state" = "Permissive" ]; then
            if command -v semanage >/dev/null 2>&1; then
                if semanage port -l 2>/dev/null | grep -E '^ssh_port_t[[:space:]]' | grep -qw "$new_port"; then
                    log_info "SELinux ssh_port_t 已包含端口 ${new_port}。"
                else
                    semanage port -a -t ssh_port_t -p tcp "$new_port" 2>/dev/null \
                        || semanage port -m -t ssh_port_t -p tcp "$new_port" 2>/dev/null \
                        || log_warn "SELinux 添加 ssh_port_t 端口 ${new_port} 失败，可能导致 sshd 无法绑定端口。"
                    log_ok "已为 SELinux ssh_port_t 放行端口 ${new_port}"
                fi
            else
                log_warn "检测到 SELinux (${se_state}) 且未安装 semanage (policycoreutils-python-utils)；若 sshd 启动失败请安装后放行端口 ${new_port}。"
            fi
        fi
    fi
}

restart_ssh_service() {
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl list-unit-files ssh.service >/dev/null 2>&1 || systemctl is-active ssh >/dev/null 2>&1; then
            systemctl restart ssh && return 0
        fi
        if systemctl list-unit-files sshd.service >/dev/null 2>&1 || systemctl is-active sshd >/dev/null 2>&1; then
            systemctl restart sshd && return 0
        fi
    fi
    if command -v rc-service >/dev/null 2>&1; then
        rc-service sshd restart && return 0
    fi
    if command -v service >/dev/null 2>&1; then
        service ssh restart >/dev/null 2>&1 && return 0
        service sshd restart >/dev/null 2>&1 && return 0
    fi
    if [ -x /etc/init.d/sshd ]; then
        /etc/init.d/sshd restart && return 0
    fi
    if [ -x /etc/init.d/ssh ]; then
        /etc/init.d/ssh restart && return 0
    fi
    return 1
}

setup_ssh() {
    log_section "2/4 检查并配置 SSH（公钥/root/密码登录与端口）"

    if [ ! -f "$SSHD_CONF" ] || ! command -v sshd >/dev/null 2>&1; then
        log_warn "未检测到 OpenSSH Server (${SSHD_CONF} 或 sshd 不存在)，跳过 SSH 配置。"
        return 0
    fi

    CURRENT_PORT=$(get_current_ssh_port)
    CUR_PUBKEY=$(sshd -T 2>/dev/null | awk '$1=="pubkeyauthentication"{print $2; exit}' || echo "unknown")
    CUR_ROOT=$(sshd -T 2>/dev/null | awk '$1=="permitrootlogin"{print $2; exit}' || echo "unknown")
    CUR_PASS=$(sshd -T 2>/dev/null | awk '$1=="passwordauthentication"{print $2; exit}' || echo "unknown")

    log_info "当前 SSH 配置 -> Port: ${CURRENT_PORT}, PubkeyAuthentication: ${CUR_PUBKEY}, PermitRootLogin: ${CUR_ROOT}, PasswordAuthentication: ${CUR_PASS}"

    while :; do
        prompt_read "请输入要设置的 SSH 端口 [1-65535，直接回车保持 ${CURRENT_PORT}]: "
        INPUT_PORT="$PROMPT_REPLY"
        if [ -z "$INPUT_PORT" ]; then
            CHOSEN_SSH_PORT="$CURRENT_PORT"
            break
        fi
        case "$INPUT_PORT" in
            *[!0-9]*)
                log_warn "端口必须是 1-65535 的纯数字。"
                continue
                ;;
        esac
        if [ "$INPUT_PORT" -lt 1 ] || [ "$INPUT_PORT" -gt 65535 ]; then
            log_warn "端口范围必须在 1 到 65535 之间。"
            continue
        fi
        CHOSEN_SSH_PORT="$INPUT_PORT"
        break
    done

    if [ "$CHOSEN_SSH_PORT" != "$CURRENT_PORT" ]; then
        SSH_PORT_CHANGED=1
    fi

    BACKUP_TS=$(date +%Y%m%d%H%M%S)
    backup_file_once "$SSHD_CONF" "$BACKUP_TS"

    # Strip previous managed block and comment out conflicting active global directives
    # Placing the managed block at the very TOP avoids Match-block scoping issues
    # and takes precedence over Include drop-ins (OpenSSH uses first-match-wins).
    TMP_SSHD="${SSHD_CONF}.tmp.$$"
    awk -v begin="$SSH_OPT_BEGIN" -v end="$SSH_OPT_END" '
        BEGIN { in_managed = 0; in_match = 0 }
        $0 == begin { in_managed = 1; next }
        $0 == end { in_managed = 0; next }
        in_managed == 1 { next }
        tolower($1) == "match" { in_match = 1; print; next }
        in_match == 0 && tolower($1) ~ /^(port|pubkeyauthentication|permitrootlogin|passwordauthentication)$/ {
            print "# [disabled by vps-optimize] " $0
            next
        }
        { print }
    ' "$SSHD_CONF" > "$TMP_SSHD"

    FINAL_SSHD="${SSHD_CONF}.final.$$"
    {
        printf "%s\n" "$SSH_OPT_BEGIN"
        printf "Port %s\n" "$CHOSEN_SSH_PORT"
        printf "PubkeyAuthentication yes\n"
        printf "PermitRootLogin yes\n"
        printf "PasswordAuthentication yes\n"
        printf "%s\n\n" "$SSH_OPT_END"
        cat "$TMP_SSHD"
    } > "$FINAL_SSHD"
    rm -f "$TMP_SSHD"
    mv "$FINAL_SSHD" "$SSHD_CONF"

    # Comment out active `Port` in drop-in files as well because `Port` is additive in OpenSSH
    if [ -d "$SSHD_CONF_DIR" ]; then
        for f in "$SSHD_CONF_DIR"/*.conf; do
            [ -f "$f" ] || continue
            if awk 'tolower($1)=="port"{found=1} END{exit !found}' "$f" 2>/dev/null; then
                backup_file_once "$f" "$BACKUP_TS"
                TMP_DROP="${f}.tmp.$$"
                awk 'tolower($1)=="port"{print "# [disabled by vps-optimize] " $0; next} {print}' "$f" > "$TMP_DROP"
                mv "$TMP_DROP" "$f"
            fi
        done
    fi

    # Validate sshd config before restarting
    if ! sshd -t >/dev/null 2>&1; then
        log_err "sshd 配置校验失败，正在自动回滚配置以避免断连！"
        cp "${SSHD_CONF}.bak.${BACKUP_TS}" "$SSHD_CONF"
        if [ -d "$SSHD_CONF_DIR" ]; then
            for f in "$SSHD_CONF_DIR"/*.conf.bak."${BACKUP_TS}"; do
                [ -f "$f" ] || continue
                orig="${f%.bak."${BACKUP_TS}"}"
                cp "$f" "$orig"
            done
        fi
        sshd -t || true
        exit 1
    fi

    configure_selinux_ssh_port "$CHOSEN_SSH_PORT"
    configure_ubuntu_ssh_socket "$CHOSEN_SSH_PORT"

    if restart_ssh_service; then
        log_ok "SSH 配置已更新并重启服务（Port=${CHOSEN_SSH_PORT}, Pubkey=yes, Root=yes, Password=yes）。"
    else
        log_warn "SSH 配置已写入且语法校验通过，但未能自动重启 sshd 服务，请手动重启。"
    fi
}

# ==============================================================================
# Step 3: Firewall Check & Open All Ports Option
# ==============================================================================
detect_firewalls() {
    HAS_UFW=0
    UFW_ACTIVE=0
    if command -v ufw >/dev/null 2>&1; then
        HAS_UFW=1
        if ufw status 2>/dev/null | grep -qi "Status: active"; then
            UFW_ACTIVE=1
        fi
    fi

    HAS_FIREWALLD=0
    FIREWALLD_ACTIVE=0
    if command -v firewall-cmd >/dev/null 2>&1; then
        HAS_FIREWALLD=1
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active firewalld >/dev/null 2>&1; then
            FIREWALLD_ACTIVE=1
        elif firewall-cmd --state >/dev/null 2>&1; then
            FIREWALLD_ACTIVE=1
        fi
    fi

    HAS_NFT=0
    NFT_SERVICE_ACTIVE=0
    if command -v nft >/dev/null 2>&1; then
        HAS_NFT=1
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active nftables >/dev/null 2>&1; then
            NFT_SERVICE_ACTIVE=1
        fi
    fi

    HAS_IPTABLES=0
    if command -v iptables >/dev/null 2>&1; then
        HAS_IPTABLES=1
    fi

    DOCKER_RUNNING=0
    if command -v docker >/dev/null 2>&1 && [ -S /var/run/docker.sock ]; then
        DOCKER_RUNNING=1
    fi
}

allow_ssh_port_in_active_firewalls() {
    port="$1"
    [ -n "$port" ] || return 0

    if [ "$UFW_ACTIVE" -eq 1 ]; then
        ufw allow "${port}/tcp" >/dev/null 2>&1 || true
        log_ok "已在 UFW 中放行 SSH 端口 ${port}/tcp"
    fi

    if [ "$FIREWALLD_ACTIVE" -eq 1 ]; then
        firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
        log_ok "已在 firewalld 中放行 SSH 端口 ${port}/tcp"
    fi

    if [ "$HAS_IPTABLES" -eq 1 ]; then
        if iptables -L INPUT -n 2>/dev/null | grep -Eq 'DROP|REJECT'; then
            if ! iptables -C INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1; then
                iptables -I INPUT 1 -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1 || true
                log_ok "已在 iptables INPUT 链放行 SSH 端口 ${port}/tcp"
            fi
        fi
    fi
}

open_all_ports_firewall() {
    if [ "$UFW_ACTIVE" -eq 1 ]; then
        ufw --force disable >/dev/null 2>&1 || true
        log_ok "已禁用 UFW 防火墙。"
    fi

    if [ "$FIREWALLD_ACTIVE" -eq 1 ]; then
        if command -v systemctl >/dev/null 2>&1; then
            systemctl stop firewalld >/dev/null 2>&1 || true
            systemctl disable firewalld >/dev/null 2>&1 || true
        fi
        log_ok "已停止并禁用 firewalld 服务。"
    fi

    if [ "$NFT_SERVICE_ACTIVE" -eq 1 ]; then
        if command -v systemctl >/dev/null 2>&1; then
            systemctl stop nftables >/dev/null 2>&1 || true
            systemctl disable nftables >/dev/null 2>&1 || true
        fi
        if [ "$DOCKER_RUNNING" -eq 0 ]; then
            nft flush ruleset >/dev/null 2>&1 || true
        fi
        log_ok "已停止并禁用 nftables 服务。"
    fi

    if [ "$HAS_IPTABLES" -eq 1 ]; then
        iptables -P INPUT ACCEPT >/dev/null 2>&1 || true
        iptables -P OUTPUT ACCEPT >/dev/null 2>&1 || true
        iptables -F INPUT >/dev/null 2>&1 || true
        iptables -F OUTPUT >/dev/null 2>&1 || true
        if [ "$DOCKER_RUNNING" -eq 0 ]; then
            iptables -P FORWARD ACCEPT >/dev/null 2>&1 || true
            iptables -F FORWARD >/dev/null 2>&1 || true
        else
            log_info "检测到 Docker 正在运行，已保留 FORWARD/DOCKER 链规则以免影响容器网络。"
        fi
        log_ok "已将 iptables (IPv4) INPUT/OUTPUT 策略设为 ACCEPT 并清空拦截规则。"
    fi

    if command -v ip6tables >/dev/null 2>&1; then
        ip6tables -P INPUT ACCEPT >/dev/null 2>&1 || true
        ip6tables -P OUTPUT ACCEPT >/dev/null 2>&1 || true
        ip6tables -F INPUT >/dev/null 2>&1 || true
        ip6tables -F OUTPUT >/dev/null 2>&1 || true
        if [ "$DOCKER_RUNNING" -eq 0 ]; then
            ip6tables -P FORWARD ACCEPT >/dev/null 2>&1 || true
            ip6tables -F FORWARD >/dev/null 2>&1 || true
        fi
        log_ok "已将 ip6tables (IPv6) INPUT/OUTPUT 策略设为 ACCEPT 并清空拦截规则。"
    fi

    # Persist cleared iptables if netfilter-persistent is installed (common on Oracle Cloud Ubuntu/Debian)
    if command -v netfilter-persistent >/dev/null 2>&1; then
        netfilter-persistent save >/dev/null 2>&1 || true
    fi
}

setup_firewall() {
    log_section "3/4 检查防火墙配置"
    detect_firewalls

    FW_SUMMARY=""
    [ "$HAS_UFW" -eq 1 ] && FW_SUMMARY="${FW_SUMMARY} ufw($( [ "$UFW_ACTIVE" -eq 1 ] && echo active || echo inactive ))"
    [ "$HAS_FIREWALLD" -eq 1 ] && FW_SUMMARY="${FW_SUMMARY} firewalld($( [ "$FIREWALLD_ACTIVE" -eq 1 ] && echo active || echo inactive ))"
    [ "$HAS_NFT" -eq 1 ] && FW_SUMMARY="${FW_SUMMARY} nftables($( [ "$NFT_SERVICE_ACTIVE" -eq 1 ] && echo active || echo inactive ))"
    [ "$HAS_IPTABLES" -eq 1 ] && FW_SUMMARY="${FW_SUMMARY} iptables(present)"

    log_info "检测到防火墙组件:${FW_SUMMARY:- 无}"

    if [ "$HAS_IPTABLES" -eq 1 ]; then
        if iptables -L INPUT -n 2>/dev/null | grep -Eq 'DROP|REJECT'; then
            log_warn "检测到 iptables INPUT 链存在 DROP/REJECT 规则（Oracle Cloud 等默认镜像常见）。"
        fi
    fi

    prompt_read "是否开放所有端口（关闭防火墙拦截 / 放行全部入站与出站端口）？[y/N]: "
    case "$PROMPT_REPLY" in
        y|Y|yes|YES)
            open_all_ports_firewall
            log_ok "已完成所有端口放行。"
            ;;
        *)
            log_info "保留当前防火墙策略，未开放所有端口。"
            if [ -n "$CHOSEN_SSH_PORT" ]; then
                allow_ssh_port_in_active_firewalls "$CHOSEN_SSH_PORT"
            fi
            ;;
    esac
}

# ==============================================================================
# Step 4: BBR + High-BDP Network Optimization
# ==============================================================================
detect_kernel_and_memory() {
    if [ ! -d /proc/sys/net/ipv4 ]; then
        log_err "/proc/sys/net/ipv4 does not exist. Cannot configure TCP sysctl parameters."
        exit 1
    fi

    if [ ! -w /proc/sys/net/ipv4/tcp_congestion_control ] && [ ! -w /proc/sys/net/core/somaxconn ]; then
        log_err "/proc/sys appears read-only (virtualization: ${VIRT_TYPE})."
        log_err "Container environments such as OpenVZ or unprivileged LXC/Docker cannot tune host kernel TCP parameters."
        exit 1
    fi

    KERNEL_REL=$(uname -r)
    KERNEL_MAJOR=$(echo "$KERNEL_REL" | awk -F'[.-]' '{print ($1+0)}')
    KERNEL_MINOR=$(echo "$KERNEL_REL" | awk -F'[.-]' '{print ($2+0)}')

    BBR_KERNEL_OK=0
    if [ "$KERNEL_MAJOR" -gt 4 ] || { [ "$KERNEL_MAJOR" -eq 4 ] && [ "$KERNEL_MINOR" -ge 9 ]; }; then
        BBR_KERNEL_OK=1
    fi

    MEM_MB=0
    if [ -r /proc/meminfo ]; then
        MEM_KB=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)
        MEM_MB=$((MEM_KB / 1024))
    fi

    if [ "$MEM_MB" -gt 0 ] && [ "$MEM_MB" -lt 512 ]; then
        BUF_MAX=16777216
        BUF_LABEL="16 MiB (capped for ${MEM_MB} MiB RAM)"
    else
        BUF_MAX=33554432
        BUF_LABEL="32 MiB"
    fi
}

try_load_module() {
    mod="$1"
    if command -v modprobe >/dev/null 2>&1; then
        modprobe "$mod" >/dev/null 2>&1 || true
    fi
}

persist_module() {
    mod="$1"
    if [ -d "$MODULES_LOAD_DIR" ]; then
        touch "$MODULES_LOAD_FILE"
        if ! grep -qx "$mod" "$MODULES_LOAD_FILE" 2>/dev/null; then
            echo "$mod" >> "$MODULES_LOAD_FILE"
        fi
    elif [ -f "$LEGACY_MODULES_FILE" ] || [ "$DISTRO_FAMILY" = "debian" ] || [ "$DISTRO_FAMILY" = "alpine" ]; then
        touch "$LEGACY_MODULES_FILE"
        if ! grep -qx "$mod" "$LEGACY_MODULES_FILE" 2>/dev/null; then
            echo "$mod" >> "$LEGACY_MODULES_FILE"
        fi
    else
        mkdir -p "$MODULES_LOAD_DIR"
        echo "$mod" > "$MODULES_LOAD_FILE"
    fi
}

is_bbr_available() {
    if [ -r /proc/sys/net/ipv4/tcp_available_congestion_control ]; then
        grep -qw "bbr" /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null && return 0
    fi
    return 1
}

select_qdisc() {
    try_load_module "sch_fq"
    if sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1; then
        CHOSEN_QDISC="fq"
        return 0
    fi

    try_load_module "sch_fq_codel"
    if sysctl -w net.core.default_qdisc=fq_codel >/dev/null 2>&1; then
        CHOSEN_QDISC="fq_codel"
        log_warn "qdisc 'fq' is unavailable on this kernel; falling back to 'fq_codel'."
        if [ "$DISTRO_FAMILY" = "rhel" ]; then
            log_warn "On RHEL/CentOS/Rocky/Alma, installing 'kernel-modules-extra' usually provides sch_fq."
        fi
        return 0
    fi

    CHOSEN_QDISC=""
    log_warn "Neither 'fq' nor 'fq_codel' qdisc could be enabled; keeping system default qdisc."
    return 1
}

comment_out_sysctl_conflicts() {
    if [ ! -f "$MAIN_SYSCTL_CONF" ]; then
        return 0
    fi

    CONFLICT_REGEX='^[[:space:]]*(net\.core\.default_qdisc|net\.ipv4\.tcp_congestion_control|net\.core\.rmem_max|net\.core\.wmem_max|net\.core\.rmem_default|net\.core\.wmem_default|net\.core\.netdev_max_backlog|net\.core\.somaxconn|net\.ipv4\.tcp_rmem|net\.ipv4\.tcp_wmem|net\.ipv4\.tcp_slow_start_after_idle|net\.ipv4\.tcp_mtu_probing|net\.ipv4\.tcp_fastopen|net\.ipv4\.tcp_tw_reuse|net\.ipv4\.tcp_fin_timeout|net\.ipv4\.tcp_keepalive_time|net\.ipv4\.tcp_notsent_lowat)[[:space:]]*='

    if grep -Eq "$CONFLICT_REGEX" "$MAIN_SYSCTL_CONF" 2>/dev/null; then
        BACKUP_FILE="${MAIN_SYSCTL_CONF}.bak.$(date +%Y%m%d%H%M%S)"
        cp "$MAIN_SYSCTL_CONF" "$BACKUP_FILE"
        TMP_SYSCTL="${MAIN_SYSCTL_CONF}.tmp.$$"
        CONFLICT_REGEX="$CONFLICT_REGEX" awk '
            BEGIN { re = ENVIRON["CONFLICT_REGEX"] }
            $0 ~ re { print "# [disabled by vps-optimize] " $0; next }
            { print }
        ' "$MAIN_SYSCTL_CONF" > "$TMP_SYSCTL"
        mv "$TMP_SYSCTL" "$MAIN_SYSCTL_CONF"
        log_warn "Commented out conflicting settings in ${MAIN_SYSCTL_CONF} (backup: ${BACKUP_FILE})."
    fi
}

append_sysctl_if_supported() {
    key="$1"
    val="$2"
    proc_path="/proc/sys/$(echo "$key" | tr '.' '/')"
    if [ -e "$proc_path" ]; then
        printf "%s = %s\n" "$key" "$val" >> "$TMP_CONF"
    else
        log_warn "Skipping unsupported kernel parameter: ${key}"
    fi
}

apply_sysctl() {
    if sysctl --help 2>&1 | grep -q -- '--system'; then
        sysctl --system >/dev/null
    else
        sysctl -p "$SYSCTL_FILE" >/dev/null
        if [ "$DISTRO_FAMILY" = "alpine" ] && command -v rc-update >/dev/null 2>&1; then
            rc-update add sysctl default >/dev/null 2>&1 || true
        fi
    fi
}

read_sysctl_val() {
    key="$1"
    proc_path="/proc/sys/$(echo "$key" | tr '.' '/')"
    if [ -r "$proc_path" ]; then
        cat "$proc_path"
    else
        echo "N/A"
    fi
}

setup_network_bbr() {
    log_section "4/4 优化网络性能 (BBR + High-BDP)"

    detect_kernel_and_memory
    log_info "Kernel: ${KERNEL_REL} | RAM: ${MEM_MB} MiB | Max Buffer: ${BUF_LABEL}"

    BBR_ENABLED=0
    if [ "$BBR_KERNEL_OK" -eq 1 ]; then
        try_load_module "tcp_bbr"
        if is_bbr_available; then
            BBR_ENABLED=1
            persist_module "tcp_bbr"
            log_ok "tcp_bbr is available in kernel."
        else
            log_warn "Kernel is >= 4.9 (${KERNEL_REL}), but 'bbr' is not available in tcp_available_congestion_control."
            log_warn "Skipping BBR congestion control; other high-BDP TCP optimizations will still be applied."
        fi
    else
        log_warn "Kernel ${KERNEL_REL} is older than 4.9 and does not support BBR."
        log_warn "Skipping BBR congestion control; other high-BDP TCP optimizations will still be applied."
    fi

    select_qdisc || true
    if [ "$CHOSEN_QDISC" = "fq" ]; then
        if grep -qw "^sch_fq" /proc/modules 2>/dev/null; then
            persist_module "sch_fq"
        fi
    fi

    comment_out_sysctl_conflicts

    mkdir -p "$SYSCTL_CONF_DIR"
    TMP_CONF="${SYSCTL_FILE}.tmp.$$"
    cat > "$TMP_CONF" <<EOF
# Generated by vps_optimize.sh
# Distro: ${DISTRO_NAME} | Kernel: ${KERNEL_REL}
EOF

    if [ -n "$CHOSEN_QDISC" ]; then
        append_sysctl_if_supported "net.core.default_qdisc" "$CHOSEN_QDISC"
    fi
    if [ "$BBR_ENABLED" -eq 1 ]; then
        append_sysctl_if_supported "net.ipv4.tcp_congestion_control" "bbr"
    fi

    append_sysctl_if_supported "net.core.rmem_max" "$BUF_MAX"
    append_sysctl_if_supported "net.core.wmem_max" "$BUF_MAX"
    append_sysctl_if_supported "net.core.rmem_default" "262144"
    append_sysctl_if_supported "net.core.wmem_default" "262144"
    append_sysctl_if_supported "net.core.netdev_max_backlog" "16384"
    append_sysctl_if_supported "net.core.somaxconn" "8192"
    append_sysctl_if_supported "net.ipv4.tcp_rmem" "4096 131072 ${BUF_MAX}"
    append_sysctl_if_supported "net.ipv4.tcp_wmem" "4096 65536 ${BUF_MAX}"
    append_sysctl_if_supported "net.ipv4.tcp_slow_start_after_idle" "0"
    append_sysctl_if_supported "net.ipv4.tcp_mtu_probing" "1"
    append_sysctl_if_supported "net.ipv4.tcp_fastopen" "3"
    append_sysctl_if_supported "net.ipv4.tcp_tw_reuse" "1"
    append_sysctl_if_supported "net.ipv4.tcp_fin_timeout" "15"
    append_sysctl_if_supported "net.ipv4.tcp_keepalive_time" "600"
    append_sysctl_if_supported "net.ipv4.tcp_notsent_lowat" "16384"

    chmod 0644 "$TMP_CONF"
    mv "$TMP_CONF" "$SYSCTL_FILE"
    log_ok "Wrote ${SYSCTL_FILE}"

    apply_sysctl
    log_ok "Applied sysctl parameters."

    ACTIVE_CC=$(read_sysctl_val "net.ipv4.tcp_congestion_control")
    ACTIVE_QDISC=$(read_sysctl_val "net.core.default_qdisc")
    ACTIVE_RMEM_MAX=$(read_sysctl_val "net.core.rmem_max")
    ACTIVE_WMEM_MAX=$(read_sysctl_val "net.core.wmem_max")
    ACTIVE_LOWAT=$(read_sysctl_val "net.ipv4.tcp_notsent_lowat")

    echo "--------------------------------------------------"
    printf "tcp_congestion_control : %s\n" "$ACTIVE_CC"
    printf "default_qdisc          : %s\n" "$ACTIVE_QDISC"
    printf "rmem_max / wmem_max    : %s / %s\n" "$ACTIVE_RMEM_MAX" "$ACTIVE_WMEM_MAX"
    printf "tcp_notsent_lowat      : %s\n" "$ACTIVE_LOWAT"
    echo "--------------------------------------------------"

    if [ "$BBR_ENABLED" -eq 1 ] && [ "$ACTIVE_CC" = "bbr" ]; then
        log_ok "BBR + High-BDP optimization is active and persistent."
    elif [ "$BBR_ENABLED" -eq 1 ]; then
        log_warn "BBR was configured, but active tcp_congestion_control is '${ACTIVE_CC}'. Check /etc/sysctl.d/ for higher-priority files."
    else
        log_warn "High-BDP TCP optimization applied (without BBR)."
    fi
}

do_uninstall() {
    require_linux_and_root
    removed=0
    if [ -f "$SYSCTL_FILE" ]; then
        rm -f "$SYSCTL_FILE"
        log_ok "Removed ${SYSCTL_FILE}"
        removed=1
    fi
    if [ -f "$MODULES_LOAD_FILE" ]; then
        rm -f "$MODULES_LOAD_FILE"
        log_ok "Removed ${MODULES_LOAD_FILE}"
        removed=1
    fi
    if [ "$removed" -eq 0 ]; then
        log_info "No generated BBR high-BDP configuration files found."
    else
        if sysctl --help 2>&1 | grep -q -- '--system'; then
            sysctl --system >/dev/null || true
        elif [ -f "$MAIN_SYSCTL_CONF" ]; then
            sysctl -p "$MAIN_SYSCTL_CONF" >/dev/null || true
        fi
        log_info "Reloaded system sysctl configuration. Note: SSH/firewall/root changes are preserved."
    fi
    exit 0
}

main() {
    NETWORK_ONLY=0
    case "${1:-}" in
        -h|--help)
            usage
            exit 0
            ;;
        --uninstall)
            do_uninstall
            ;;
        --network-only)
            NETWORK_ONLY=1
            ;;
        "")
            ;;
        *)
            log_err "Unknown option: $1"
            usage
            exit 1
            ;;
    esac

    require_linux_and_root
    detect_distro
    detect_virt

    log_info "Distro: ${DISTRO_NAME} (family: ${DISTRO_FAMILY}) | Virtualization: ${VIRT_TYPE}"

    if [ "$NETWORK_ONLY" -eq 0 ]; then
        setup_root_account
        setup_ssh
        setup_firewall
    fi

    setup_network_bbr

    if [ "$SSH_PORT_CHANGED" -eq 1 ]; then
        echo ""
        log_warn "提醒：SSH 端口已修改为 ${CHOSEN_SSH_PORT}，请勿立即关闭当前会话，建议新开一个终端验证连接成功后再退出！"
    fi
}

main "$@"
