#!/usr/bin/env bash
set -euo pipefail

CONF="/etc/dnsmasq.conf"

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# 检查 root 权限
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    err "请使用 root 权限运行此脚本（例如: sudo bash $0）"
    exit 1
fi

# 检查配置文件是否存在
if [[ ! -f "$CONF" ]]; then
    err "未找到配置文件: $CONF"
    exit 1
fi

# 校验 IPv4 地址格式
is_valid_ipv4() {
    local ip="$1"
    local IFS='.'
    local -a octets
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    read -ra octets <<< "$ip"
    for o in "${octets[@]}"; do
        # 禁止前导零（如 01），允许单个 0
        [[ "$o" =~ ^0[0-9]+$ ]] && return 1
        (( o >= 0 && o <= 255 )) || return 1
    done
    return 0
}

# 列出 dnsmasq.conf 中的所有有效 IP（忽略注释行）
list_ips() {
    awk '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    {
        line = $0
        sub(/\r$/, "", line)
        # 去掉行内注释
        clean = line
        sub(/[[:space:]]*#.*$/, "", clean)
        rest = clean
        while (match(rest, /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/)) {
            ip = substr(rest, RSTART, RLENGTH)
            before = (RSTART > 1) ? substr(rest, RSTART - 1, 1) : ""
            after  = (RSTART + RLENGTH <= length(rest)) ? substr(rest, RSTART + RLENGTH, 1) : ""
            if (before !~ /[0-9.]/ && after !~ /[0-9.]/) {
                if (!(ip in seen)) {
                    order[++n] = ip
                    sample[ip] = clean
                    seen[ip] = 1
                }
                count[ip]++
            }
            rest = substr(rest, RSTART + RLENGTH)
        }
    }
    END {
        if (n == 0) {
            exit 2
        }
        for (i = 1; i <= n; i++) {
            ip = order[i]
            printf "  %d) %-16s (共 %d 条，例如: %s)\n", i, ip, count[ip], sample[ip]
        }
    }
    ' "$CONF"
}

echo -e "${CYAN}==================================================${NC}"
echo -e "${CYAN}        dnsmasq.conf IP 一键替换工具${NC}"
echo -e "${CYAN}==================================================${NC}"
echo "当前 $CONF 中的 IP 列表："
echo "--------------------------------------------------"
if ! list_ips; then
    warn "$CONF 中未检测到有效的 IPv4 地址。"
    exit 1
fi
echo "--------------------------------------------------"

OLD_IP=""
NEW_IP=""
EXTRA=""

