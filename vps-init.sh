#!/bin/sh
#===============================================================================
# vps-init.sh - VPS 初始化脚本
#
# 支持: Debian / Ubuntu / Alpine / Rocky / AlmaLinux / CentOS / Fedora /
#       Oracle Linux / Arch / openSUSE 等主流发行版(自动识别)
#
# 功能:
#   1. 修改主机名(同步 /etc/hostname、/etc/hosts、systemd / OpenRC)
#   2. 写入 SSH 公钥(支持多条、文件、URL), 可选创建管理员用户
#   3. 关闭 SSH 密码登录、关闭 root 密码登录(保留密钥登录)
#
# 用法:
#   sh vps-init.sh                                              # 交互式
#   sh vps-init.sh -H myvps -k "ssh-ed25519 AAAA... me@pc" -y
#   sh vps-init.sh -H myvps -f ~/.ssh/id_ed25519.pub -u deploy -y
#   sh vps-init.sh -H myvps -r https://example.com/key.pub -y
#   sh vps-init.sh -n -H myvps -f ~/.ssh/id_ed25519.pub         # 只预览
#
# 安全设计:
#   * 改动 sshd 配置前自动备份为 <文件>.bak.vps-init.<时间戳>
#   * 只有确认存在可用公钥时才关闭密码登录, 避免把自己锁在服务器外
#   * 修改后用 sshd -t / sshd -T 校验配置, 失败会自动回滚
#   * 建议保留当前 SSH 会话, 另开终端用密钥登录成功后再断开
#===============================================================================
set -eu

APP_NAME="vps-init"
VERSION="1.1.1"

NEW_HOSTNAME=""
KEYS=""
ADMIN_USER=""
PERMIT_ROOT="prohibit-password"
ASSUME_YES=0
DRY_RUN=0
FORCE=0
SKIP_HOSTNAME=0
SKIP_SSH=0

STAMP=$(date +%Y%m%d-%H%M%S 2>/dev/null || echo 0)
SSHD_CONFIG="/etc/ssh/sshd_config"
SSHD_DROPIN_DIR="/etc/ssh/sshd_config.d"
SSHD_DROPIN="$SSHD_DROPIN_DIR/00-vps-init.conf"
BACKUP_SUFFIX=".bak.vps-init.$STAMP"

SSHD_BIN=""
INIT="unknown"
OS_ID="unknown"
OS_NAME="unknown"
OS_VERSION=""
OS_FAMILY="unknown"

if [ -t 1 ]; then
    C_RED=$(printf '\033[31m')
    C_GRN=$(printf '\033[32m')
    C_YEL=$(printf '\033[33m')
    C_BLU=$(printf '\033[36m')
    C_END=$(printf '\033[0m')
else
    C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_END=""
fi

info() { printf '%s[*]%s %s\n' "$C_BLU" "$C_END" "$*"; }
ok()   { printf '%s[+]%s %s\n' "$C_GRN" "$C_END" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_YEL" "$C_END" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$C_RED" "$C_END" "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
vps-init.sh - VPS 初始化脚本(修改主机名 / 写入 SSH 公钥 / 关闭密码登录)

用法:
  sh vps-init.sh [选项]

选项:
  -H, --hostname NAME   设置主机名(短名或 FQDN)
  -k, --key KEY         直接给出公钥内容, 可重复
  -f, --key-file FILE   从文件读取公钥, 可重复
  -r, --key-url URL     从 URL 拉取公钥, 可重复
  -u, --user NAME       创建/使用管理员用户(自动加 sudo/wheel, 免密 sudo)
  -p, --permit-root MOD root 登录方式: yes | prohibit-password | no
                        默认 prohibit-password(允许密钥, 禁止密码)
  -y, --yes             非交互模式, 自动确认
  -n, --dry-run         只打印计划, 不做任何修改
      --force           未检测到公钥时仍强制关闭密码登录(危险)
      --no-hostname     不修改主机名
      --no-ssh          不做 SSH 加固
  -h, --help            显示本帮助

示例:
  sh vps-init.sh -H myvps -k "ssh-ed25519 AAAA... me@pc" -y
  sh vps-init.sh -H myvps -f /root/id_ed25519.pub -u deploy -y
  sh vps-init.sh -H myvps -r https://example.com/key.pub -y
  sh vps-init.sh -n -H myvps -f /root/id_ed25519.pub   # 只预览

说明:
  * 未提供公钥时, 只有系统已存在可用公钥才会关闭密码登录
  * -u 创建的用户默认配置免密 sudo (NOPASSWD), 密码保持锁定
  * 所有改动基于密钥, 建议先 -n 预览, 执行后另开终端验证登录
EOF
}

have_tty() {
    ( : < /dev/tty ) 2>/dev/null
}

ask() {
    __label=$1
    __default=${2-}
    printf '%s' "$__label" >&2
    if [ -n "$__default" ]; then
        printf ' [%s]' "$__default" >&2
    fi
    printf ': ' >&2
    if have_tty; then
        IFS= read -r __ans < /dev/tty || __ans=""
    else
        IFS= read -r __ans || __ans=""
    fi
    if [ -z "$__ans" ]; then
        __ans=$__default
    fi
    printf '%s' "$__ans"
}

