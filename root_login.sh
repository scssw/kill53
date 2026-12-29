#!/usr/bin/env bash
# ==============================================================================
# root_login.sh - 一键开启 Linux Root 登录（密码 + 密钥），完美适配 Ubuntu 24.04 及云镜像
# 支持: Ubuntu 20/22/24, Debian 10/11/12+, CentOS/Rocky/Alma/Fedora, Alpine
# 用法:
#   curl -fsSL https://raw.githubusercontent.com/scssw/kill53/main/root_login.sh | sudo bash
#   curl -fsSL https://raw.githubusercontent.com/scssw/kill53/main/root_login.sh | sudo ROOT_PASS='你的密码' bash
#   sudo bash root_login.sh [密码] [--keep-passwd] [--key-only]
# ==============================================================================
set -euo pipefail

RED='\033[31m'
GREEN='\033[32m'
YELLOW='\033[33m'
CYAN='\033[36m'
NC='\033[0m'

info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()   { echo -e "${RED}[ERR]${NC} $*" >&2; }

usage() {
    cat <<'EOF'
用法:
  sudo bash root_login.sh [选项] [root密码]
  curl -fsSL https://raw.githubusercontent.com/scssw/kill53/main/root_login.sh | sudo bash
  curl -fsSL https://raw.githubusercontent.com/scssw/kill53/main/root_login.sh | sudo ROOT_PASS='你的密码' bash

选项:
  --keep-passwd, --no-passwd   不修改现有 root 密码（仅开启配置与清理密钥限制）
  --key-only                   仅开启 root 密钥登录，禁用密码登录
  -h, --help                   显示帮助信息
EOF
}

ORIG_ARGS=("$@")
ROOT_PASS="${ROOT_PASS:-}"
KEEP_PASSWD=0
KEY_ONLY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --keep-passwd|--no-passwd)
            KEEP_PASSWD=1
            shift
            ;;
        --key-only)
            KEY_ONLY=1
            KEEP_PASSWD=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            err "未知参数: $1"
            usage
            exit 1
            ;;
        *)
            if [ -z "$ROOT_PASS" ]; then
                ROOT_PASS="$1"
            else
                err "多余的参数: $1"
                exit 1
            fi
            shift
            ;;
    esac
done

# 自动提权
if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1 && [ -f "$0" ] && [ -r "$0" ]; then
        info "当前非 root 用户，尝试使用 sudo 提权运行..."
        exec sudo -E bash "$0" "${ORIG_ARGS[@]}"
    else
        err "请使用 root 权限运行！例如："
        echo "  curl -fsSL https://raw.githubusercontent.com/scssw/kill53/main/root_login.sh | sudo bash"
        exit 1
    fi
fi

SSHD_CONFIG="/etc/ssh/sshd_config"
SSHD_CONFIG_D="/etc/ssh/sshd_config.d"
DROPIN_FILE="${SSHD_CONFIG_D}/00-root-login.conf"
CLOUD_CFG_D="/etc/cloud/cloud.cfg.d"
CLOUD_DROPIN="${CLOUD_CFG_D}/99-allow-root-login.cfg"
TS="$(date +%Y%m%d%H%M%S)"
BACKUP_DIR="/etc/ssh/.backup_root_login_${TS}"

if [ ! -f "$SSHD_CONFIG" ]; then
    err "未找到 ${SSHD_CONFIG}，请确认已安装 openssh-server。"
    exit 1
fi

SSHD_BIN="$(command -v sshd || echo /usr/sbin/sshd)"
if [ ! -x "$SSHD_BIN" ]; then
    err "未找到 sshd 可执行文件，请确认已安装 openssh-server。"
    exit 1
fi