# 支持命令行传参，也支持交互输入
if [[ $# -ge 2 ]]; then
    OLD_IP="$1"
    NEW_IP="$2"
else
    echo -e "请输入要替换的 IP（格式: ${GREEN}旧IP 新IP${NC}，例如: ${YELLOW}168.110.57.118 212.52.0.13${NC}）"
    if [[ -t 0 ]]; then
        read -r -p "输入后按回车开始替换（直接回车取消）: " OLD_IP NEW_IP EXTRA || true
    elif [[ -r /dev/tty ]]; then
        read -r -p "输入后按回车开始替换（直接回车取消）: " OLD_IP NEW_IP EXTRA < /dev/tty || true
    else
        err "无法读取交互输入，请使用参数运行: bash $0 <旧IP> <新IP>"
        exit 1
    fi
fi

# 去除可能的回车符
OLD_IP="${OLD_IP//$'\r'/}"
NEW_IP="${NEW_IP//$'\r'/}"
EXTRA="${EXTRA//$'\r'/}"

if [[ -z "$OLD_IP" ]]; then
    info "已取消操作。"
    exit 0
fi

if [[ -z "$NEW_IP" || -n "$EXTRA" ]]; then
    err "输入格式错误！请输入两个 IP，用空格分隔，例如: 168.110.57.118 212.52.0.13"
    exit 1
fi

if ! is_valid_ipv4 "$OLD_IP"; then
    err "旧 IP 格式无效: $OLD_IP"
    exit 1
fi

if ! is_valid_ipv4 "$NEW_IP"; then
    err "新 IP 格式无效: $NEW_IP"
    exit 1
fi

if [[ "$OLD_IP" == "$NEW_IP" ]]; then
    warn "旧 IP 与新 IP 相同（$OLD_IP），无需替换。"
    exit 0
fi

# 创建备份与临时文件
BACKUP="${CONF}.bak.$(date +%Y%m%d_%H%M%S)"
TMP_FILE="$(mktemp)"
COUNT_FILE="$(mktemp)"
trap 'rm -f "$TMP_FILE" "$COUNT_FILE"' EXIT

cp -p "$CONF" "$BACKUP"

# 仅替换非注释行中的精确 IP 匹配（避免误伤如 1.2.3.4 匹配到 1.2.3.45）
awk -v old_ip="$OLD_IP" -v new_ip="$NEW_IP" -v count_file="$COUNT_FILE" '
function replace_ip(line, old_ip, new_ip,    out, pos, before, after, old_len) {
    old_len = length(old_ip)
    out = ""
    while ((pos = index(line, old_ip)) > 0) {
        before = (pos > 1) ? substr(line, pos - 1, 1) : ""
        after  = (pos + old_len <= length(line)) ? substr(line, pos + old_len, 1) : ""
        if (before !~ /[0-9.]/ && after !~ /[0-9.]/) {
            out = out substr(line, 1, pos - 1) new_ip
            changed++
        } else {
            out = out substr(line, 1, pos + old_len - 1)
        }
        line = substr(line, pos + old_len)
    }
    return out line
}
BEGIN { changed = 0 }
/^[[:space:]]*#/ { print; next }
{
    print replace_ip($0, old_ip, new_ip)
}
END {
    print changed > count_file
}
' "$CONF" > "$TMP_FILE"

CHANGED="$(cat "$COUNT_FILE")"

if [[ -z "$CHANGED" || "$CHANGED" -eq 0 ]]; then
    rm -f "$BACKUP"
    err "在 $CONF 的有效配置行中未找到 IP: $OLD_IP"
    exit 1
fi

# 写入配置（保留原文件权限）
cat "$TMP_FILE" > "$CONF"

# 若系统有 dnsmasq 命令，先做语法校验，失败则自动回滚
if command -v dnsmasq >/dev/null 2>&1; then
    if ! dnsmasq --test >/dev/null 2>&1; then
        err "dnsmasq 配置语法校验失败，正在自动回滚..."
        cp -p "$BACKUP" "$CONF"
        dnsmasq --test || true
        exit 1
    fi
fi

ok "替换完成：共替换 ${CHANGED} 处 (${OLD_IP} -> ${NEW_IP})"
info "原配置已备份至: $BACKUP"

# 重启 dnsmasq
info "正在重启 dnsmasq..."
if systemctl restart dnsmasq; then
    if systemctl is-active --quiet dnsmasq; then
        ok "dnsmasq 重启成功并正常运行"
    else
        warn "dnsmasq 已执行重启，但当前状态非 active，请检查: systemctl status dnsmasq"
    fi
else
    err "dnsmasq 重启失败！请检查: journalctl -u dnsmasq -n 50"
    exit 1
fi

# 重启 SSR 服务以刷新 DNS
restart_ssr() {
    info "正在检测并重启 SSR 服务..."
    if command -v systemctl >/dev/null 2>&1 && systemctl cat ssr-bash-python.service >/dev/null 2>&1; then
        if systemctl restart ssr-bash-python.service; then
            if systemctl is-active --quiet ssr-bash-python.service; then
                ok "SSR 服务 (ssr-bash-python.service) 重启成功"
            else
                warn "ssr-bash-python.service 已重启，但状态非 active，请检查: systemctl status ssr-bash-python.service"
            fi
        else
            err "ssr-bash-python.service 重启失败！"
            return 1
        fi
    elif command -v systemctl >/dev/null 2>&1 && systemctl cat shadowsocksr.service >/dev/null 2>&1; then
        systemctl restart shadowsocksr.service && ok "SSR 服务 (shadowsocksr.service) 重启成功"
    elif command -v systemctl >/dev/null 2>&1 && systemctl cat ssr.service >/dev/null 2>&1; then
        systemctl restart ssr.service && ok "SSR 服务 (ssr.service) 重启成功"
    elif [[ -x /etc/init.d/ssr-bash-python ]]; then
        /etc/init.d/ssr-bash-python restart && ok "SSR 服务 (/etc/init.d/ssr-bash-python) 重启成功"
    elif [[ -f /usr/local/shadowsocksr/stop.sh && -f /usr/local/shadowsocksr/logrun.sh ]]; then
        bash /usr/local/shadowsocksr/stop.sh >/dev/null 2>&1 || true
        bash /usr/local/shadowsocksr/logrun.sh && ok "SSR 服务 (shadowsocksr/logrun.sh) 重启成功"
    else
        warn "未检测到 SSR 服务，跳过重启 SSR。"
    fi
}

restart_ssr

echo "--------------------------------------------------"
ok "全部操作已完成！"