confirm() {
    if [ "$ASSUME_YES" -eq 1 ]; then
        return 0
    fi
    if ! have_tty && [ ! -t 0 ]; then
        return 1
    fi
    printf '%s [y/N]: ' "$1" >&2
    if have_tty; then
        IFS= read -r __c < /dev/tty || __c=""
    else
        IFS= read -r __c || __c=""
    fi
    case "$__c" in
        y|Y|yes|YES|Yes) return 0 ;;
        *) return 1 ;;
    esac
}
detect_os() {
    __like=""
    if [ -r /etc/os-release ]; then
        ID=""; ID_LIKE=""; NAME=""; PRETTY_NAME=""; VERSION_ID=""
        . /etc/os-release
        OS_ID=${ID:-unknown}
        OS_NAME=${PRETTY_NAME:-${NAME:-$OS_ID}}
        OS_VERSION=${VERSION_ID:-}
        __like=${ID_LIKE:-}
    elif [ -r /etc/alpine-release ]; then
        OS_ID=alpine
        OS_NAME="Alpine Linux"
        OS_VERSION=$(cat /etc/alpine-release 2>/dev/null || true)
    elif [ -r /etc/redhat-release ]; then
        OS_ID=rhel
        OS_NAME=$(cat /etc/redhat-release 2>/dev/null || echo "Red Hat")
        __like=fedora
    elif [ -r /etc/debian_version ]; then
        OS_ID=debian
        OS_NAME="Debian GNU/Linux"
        OS_VERSION=$(cat /etc/debian_version 2>/dev/null || true)
    else
        OS_ID=unknown
        OS_NAME=$(uname -s 2>/dev/null || echo unknown)
    fi

    case "$OS_ID" in
        debian|ubuntu|linuxmint|pop|elementary|zorin|kali|raspbian|devuan|neon|mx)
            OS_FAMILY=debian ;;
        alpine)
            OS_FAMILY=alpine ;;
        rocky|almalinux|centos|rhel|ol|oracle|fedora|cloudlinux|virtuozzo|scientific|amzn|alinux|anolis|openeuler)
            OS_FAMILY=rhel ;;
        arch|manjaro|endeavouros|garuda)
            OS_FAMILY=arch ;;
        opensuse*|sles|suse|sled)
            OS_FAMILY=suse ;;
        *)
            OS_FAMILY=unknown ;;
    esac

    if [ "$OS_FAMILY" = "unknown" ] && [ -n "$__like" ]; then
        case " $__like " in
            *debian*|*ubuntu*) OS_FAMILY=debian ;;
            *rhel*|*fedora*|*centos*) OS_FAMILY=rhel ;;
            *suse*) OS_FAMILY=suse ;;
            *alpine*) OS_FAMILY=alpine ;;
            *arch*) OS_FAMILY=arch ;;
        esac
    fi
}

detect_init() {
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        INIT=systemd
    elif command -v rc-service >/dev/null 2>&1 && [ -d /etc/runlevels ]; then
        INIT=openrc
    elif command -v service >/dev/null 2>&1; then
        INIT=sysv
    else
        INIT=unknown
    fi
}

find_sshd() {
    __cand=$(command -v sshd 2>/dev/null || true)
    for __p in "$__cand" /usr/sbin/sshd /usr/local/sbin/sshd; do
        if [ -n "$__p" ] && [ -x "$__p" ]; then
            SSHD_BIN=$__p
            return 0
        fi
    done
    return 1
}

current_hostname() {
    __hn=$(hostname 2>/dev/null || true)
    if [ -z "$__hn" ] && [ -r /etc/hostname ]; then
        __hn=$(cat /etc/hostname 2>/dev/null || true)
    fi
    printf '%s' "$__hn"
}