# 1. 处理 root 密码
setup_root_password() {
    local status="UNKNOWN"
    if command -v passwd >/dev/null 2>&1; then
        status="$(passwd -S root 2>/dev/null | awk '{print $2}' || echo UNKNOWN)"
    fi

    if [ "$KEY_ONLY" -eq 1 ]; then
        info "已选择 --key-only 模式，跳过密码设置。"
        return 0
    fi

    if [ -n "$ROOT_PASS" ]; then
        printf 'root:%s\n' "$ROOT_PASS" | chpasswd
        passwd -u root >/dev/null 2>&1 || true
        ok "已通过参数/环境变量设置 root 密码。"
        return 0
    fi

    if [ "$KEEP_PASSWD" -eq 1 ]; then
        if [ "$status" = "P" ]; then
            info "保留现有 root 密码不变。"
        else
            warn "root 当前未设置密码（状态: ${status}），但指定了 --keep-passwd，后续如需密码登录请手动执行 sudo passwd root。"
        fi
        return 0
    fi

    # 即使通过 curl | sudo bash 运行，也从 /dev/tty 读取交互输入
    if [ -r /dev/tty ] && [ -w /dev/tty ]; then
        local p1="" p2=""
        echo "" > /dev/tty
        if [ "$status" = "P" ]; then
            echo -e "${YELLOW}检测到 root 已设置密码。${NC}" > /dev/tty
            echo -n "请输入新的 root 密码（直接回车保留原密码）: " > /dev/tty
            IFS= read -r -s p1 < /dev/tty
            echo "" > /dev/tty
            if [ -z "$p1" ]; then
                info "保留现有 root 密码不变。"
                return 0
            fi
        else
            while [ -z "$p1" ]; do
                echo -n "请输入新的 root 登录密码: " > /dev/tty
                IFS= read -r -s p1 < /dev/tty
                echo "" > /dev/tty
                if [ -z "$p1" ]; then
                    echo -e "${RED}密码不能为空，请重新输入。${NC}" > /dev/tty
                fi
            done
        fi

        echo -n "请再次输入 root 密码确认: " > /dev/tty
        IFS= read -r -s p2 < /dev/tty
        echo "" > /dev/tty

        if [ "$p1" != "$p2" ]; then
            err "两次输入的密码不一致，已中止！"
            exit 1
        fi

        printf 'root:%s\n' "$p1" | chpasswd
        passwd -u root >/dev/null 2>&1 || true
        ok "root 密码设置成功。"
    else
        if [ "$status" = "P" ]; then
            warn "非交互环境且未传入 ROOT_PASS，将保留现有 root 密码。"
        else
            warn "非交互环境且 root 尚未设置密码！请通过 ROOT_PASS='你的密码' 传入，或稍后执行 passwd root。"
        fi
    fi
}

# 2. 备份 SSH 配置
backup_ssh_config() {
    mkdir -p "$BACKUP_DIR"
    cp -a "$SSHD_CONFIG" "${BACKUP_DIR}/sshd_config"
    if [ -d "$SSHD_CONFIG_D" ]; then
        cp -a "$SSHD_CONFIG_D" "${BACKUP_DIR}/sshd_config.d"
    fi
    info "已备份原 SSH 配置到 ${BACKUP_DIR}"
}

rollback_ssh_config() {
    warn "检测到配置校验失败，正在回滚 SSH 配置..."
    cp -a "${BACKUP_DIR}/sshd_config" "$SSHD_CONFIG"
    if [ -d "${BACKUP_DIR}/sshd_config.d" ]; then
        rm -rf "$SSHD_CONFIG_D"
        cp -a "${BACKUP_DIR}/sshd_config.d" "$SSHD_CONFIG_D"
    fi
}