valid_hostname() {
    __h=$1
    __len=${#__h}
    if [ "$__len" -lt 1 ] || [ "$__len" -gt 253 ]; then
        return 1
    fi
    case "$__h" in
        *[!A-Za-z0-9.-]*|.*|*.|*..*) return 1 ;;
    esac
    __oldifs=$IFS
    IFS=.
    for __label in $__h; do
        if [ -z "$__label" ] || [ ${#__label} -gt 63 ]; then
            IFS=$__oldifs
            return 1
        fi
        case "$__label" in
            -*|*-) IFS=$__oldifs; return 1 ;;
        esac
    done
    IFS=$__oldifs
    return 0
}

valid_username() {
    __u=$1
    case "$__u" in
        ""|*[!A-Za-z0-9_-]*) return 1 ;;
    esac
    case "$__u" in
        [0-9-]*) return 1 ;;
    esac
    if [ ${#__u} -gt 32 ]; then
        return 1
    fi
    return 0
}

trim() {
    printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

add_key_lines() {
    while IFS= read -r __line; do
        __line=$(trim "$__line")
        case "$__line" in
            ""|\#*) continue ;;
        esac
        if [ -z "$KEYS" ]; then
            KEYS=$__line
        else
            KEYS="$KEYS
$__line"
        fi
    done <<__VPS_KEYS__
$1
__VPS_KEYS__
    return 0
}

fetch_url() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --max-time 20 "$1" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T 20 -O - "$1" 2>/dev/null
    else
        return 1
    fi
}

is_valid_key() {
    set -- $1
    if [ $# -lt 2 ]; then
        return 1
    fi
    __kt=$1
    __kb=$2
    case "$__kt" in
        ssh-ed25519|ssh-rsa|ssh-dss|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521)
            ;;
        sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)
            ;;
        ssh-ed25519-cert-v01@openssh.com|ssh-rsa-cert-v01@openssh.com|ecdsa-sha2-nistp256-cert-v01@openssh.com)
            ;;
        *)
            return 1 ;;
    esac
    case "$__kb" in
        *[!A-Za-z0-9+/=]*) return 1 ;;
    esac
    if [ ${#__kb} -lt 20 ]; then
        return 1
    fi
    return 0
}

key_fingerprint() {
    if command -v ssh-keygen >/dev/null 2>&1; then
        __tmp=$(mktemp 2>/dev/null || true)
        if [ -n "$__tmp" ]; then
            printf '%s\n' "$1" > "$__tmp"
            __fp=$(ssh-keygen -l -f "$__tmp" 2>/dev/null || true)
            rm -f "$__tmp"
            printf '%s' "$__fp"
        fi
    fi
}
backup_file() {
    __f=$1
    if [ ! -e "$__f" ]; then
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        return 0
    fi
    __b="$__f$BACKUP_SUFFIX"
    cp -a "$__f" "$__b" 2>/dev/null || cp "$__f" "$__b" || die "备份 $__f 失败"
    info "已备份: $__f -> $__b"
    return 0
}

update_hosts() {
    __new=$1
    __old=$2
    __old_full=${3:-}
    if [ ! -f /etc/hosts ]; then
        : > /etc/hosts || die "无法创建 /etc/hosts"
    fi
    __tmp=$(mktemp 2>/dev/null) || die "mktemp 失败"
    awk -v os="$__old" -v of="$__old_full" -v ns="$__new" '
        {
            if ($1 ~ /^#/) { print; next }
            if (os != "" && os != "localhost") {
                for (i = 2; i <= NF; i++) {
                    if ($i == os || (of != "" && $i == of)) $i = ns
                }
            }
            print
        }
    ' /etc/hosts > "$__tmp" || { rm -f "$__tmp"; warn "处理 /etc/hosts 失败, 跳过"; return 0; }

    if awk -v h="$__new" '{ for (i = 2; i <= NF; i++) if ($i == h) f = 1 } END { exit(f ? 0 : 1) }' "$__tmp"; then
        :
    else
        printf '127.0.1.1\t%s\n' "$__new" >> "$__tmp"
    fi

    backup_file /etc/hosts
    if cat "$__tmp" > /etc/hosts 2>/dev/null; then
        ok "/etc/hosts 已同步"
    else
        warn "写入 /etc/hosts 失败"
    fi
    rm -f "$__tmp"
    return 0
}

apply_hostname() {
    __new=$1
    __short=${__new%%.*}
    __old=$(current_hostname)
    __old_short=${__old%%.*}

    if [ "$__new" = "$__old" ]; then
        info "主机名已经是 $__new, 跳过"
        return 0
    fi

    info "修改主机名: ${__old:-未知} -> $__new"
    backup_file /etc/hostname
    printf '%s\n' "$__new" > /etc/hostname || die "写入 /etc/hostname 失败"
    chmod 644 /etc/hostname 2>/dev/null || true

    case "$INIT" in
        systemd)
            if command -v hostnamectl >/dev/null 2>&1 && hostnamectl set-hostname "$__new" 2>/dev/null; then
                :
            elif hostname "$__new" 2>/dev/null; then
                :
            else
                warn "无法立即切换主机名, 将在重启后生效"
            fi
            ;;
        openrc)
            hostname "$__new" 2>/dev/null || hostname -F /etc/hostname 2>/dev/null || warn "无法立即切换主机名"
            if [ -x /etc/init.d/hostname ]; then
                rc-update add hostname default >/dev/null 2>&1 || true
            fi
            ;;
        *)
            hostname "$__new" 2>/dev/null || warn "无法立即切换主机名"
            ;;
    esac

    update_hosts "$__short" "$__old_short" "$__old"
    ok "主机名已设置为 $__new"
    return 0
}
user_home() {
    awk -F: -v u="$1" '$1 == u { print $6; exit }' /etc/passwd
}

user_ids() {
    awk -F: -v u="$1" '$1 == u { print $3 " " $4; exit }' /etc/passwd
}

selinux_restore() {
    __path=$1
    if command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled 2>/dev/null; then
        if command -v restorecon >/dev/null 2>&1; then
            restorecon "$__path" >/dev/null 2>&1 || true
        fi
    fi
    return 0
}

selinux_fix() {
    __path=$1
    if command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled 2>/dev/null; then
        if command -v restorecon >/dev/null 2>&1; then
            restorecon -R "$__path" >/dev/null 2>&1 || true
        elif command -v chcon >/dev/null 2>&1; then
            chcon -R -t ssh_home_t "$__path" >/dev/null 2>&1 || true
        fi
    fi
    return 0
}

ensure_sudo() {
    if command -v sudo >/dev/null 2>&1; then
        return 0
    fi
    info "系统未安装 sudo, 尝试安装..."
    case "$OS_FAMILY" in
        debian)
            apt-get update -qq >/dev/null 2>&1 || true
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq sudo >/dev/null 2>&1 || return 1
            ;;
        rhel)
            (dnf -y install sudo || yum -y install sudo) >/dev/null 2>&1 || return 1
            ;;
        alpine)
            apk add --no-cache sudo >/dev/null 2>&1 || return 1
            ;;
        *)
            return 1 ;;
    esac
    command -v sudo >/dev/null 2>&1
}

ensure_admin_user() {
    __name=$1
    if id "$__name" >/dev/null 2>&1; then
        info "用户 $__name 已存在, 直接使用"
        return 0
    fi

    info "创建管理员用户 $__name"
    case "$OS_FAMILY" in
        debian)
            useradd -m -s /bin/bash "$__name" 2>/dev/null || die "创建用户 $__name 失败"
            if getent group sudo >/dev/null 2>&1; then
                usermod -aG sudo "$__name" 2>/dev/null || true
            fi
            ;;
        rhel)
            useradd -m -s /bin/bash "$__name" || die "创建用户 $__name 失败"
            usermod -aG wheel "$__name" 2>/dev/null || true
            ;;
        alpine)
            adduser -D -s /bin/ash -h "/home/$__name" "$__name" || die "创建用户 $__name 失败"
            addgroup "$__name" wheel >/dev/null 2>&1 || true
            ;;
        arch)
            useradd -m -s /bin/bash "$__name" || die "创建用户 $__name 失败"
            usermod -aG wheel "$__name" 2>/dev/null || true
            ;;
        suse)
            useradd -m -s /bin/bash "$__name" || die "创建用户 $__name 失败"
            usermod -aG wheel "$__name" 2>/dev/null || true
            ;;
        *)
            useradd -m -s /bin/sh "$__name" || die "创建用户 $__name 失败"
            ;;
    esac

    passwd -l "$__name" >/dev/null 2>&1 || true
    ok "用户 $__name 已创建(密码已锁定, 仅允许密钥登录)"
    return 0
}

setup_sudoers() {
    __name=$1
    if ! ensure_sudo; then
        warn "sudo 不可用, 跳过 sudo 配置; 请手动安装并授权 $__name"
        return 0
    fi
    case "$OS_FAMILY" in
        debian) usermod -aG sudo "$__name" >/dev/null 2>&1 || true ;;
        rhel|arch|suse) usermod -aG wheel "$__name" >/dev/null 2>&1 || true ;;
        alpine) addgroup "$__name" wheel >/dev/null 2>&1 || true ;;
    esac
    if [ -d /etc/sudoers.d ]; then
        __f="/etc/sudoers.d/90-vps-init-$__name"
        printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$__name" > "$__f" || { warn "写入 $__f 失败"; return 0; }
        chmod 440 "$__f" 2>/dev/null || true
        if command -v visudo >/dev/null 2>&1; then
            if ! visudo -cf "$__f" >/dev/null 2>&1; then
                rm -f "$__f"
                warn "sudoers 校验失败, 已移除 $__f"
                return 0
            fi
        fi
        ok "已配置 $__name 免密 sudo ($__f)"
    else
        warn "/etc/sudoers.d 不存在, 请手动授权 sudo"
    fi
    return 0
}

key_present() {
    __body=$(printf '%s' "$1" | awk '{ print $1 " " $2 }')
    if [ -z "$__body" ]; then
        return 1
    fi
    awk -v b="$__body" 'index($0, b) == 1 { f = 1 } END { exit(f ? 0 : 1) }' "$2" 2>/dev/null
}

install_key_for_user() {
    __user=$1
    __key=$2
    case "$__key" in
        ssh-rsa\ *)
            warn "检测到 ssh-rsa 公钥: 现代客户端会用 rsa-sha2 签名, 通常仍可登录; 建议后续换成 ed25519 更安全"
            ;;
    esac
    __home=$(user_home "$__user")
    if [ -z "$__home" ] || [ "$__home" = "/" ] || [ ! -d "$__home" ]; then
        warn "用户 $__user 的家目录无效, 跳过写入公钥"
        return 1
    fi

    __sshdir="$__home/.ssh"
    __ak="$__sshdir/authorized_keys"
    __ids=$(user_ids "$__user")
    __uid=${__ids% *}
    __gid=${__ids#* }

    mkdir -p "$__sshdir" || { warn "创建 $__sshdir 失败"; return 1; }
    chmod 700 "$__sshdir" 2>/dev/null || true
    if [ ! -e "$__ak" ]; then
        : > "$__ak" || { warn "创建 $__ak 失败"; return 1; }
    fi

    if key_present "$__key" "$__ak"; then
        info "公钥已存在于 $__ak, 跳过"
    else
        printf '%s\n' "$__key" >> "$__ak" || { warn "写入 $__ak 失败"; return 1; }
        ok "公钥已写入 $__ak"
    fi
    __fp=$(key_fingerprint "$__key")
    if [ -n "$__fp" ]; then
        info "  指纹: $__fp"
    fi

    chmod 600 "$__ak" 2>/dev/null || true
    chmod go-w "$__home" 2>/dev/null || true
    if [ -n "$__uid" ] && [ -n "$__gid" ]; then
        chown -R "$__uid:$__gid" "$__sshdir" 2>/dev/null || true
    fi
    selinux_fix "$__sshdir"
    return 0
}

install_keys_for_user() {
    __user=$1
    while IFS= read -r __k; do
        case "$__k" in
            ""|\#*) continue ;;
        esac
        if ! is_valid_key "$__k"; then
            warn "跳过无效公钥: $(printf '%s' "$__k" | cut -c1-40)..."
            continue
        fi
        install_key_for_user "$__user" "$__k" || true
    done <<__VPS_KEYS__
$KEYS
__VPS_KEYS__
    return 0
}

count_installed_keys() {
    __user=$1
    __home=$(user_home "$__user")
    if [ -z "$__home" ] || [ ! -f "$__home/.ssh/authorized_keys" ]; then
        printf '0'
        return 0
    fi
    __n=$(grep -cE '^(ssh-ed25519|ssh-rsa|ssh-dss|ecdsa-sha2-|sk-ssh-ed25519|sk-ecdsa-sha2-)' "$__home/.ssh/authorized_keys" 2>/dev/null || true)
    printf '%s' "${__n:-0}"
}
test_sshd() {
    if __out=$("$SSHD_BIN" -t 2>&1); then
        return 0
    fi
    warn "sshd 配置校验失败:"
    printf '%s\n' "$__out" | sed 's/^/    /' >&2
    return 1
}

sshd_get_effective() {
    # 输出 $__eff 中某个配置项的生效值(小写键名)
    printf '%s\n' "$__eff" | awk -v k="$1" '
        $1 == k { $1 = ""; sub(/^[ \t]+/, ""); print; exit }
    '
}