# 在配置文件中安全设置指令（大小写不敏感，不误改英文注释，兼容 GNU/mawk/BusyBox）
set_sshd_option() {
    local file="$1"
    local key="$2"
    local val="$3"
    local tmp="${file}.tmp.${TS}"

    awk -v key="$key" -v val="$val" '
        BEGIN { lkey = tolower(key); replaced = 0 }
        {
            line = $0
            # 匹配真实指令行或被注释的指令行（排除 prose 注释如 "# PasswordAuthentication. Depending..."）
            if (line ~ /^[ \t]*#?[ \t]*[A-Za-z]+[ \t]+(yes|no|prohibit-password|without-password|forced-commands-only)([ \t]*(#.*)?)?$/) {
                tmp = line
                sub(/^[ \t]*#?[ \t]*/, "", tmp)
                split(tmp, parts, /[ \t]+/)
                if (tolower(parts[1]) == lkey) {
                    if (!replaced) {
                        print key " " val
                        replaced = 1
                    } else if (line ~ /^[ \t]*#/) {
                        print line
                    } else {
                        print "# " line
                    }
                    next
                }
            }
            print line
        }
        END {
            if (!replaced) {
                print key " " val
            }
        }
    ' "$file" > "$tmp"
    mv "$tmp" "$file"
    chmod 644 "$file"
}

# 注释掉其他 drop-in 文件中冲突的未注释指令
comment_dropin_conflicts() {
    local file="$1"
    local tmp="${file}.tmp.${TS}"

    awk '
        {
            line = $0
            if (line !~ /^[ \t]*#/) {
                tmp = line
                sub(/^[ \t]*/, "", tmp)
                split(tmp, parts, /[ \t]+/)
                k = tolower(parts[1])
                if (k == "permitrootlogin" || k == "passwordauthentication" || k == "kbdinteractiveauthentication") {
                    print "# " line
                    next
                }
            }
            print line
        }
    ' "$file" > "$tmp"
    mv "$tmp" "$file"
}

# 3. 修改 sshd_config 与 sshd_config.d（兼容 OpenSSH first-match-wins 与 Ubuntu 22/24）
configure_sshd() {
    local permit_root="yes"
    local pass_auth="yes"
    if [ "$KEY_ONLY" -eq 1 ]; then
        permit_root="prohibit-password"
        pass_auth="no"
    fi

    # 检查主配置是否包含 sshd_config.d
    if grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' "$SSHD_CONFIG"; then
        mkdir -p "$SSHD_CONFIG_D"

        # 注释掉其他 drop-in 文件中冲突的指令（不粗暴删除其他文件）
        local f
        for f in "${SSHD_CONFIG_D}"/*.conf; do
            [ -e "$f" ] || continue
            [ "$f" = "$DROPIN_FILE" ] && continue
            comment_dropin_conflicts "$f"
        done

        # 写入最高优先级 drop-in（00- 排在 50-cloud-init.conf / 60-cloudimg-settings.conf 之前）
        cat > "$DROPIN_FILE" <<EOF
# Managed by root_login.sh (${TS})
PermitRootLogin ${permit_root}
PasswordAuthentication ${pass_auth}
PubkeyAuthentication yes
EOF
        chmod 600 "$DROPIN_FILE"
        ok "已写入高优先级配置 ${DROPIN_FILE}"
    fi

    # 同步更新主配置文件 /etc/ssh/sshd_config
    set_sshd_option "$SSHD_CONFIG" "PermitRootLogin" "$permit_root"
    set_sshd_option "$SSHD_CONFIG" "PasswordAuthentication" "$pass_auth"
    set_sshd_option "$SSHD_CONFIG" "PubkeyAuthentication" "yes"

    # 确保 /run/sshd 存在（部分 Ubuntu/Debian 镜像执行 sshd -t 需要）
    mkdir -p /run/sshd
    chmod 755 /run/sshd

    # 校验配置语法
    if ! "$SSHD_BIN" -t; then
        rollback_ssh_config
        err "sshd -t 语法校验失败，已自动回滚配置，SSH 服务未受影响！"
        exit 1
    fi
    ok "sshd 配置语法校验通过。"
}

# 4. 清理云镜像 /root/.ssh/authorized_keys 中的强制踢出限制，并同步当前用户的公钥
fix_root_authorized_keys() {
    local root_ssh="/root/.ssh"
    local root_keys="${root_ssh}/authorized_keys"

    mkdir -p "$root_ssh"
    chmod 700 "$root_ssh"
    chown root:root "$root_ssh"

    if [ -f "$root_keys" ]; then
        if grep -Eq 'Please login as the user|command=|no-port-forwarding' "$root_keys"; then
            cp -a "$root_keys" "${root_keys}.bak.${TS}"
            # 去掉公钥类型（ssh-rsa / ssh-ed25519 / ecdsa-* / sk-*）前面的所有限制前缀
            sed -i -E 's/^.*((ssh-rsa|ssh-ed25519|ssh-dss|ecdsa-sha2-nistp[0-9]+|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+)/\1/' "$root_keys"
            ok "已清除 ${root_keys} 中的云镜像登录限制（备份: ${root_keys}.bak.${TS}）。"
        fi
    else
        touch "$root_keys"
    fi

    # 同步 sudo 来源用户或常见云镜像默认用户的公钥到 root（避免重复）
    local candidates=()
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
        candidates+=("$SUDO_USER")
    fi
    candidates+=(ubuntu opc admin debian ec2-user rocky almalinux centos)

    local u home_dir user_keys line synced=0
    for u in "${candidates[@]}"; do
        home_dir="$(getent passwd "$u" 2>/dev/null | cut -d: -f6 || true)"
        [ -n "$home_dir" ] || continue
        user_keys="${home_dir}/.ssh/authorized_keys"
        [ -f "$user_keys" ] || continue

        while IFS= read -r line; do
            # 跳过空行和注释
            [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
            if ! grep -Fqx "$line" "$root_keys" 2>/dev/null; then
                echo "$line" >> "$root_keys"
                synced=$((synced + 1))
            fi
        done < "$user_keys"
        # 优先同步第一个有效云用户后即可（SUDO_USER 优先）
        break
    done

    chmod 600 "$root_keys"
    chown root:root "$root_keys"

    if [ "$synced" -gt 0 ]; then
        ok "已同步 ${synced} 条公钥到 ${root_keys}（现在可用原密钥直接登录 root）。"
    else
        info "${root_keys} 公钥已就绪。"
    fi
}

# 5. 防止 cloud-init 在重启或重初始化后还原配置
configure_cloud_init() {
    if [ -d "$CLOUD_CFG_D" ]; then
        local pwauth="true"
        [ "$KEY_ONLY" -eq 1 ] && pwauth="false"
        cat > "$CLOUD_DROPIN" <<EOF
# Managed by root_login.sh (${TS})
disable_root: false
ssh_pwauth: ${pwauth}
EOF
        ok "已写入 cloud-init 持久化配置 ${CLOUD_DROPIN}"
    fi
}

# 6. 正确重启 SSH 服务（核心修复：兼容 Ubuntu 24.04 ssh.socket + ssh.service 无 sshd 别名问题）
restart_ssh_service() {
    local restarted=0

    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        # Ubuntu 24.04 默认启用 ssh.socket 且禁用 ssh.service，因此 sshd.service 别名不存在
        if systemctl cat ssh.service >/dev/null 2>&1; then
            info "检测到 systemd 单元: ssh.service，正在重启..."
            systemctl restart ssh.service
            restarted=1
        elif systemctl cat sshd.service >/dev/null 2>&1; then
            info "检测到 systemd 单元: sshd.service，正在重启..."
            systemctl restart sshd.service
            restarted=1
        fi
    fi

    if [ "$restarted" -eq 0 ]; then
        if command -v rc-service >/dev/null 2>&1 && rc-service sshd status >/dev/null 2>&1; then
            rc-service sshd restart
            restarted=1
        elif command -v service >/dev/null 2>&1; then
            if service ssh restart 2>/dev/null || service sshd restart 2>/dev/null; then
                restarted=1
            fi
        elif [ -x /etc/init.d/ssh ]; then
            /etc/init.d/ssh restart
            restarted=1
        elif [ -x /etc/init.d/sshd ]; then
            /etc/init.d/sshd restart
            restarted=1
        fi
    fi

    if [ "$restarted" -eq 0 ]; then
        err "未能识别并重启 SSH 服务，请手动重启 ssh/sshd！"
        exit 1
    fi

    ok "SSH 服务已成功重启！"
}

# 7. 验证生效状态
verify_result() {
    local sshd_dump eff_root eff_pass eff_pub eff_port
    sshd_dump="$("$SSHD_BIN" -T 2>/dev/null || true)"
    eff_root="$(printf '%s\n' "$sshd_dump" | awk '$1=="permitrootlogin"{print $2; found=1} END{if(!found) print "unknown"}')"
    eff_pass="$(printf '%s\n' "$sshd_dump" | awk '$1=="passwordauthentication"{print $2; found=1} END{if(!found) print "unknown"}')"
    eff_pub="$(printf '%s\n' "$sshd_dump" | awk '$1=="pubkeyauthentication"{print $2; found=1} END{if(!found) print "unknown"}')"
    eff_port="$(printf '%s\n' "$sshd_dump" | awk '$1=="port"{print $2; found=1} END{if(!found) print "22"}')"

    echo ""
    echo "=============================================="
    ok "Root SSH 登录配置已完成并生效！"
    echo "----------------------------------------------"
    echo "  PermitRootLogin        : ${eff_root}"
    echo "  PasswordAuthentication : ${eff_pass}"
    echo "  PubkeyAuthentication   : ${eff_pub}"
    echo "  SSH Port               : ${eff_port}"
    if [ -s /root/.ssh/authorized_keys ]; then
        echo "  Root Authorized Keys   : 已就绪 ($(wc -l < /root/.ssh/authorized_keys) 条)"
    else
        echo "  Root Authorized Keys   : 无"
    fi
    echo "=============================================="
    echo -e "${YELLOW}提示:${NC} 请保持当前终端不要关闭，先新开一个终端测试 root 登录成功后再退出！"
}

main() {
    info "开始配置 Root SSH 登录..."
    setup_root_password
    backup_ssh_config
    configure_sshd
    fix_root_authorized_keys
    configure_cloud_init
    restart_ssh_service
    verify_result
}

main