sshd_effective_ok() {
    if ! __eff=$("$SSHD_BIN" -T 2>/dev/null); then
        warn "sshd -T 执行失败, 无法读取生效配置"
        return 1
    fi

    __bad=0

    __pwa=$(sshd_get_effective passwordauthentication)
    if [ "$__pwa" != "no" ]; then
        warn "生效配置 passwordauthentication=${__pwa:-未知} (期望 no)"
        __bad=1
    fi

    __pka=$(sshd_get_effective pubkeyauthentication)
    if [ "$__pka" != "yes" ]; then
        warn "生效配置 pubkeyauthentication=${__pka:-未知} (期望 yes)"
        __bad=1
    fi

    # 注意: sshd -T 会把 prohibit-password 输出为 without-password, 两者等价
    __prl=$(sshd_get_effective permitrootlogin)
    case "$PERMIT_ROOT:$__prl" in
        prohibit-password:prohibit-password|prohibit-password:without-password) ;;
        yes:yes) ;;
        no:no) ;;
        *)
            warn "生效配置 permitrootlogin=${__prl:-未知} (期望 $PERMIT_ROOT)"
            __bad=1
            ;;
    esac

    __kbd=$(sshd_get_effective kbdinteractiveauthentication)
    __cra=$(sshd_get_effective challengeresponseauthentication)
    if [ "$__kbd" != "no" ] && [ "$__cra" != "no" ]; then
        warn "生效配置 kbdinteractiveauthentication=${__kbd:-未知} challengeresponseauthentication=${__cra:-未知} (期望 no)"
        __bad=1
    fi

    [ "$__bad" -eq 0 ]
}

strip_sshd_keys() {
    # 只清理第一个 Match 之前的全局配置, 保留 Match 块内的条件配置
    __keys=$1
    __tmp=$(mktemp 2>/dev/null) || die "mktemp 失败"
    awk -v keys="$__keys" '
        BEGIN {
            n = split(keys, a, " ")
            for (i = 1; i <= n; i++) want[tolower(a[i])] = 1
            inmatch = 0
        }
        {
            line = $0
            sub(/^[ \t]+/, "", line)
            if (inmatch) { print; next }
            if (line !~ /^#/ && line != "") {
                split(line, f, /[ \t]+/)
                if (tolower(f[1]) == "match") { inmatch = 1; print; next }
                if (tolower(f[1]) in want) next
            }
            print
        }
    ' "$SSHD_CONFIG" > "$__tmp" || { rm -f "$__tmp"; die "处理 $SSHD_CONFIG 失败"; }
    cat "$__tmp" > "$SSHD_CONFIG" || { rm -f "$__tmp"; die "写入 $SSHD_CONFIG 失败"; }
    rm -f "$__tmp"
    return 0
}

set_sshd_main_setting() {
    # 插到第一个 Match 之前, 避免全局配置被写进 Match 块里而失效
    __k=$1
    __v=$2
    __tmp=$(mktemp 2>/dev/null) || die "mktemp 失败"
    awk -v k="$__k" -v v="$__v" '
        BEGIN { done = 0 }
        {
            line = $0
            sub(/^[ \t]+/, "", line)
            if (!done && line !~ /^#/ && line != "") {
                split(line, f, /[ \t]+/)
                if (tolower(f[1]) == "match") {
                    printf "%s %s\n", k, v
                    done = 1
                }
            }
            print
        }
        END {
            if (!done) printf "%s %s\n", k, v
        }
    ' "$SSHD_CONFIG" > "$__tmp" || { rm -f "$__tmp"; die "处理 $SSHD_CONFIG 失败"; }
    cat "$__tmp" > "$SSHD_CONFIG" || { rm -f "$__tmp"; die "写入 $SSHD_CONFIG 失败"; }
    rm -f "$__tmp"
    return 0
}

edit_main_config() {
    __kbd=$1
    strip_sshd_keys "PubkeyAuthentication PasswordAuthentication PermitEmptyPasswords KbdInteractiveAuthentication ChallengeResponseAuthentication PermitRootLogin"
    set_sshd_main_setting PubkeyAuthentication yes
    set_sshd_main_setting PasswordAuthentication no
    set_sshd_main_setting PermitEmptyPasswords no
    set_sshd_main_setting "$__kbd" no
    set_sshd_main_setting PermitRootLogin "$PERMIT_ROOT"
    return 0
}

write_dropin() {
    __kbd=$1
    mkdir -p "$SSHD_DROPIN_DIR" || die "创建 $SSHD_DROPIN_DIR 失败"
    chmod 755 "$SSHD_DROPIN_DIR" 2>/dev/null || true
    {
        printf '# generated by %s v%s\n' "$APP_NAME" "$VERSION"
        printf 'PubkeyAuthentication yes\n'
        printf 'PasswordAuthentication no\n'
        printf 'PermitEmptyPasswords no\n'
        printf '%s no\n' "$__kbd"
        printf 'PermitRootLogin %s\n' "$PERMIT_ROOT"
    } > "$SSHD_DROPIN" || die "写入 $SSHD_DROPIN 失败"
    chmod 600 "$SSHD_DROPIN" 2>/dev/null || true
    selinux_restore "$SSHD_DROPIN"
    return 0
}

reload_sshd() {
    case "$INIT" in
        systemd)
            if systemctl is-active --quiet ssh.socket 2>/dev/null; then
                ok "sshd 由 ssh.socket 激活, 新连接会自动加载新配置"
                return 0
            fi
            __unit=""
            for __u in ssh sshd; do
                if systemctl is-active --quiet "$__u" 2>/dev/null; then
                    __unit=$__u
                    break
                fi
            done
            if [ -z "$__unit" ]; then
                for __u in ssh sshd; do
                    if systemctl cat "$__u.service" >/dev/null 2>&1; then
                        __unit=$__u
                        break
                    fi
                done
            fi
            if [ -z "$__unit" ]; then
                if systemctl cat ssh.socket >/dev/null 2>&1; then
                    ok "sshd 使用 socket 激活, 新连接会自动加载新配置"
                    return 0
                fi
                warn "未找到 ssh/sshd 服务单元, 请手动重启 SSH 服务"
                return 0
            fi
            if systemctl is-active --quiet "$__unit"; then
                if systemctl reload "$__unit" 2>/dev/null || systemctl restart "$__unit" 2>/dev/null; then
                    ok "SSH 服务已重载 ($__unit.service)"
                else
                    warn "重载 $__unit.service 失败, 请手动执行: systemctl restart $__unit"
                fi
            else
                systemctl start "$__unit" 2>/dev/null || warn "启动 $__unit.service 失败"
                ok "SSH 服务已启动 ($__unit.service)"
            fi
            ;;
        openrc)
            if rc-service sshd status >/dev/null 2>&1; then
                rc-service sshd reload 2>/dev/null || rc-service sshd restart 2>/dev/null || warn "重载 sshd 失败"
                ok "SSH 服务已重载 (openrc)"
            else
                rc-service sshd start 2>/dev/null || warn "启动 sshd 失败"
            fi
            ;;
        sysv)
            if service ssh reload 2>/dev/null || service sshd reload 2>/dev/null; then
                ok "SSH 服务已重载 (sysv)"
            elif service ssh restart 2>/dev/null || service sshd restart 2>/dev/null; then
                ok "SSH 服务已重启 (sysv)"
            else
                warn "无法重载 SSH 服务, 请手动重启"
            fi
            ;;
        *)
            warn "未识别的 init 系统, 请手动重启 SSH 服务"
            ;;
    esac
    return 0
}
rollback_ssh() {
    if [ -f "$SSHD_CONFIG$BACKUP_SUFFIX" ]; then
        cat "$SSHD_CONFIG$BACKUP_SUFFIX" > "$SSHD_CONFIG" 2>/dev/null || true
    fi
    if [ -f "$SSHD_DROPIN$BACKUP_SUFFIX" ]; then
        cat "$SSHD_DROPIN$BACKUP_SUFFIX" > "$SSHD_DROPIN" 2>/dev/null || true
    else
        rm -f "$SSHD_DROPIN"
    fi
    warn "SSH 配置已回滚到修改前状态"
    return 0
}

setup_ssh() {
    if [ ! -f "$SSHD_CONFIG" ]; then
        warn "未找到 $SSHD_CONFIG, 跳过 SSH 加固"
        return 0
    fi
    if [ -z "$SSHD_BIN" ] && ! find_sshd; then
        warn "未找到 sshd 可执行文件, 跳过 SSH 加固"
        return 0
    fi

    __key_found=0
    for __u in root "$ADMIN_USER"; do
        if [ -z "$__u" ]; then
            continue
        fi
        __n=$(count_installed_keys "$__u")
        if [ "$__n" -gt 0 ]; then
            __key_found=1
        fi
    done

    if [ "$__key_found" -eq 0 ]; then
        if [ "$FORCE" -eq 1 ]; then
            warn "--force 已启用: 当前没有任何公钥, 关闭密码登录后可能无法再登录!"
        else
            die "未检测到可用公钥, 为避免锁死已取消关闭密码登录。请用 -k/-f/-r 提供公钥, 或加 --force 强制"
        fi
    fi

    if [ "$PERMIT_ROOT" = "no" ]; then
        __admin_keys=0
        if [ -n "$ADMIN_USER" ]; then
            __admin_keys=$(count_installed_keys "$ADMIN_USER")
        fi
        if [ "$__admin_keys" -eq 0 ] && [ "$FORCE" -eq 0 ]; then
            die "PermitRootLogin=no 但管理员用户${ADMIN_USER:+ $ADMIN_USER}没有可用公钥, 会无法登录。请用 -u 指定用户并写入公钥, 或加 --force"
        fi
    fi

    # 判断 OpenSSH 版本, 选择 keyboard-interactive 相关配置项名称
    __ver=$("$SSHD_BIN" -V 2>&1 | sed -n '1p' || true)
    case "$__ver" in
        OpenSSH_*) ;;
        *)
            if command -v ssh >/dev/null 2>&1; then
                __ver=$(ssh -V 2>&1 | sed -n '1p' || true)
            else
                __ver=""
            fi
            ;;
    esac
    __vmaj=$(printf '%s\n' "$__ver" | sed -n 's/^OpenSSH_\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1/p')
    __vmin=$(printf '%s\n' "$__ver" | sed -n 's/^OpenSSH_\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\2/p')
    if [ -z "$__vmaj" ] || [ -z "$__vmin" ]; then
        warn "无法识别 OpenSSH 版本, 将自动尝试两种配置项"
        __vmaj=9
        __vmin=0
    fi

    if [ "$__vmaj" -gt 8 ] || { [ "$__vmaj" -eq 8 ] && [ "$__vmin" -ge 7 ]; }; then
        __kbd_first="KbdInteractiveAuthentication"
        __candidates="KbdInteractiveAuthentication ChallengeResponseAuthentication"
    else
        __kbd_first="ChallengeResponseAuthentication"
        __candidates="ChallengeResponseAuthentication KbdInteractiveAuthentication"
    fi
    info "OpenSSH 版本: ${__ver:-未知}, 使用 $__kbd_first"

    __can_dropin=0
    if grep -Eq '^[[:space:]]*Include[[:space:]].*sshd_config\.d' "$SSHD_CONFIG" 2>/dev/null; then
        __can_dropin=1
    fi

    backup_file "$SSHD_CONFIG"
    if [ -f "$SSHD_DROPIN" ]; then
        backup_file "$SSHD_DROPIN"
    fi

    __applied=0
    for __opt in $__candidates; do
        if [ "$__can_dropin" -eq 1 ]; then
            write_dropin "$__opt"
        fi
        edit_main_config "$__opt"
        if test_sshd && sshd_effective_ok; then
            __applied=1
            break
        fi
        warn "配置项 $__opt 未通过校验, 尝试其它兼容写法"
    done

    if [ "$__applied" -eq 0 ]; then
        rollback_ssh
        die "SSH 配置修改后校验失败, 已回滚。请手动检查 $SSHD_CONFIG 及 $SSHD_DROPIN_DIR 下的文件"
    fi

    if [ "$__can_dropin" -eq 1 ]; then
        ok "已写入 drop-in: $SSHD_DROPIN"
    fi
    ok "sshd 配置已更新并校验通过"

    info "当前 SSH 生效配置:"
    "$SSHD_BIN" -T 2>/dev/null | grep -E '^(passwordauthentication|pubkeyauthentication|permitrootlogin|kbdinteractiveauthentication|challengeresponseauthentication) ' | sed 's/^/    /' >&2 || true

    reload_sshd

    if [ -n "${SSH_CONNECTION:-}" ]; then
        warn "当前是 SSH 会话: 现有连接不会中断, 但新连接将必须使用密钥。"
        warn "请先另开一个终端验证密钥登录成功, 再关闭当前会话!"
    fi
    return 0
}

need_root() {
    if [ "$(id -u)" != "0" ]; then
        die "请以 root 身份运行本脚本 (例如: sudo sh $0)"
    fi
}
ssh_effective_line() {
    __key=$1
    if [ -n "$SSHD_BIN" ] && [ -f "$SSHD_CONFIG" ]; then
        "$SSHD_BIN" -T 2>/dev/null | awk -v k="$__key" '$1 == k { $1 = ""; sub(/^ /, ""); print; exit }' || true
    fi
}

print_summary() {
    printf '\n'
    printf '%s\n' "=================================================="
    ok "VPS 初始化完成"
    printf '%s\n' "--------------------------------------------------"
    printf '  %-18s %s\n' "系统" "$OS_NAME ${OS_VERSION:+$OS_VERSION}"
    printf '  %-18s %s\n' "包家族 / init" "$OS_FAMILY / $INIT"
    if [ -n "$NEW_HOSTNAME" ] && [ "$SKIP_HOSTNAME" -eq 0 ]; then
        printf '  %-18s %s\n' "主机名" "$NEW_HOSTNAME"
    fi
    if [ -n "$ADMIN_USER" ]; then
        __ak_home=$(user_home "$ADMIN_USER")
        printf '  %-18s %s (%s 把密钥)\n' "管理员用户" "$ADMIN_USER" "$(count_installed_keys "$ADMIN_USER")"
        if [ -n "$__ak_home" ]; then
            printf '  %-18s %s\n' "用户公钥文件" "$__ak_home/.ssh/authorized_keys"
        fi
    fi
    __root_home=$(user_home root)
    if [ -z "$__root_home" ]; then
        __root_home="/root"
    fi
    printf '  %-18s %s (root 共 %s 把密钥)\n' "root 公钥" "$__root_home/.ssh/authorized_keys" "$(count_installed_keys root)"
    if [ "$SKIP_SSH" -eq 0 ]; then
        printf '  %-18s %s\n' "SSH 密码登录" "$(ssh_effective_line passwordauthentication)"
        printf '  %-18s %s\n' "SSH root 登录" "$(ssh_effective_line permitrootlogin)"
        printf '  %-18s %s\n' "SSH 公钥登录" "$(ssh_effective_line pubkeyauthentication)"
    fi
    printf '%s\n' "--------------------------------------------------"
    if [ "$DRY_RUN" -eq 0 ]; then
        warn "请保持当前会话不要断开, 另开终端执行: ssh <用户>@<服务器IP>"
        warn "确认密钥登录成功后, 再关闭旧会话。"
        if [ "$SKIP_SSH" -eq 0 ] && [ -f "$SSHD_CONFIG$BACKUP_SUFFIX" ]; then
            warn "如需回滚 SSH 配置:"
            printf '    cp -a %s%s %s\n    rm -f %s\n    systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || service ssh restart\n' \
                "$SSHD_CONFIG" "$BACKUP_SUFFIX" "$SSHD_CONFIG" "$SSHD_DROPIN" >&2
        fi
    fi
    printf '\n'
    return 0
}

print_plan() {
    printf '\n'
    info "执行计划:"
    if [ -n "$NEW_HOSTNAME" ] && [ "$SKIP_HOSTNAME" -eq 0 ]; then
        printf '  - 修改主机名 : %s -> %s\n' "$(current_hostname)" "$NEW_HOSTNAME"
    else
        printf '  - 修改主机名 : 跳过\n'
    fi
    if [ -n "$KEYS" ]; then
        __kc=$(printf '%s\n' "$KEYS" | grep -c . || true)
        printf '  - SSH 公钥   : 写入 root%s, 共 %s 把\n' "${ADMIN_USER:+ 和 $ADMIN_USER}" "${__kc:-0}"
    else
        printf '  - SSH 公钥   : 未提供(仅当已有公钥时才关闭密码登录)\n'
    fi
    if [ "$SKIP_SSH" -eq 0 ]; then
        printf '  - SSH 加固   : 关闭密码登录, PermitRootLogin=%s\n' "$PERMIT_ROOT"
    else
        printf '  - SSH 加固   : 跳过\n'
    fi
    if [ -n "$ADMIN_USER" ]; then
        printf '  - 管理员用户 : %s (sudo/wheel + 免密 sudo)\n' "$ADMIN_USER"
    fi
}

main() {
    need_root
    detect_os
    detect_init
    info "检测到系统: $OS_NAME ${OS_VERSION:+($OS_VERSION)} | 家族: $OS_FAMILY | init: $INIT"

    if [ "$SKIP_HOSTNAME" -eq 0 ] && [ -z "$NEW_HOSTNAME" ] && [ "$ASSUME_YES" -eq 0 ] && have_tty; then
        __cur=$(current_hostname)
        if confirm "是否修改主机名? (当前: ${__cur:-未知})"; then
            NEW_HOSTNAME=$(ask "新主机名(留空跳过)" "$__cur")
            if [ "$NEW_HOSTNAME" = "$__cur" ]; then
                NEW_HOSTNAME=""
            fi
        fi
    fi
    if [ -n "$NEW_HOSTNAME" ] && ! valid_hostname "$NEW_HOSTNAME"; then
        die "主机名不合法: $NEW_HOSTNAME (仅允许字母、数字、点、连字符)"
    fi
    if [ -n "$ADMIN_USER" ] && ! valid_username "$ADMIN_USER"; then
        die "用户名不合法: $ADMIN_USER"
    fi

    if [ -z "$KEYS" ] && [ "$ASSUME_YES" -eq 0 ] && have_tty; then
        if confirm "是否添加 SSH 公钥?"; then
            while :; do
                __k=$(ask "粘贴公钥, 留空结束" "")
                if [ -z "$__k" ]; then
                    break
                fi
                add_key_lines "$__k"
            done
        fi
    fi

    if [ -n "$KEYS" ]; then
        while IFS= read -r __k; do
            case "$__k" in
                ""|\#*) continue ;;
            esac
            if ! is_valid_key "$__k"; then
                die "公钥格式不正确: $(printf '%s' "$__k" | cut -c1-60)"
            fi
        done <<__VPS_KEYS__
$KEYS
__VPS_KEYS__
    fi

    if [ "$SKIP_HOSTNAME" -eq 1 ] && [ "$SKIP_SSH" -eq 1 ]; then
        if [ -z "$KEYS" ] && [ -z "$ADMIN_USER" ]; then
            die "没有任何需要执行的操作(--no-hostname 且 --no-ssh)"
        fi
    fi

    find_sshd || true
    if [ "$SKIP_SSH" -eq 0 ]; then
        if [ -z "$SSHD_BIN" ]; then
            warn "未找到 sshd, 将跳过 SSH 加固"
            SKIP_SSH=1
        else
            if [ ! -d /run/sshd ]; then
                mkdir -p /run/sshd 2>/dev/null || true
                chmod 755 /run/sshd 2>/dev/null || true
            fi
            if ! test_sshd; then
                die "现有 sshd 配置未通过校验, 请先修复; 本次未做任何修改"
            fi
        fi
    fi

    print_plan

    if [ "$DRY_RUN" -eq 1 ]; then
        info "dry-run 模式, 未做任何修改"
        return 0
    fi

    if ! confirm "确认执行以上操作?"; then
        info "已取消, 未做任何修改"
        return 0
    fi

    if [ "$SKIP_HOSTNAME" -eq 0 ] && [ -n "$NEW_HOSTNAME" ]; then
        apply_hostname "$NEW_HOSTNAME"
    fi

    if [ -n "$ADMIN_USER" ]; then
        ensure_admin_user "$ADMIN_USER"
        setup_sudoers "$ADMIN_USER"
    fi

    if [ -n "$KEYS" ]; then
        info "开始写入 SSH 公钥"
        install_keys_for_user root
        if [ -n "$ADMIN_USER" ]; then
            install_keys_for_user "$ADMIN_USER"
        fi
    fi

    if [ "$SKIP_SSH" -eq 0 ]; then
        setup_ssh
    fi

    print_summary
}
parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --*=*)
                __opt=${1%%=*}
                __val=${1#*=}
                shift
                set -- "$__opt" "$__val" "$@"
                continue
                ;;
            -H|--hostname)
                [ $# -ge 2 ] || die "$1 需要参数"
                NEW_HOSTNAME=$2
                shift 2
                ;;
            -k|--key)
                [ $# -ge 2 ] || die "$1 需要参数"
                add_key_lines "$2"
                shift 2
                ;;
            -f|--key-file)
                [ $# -ge 2 ] || die "$1 需要参数"
                [ -r "$2" ] || die "公钥文件不可读: $2"
                add_key_lines "$(cat "$2")"
                shift 2
                ;;
            -r|--key-url)
                [ $# -ge 2 ] || die "$1 需要参数"
                __content=$(fetch_url "$2") || die "下载公钥失败: $2"
                add_key_lines "$__content"
                shift 2
                ;;
            -u|--user)
                [ $# -ge 2 ] || die "$1 需要参数"
                ADMIN_USER=$2
                shift 2
                ;;
            -p|--permit-root)
                [ $# -ge 2 ] || die "$1 需要参数"
                case "$2" in
                    yes|no|prohibit-password) PERMIT_ROOT=$2 ;;
                    without-password) PERMIT_ROOT=prohibit-password ;;
                    *) die "无效的 --permit-root 值: $2 (yes|prohibit-password|no)" ;;
                esac
                shift 2
                ;;
            -y|--yes)
                ASSUME_YES=1
                shift
                ;;
            -n|--dry-run)
                DRY_RUN=1
                shift
                ;;
            --force)
                FORCE=1
                shift
                ;;
            --no-hostname|--skip-hostname)
                SKIP_HOSTNAME=1
                shift
                ;;
            --no-ssh|--skip-ssh)
                SKIP_SSH=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "未知参数: $1 (使用 -h 查看帮助)"
                ;;
        esac
    done
}

parse_args "$@"
main







