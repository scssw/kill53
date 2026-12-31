#!/usr/bin/env bash
set -eu

# 本地和远程 SSR 配置文件路径
LOCAL_SSR="/root/backup/ssr-conf.tar.gz"
REMOTE_SSR="/root/backup/ssr-conf.tar.gz"
# 本地和远程 h-ui 数据库路径
LOCAL_HUI="/usr/local/h-ui/data/h_ui.db"
REMOTE_HUI="/usr/local/h-ui/data/h_ui.db"
# 本地和远程 x-ui 数据库路径
LOCAL_XUI="/etc/x-ui/x-ui.db"
REMOTE_XUI="/etc/x-ui/x-ui.db"
# 本地和远程证书目录路径
LOCAL_CERT_DIR="/root/cert"
REMOTE_CERT_DIR="/root/cert"
# 本地和远程额外证书目录路径
LOCAL_EXTRA_CERT_DIR="/usr/local/h-ui/my_acme_dir/certificates/acme.zerossl.com-v2-dv90"
REMOTE_EXTRA_CERT_DIR="/usr/local/h-ui/my_acme_dir/certificates/acme.zerossl.com-v2-dv90"
# 本地和远程 v2bx 数据目录路径
LOCAL_V2BX_DIR="/etc/V2bX"
REMOTE_V2BX_DIR="/etc/V2bX"
# 本地和远程 s-ui 数据目录路径
LOCAL_SUI_DIR="/usr/local/s-ui/db"
REMOTE_SUI_DIR="/usr/local/s-ui/db"
# 本地和远程 ml (AimiliVPN) 数据与配置路径
LOCAL_ML_DIR="/opt/aimilivpn/vpngate_data"
REMOTE_ML_DIR="/opt/aimilivpn/vpngate_data"
LOCAL_ML_ENV="/etc/default/aimilivpn"
REMOTE_ML_ENV="/etc/default/aimilivpn"
HOSTS_FILE="$HOME/.config/kill53-transfer/hosts"

# 检查命令是否存在
need_cmd() {
  command -v "$1" >/dev/null 2>&1
}

# 检测包管理器
detect_pm() {
  if need_cmd apt-get; then
    echo "apt"
  elif need_cmd yum; then
    echo "yum"
  elif need_cmd dnf; then
    echo "dnf"
  elif need_cmd apk; then
    echo "apk"
  else
    echo ""
  fi
}

# 安装软件包
install_pkg() {
  local pkg="$1"
  local pm
  pm="$(detect_pm)"
  if [[ -z "$pm" ]]; then
    echo "未找到支持的包管理器；请手动安装 $pkg。" >&2
    return 1
  fi

  case "$pm" in
    apt)
      sudo apt-get update -y
      sudo apt-get install -y "$pkg"
      ;;
    yum)
      sudo yum install -y "$pkg"
      ;;
    dnf)
      sudo dnf install -y "$pkg"
      ;;
    apk)
      sudo apk add --no-cache "$pkg"
      ;;
  esac
}

# 确保 rsync 已安装
ensure_rsync() {
  if ! need_cmd rsync; then
    echo "未找到 rsync；正在安装..."
    install_pkg rsync
  fi
}

# 确保 SSH 密钥存在
ensure_ssh_key() {
  if [[ ! -f "$HOME/.ssh/id_rsa" || ! -f "$HOME/.ssh/id_rsa.pub" ]]; then
    echo "未找到 SSH 密钥；正在创建..."
    mkdir -p "$HOME/.ssh"
    ssh-keygen -t rsa -b 2048 -N "" -f "$HOME/.ssh/id_rsa"
  else
    echo "SSH 密钥已存在；跳过。"
  fi
}

# 清理 known_hosts 中已变更的旧主机指纹（兼容默认 22 和自定义端口）
clear_known_host() {
  local host="$1"
  local port="$2"
  local known_hosts="$HOME/.ssh/known_hosts"
  [[ -f "$known_hosts" ]] || return 0
  ssh-keygen -f "$known_hosts" -R "$host" >/dev/null 2>&1 || true
  ssh-keygen -f "$known_hosts" -R "[$host]:$port" >/dev/null 2>&1 || true
}

# 尝试使用密钥认证；若检测到目标主机指纹变更，自动清理旧 known_hosts 记录并重试
try_key_auth() {
  local user="$1"
  local host="$2"
  local port="$3"
  local err_out rc=0
  err_out="$(ssh -p "$port" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
    "${user}@${host}" "true" 2>&1)" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    return 0
  fi
  if printf '%s\n' "$err_out" | grep -qiE 'REMOTE HOST IDENTIFICATION HAS CHANGED|Host key verification failed|Offending .* key in'; then
    echo "检测到目标主机 ${host}:${port} 的 SSH 指纹已变更（可能已重装系统），正在自动清理旧 known_hosts 记录并重试..."
    clear_known_host "$host" "$port"
    rc=0
    ssh -p "$port" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
      "${user}@${host}" "true" >/dev/null 2>&1 || rc=$?
    return "$rc"
  fi
  return "$rc"
}

# 设置密钥认证
setup_key_auth() {
  local user="$1"
  local host="$2"
  local port="$3"

  if try_key_auth "$user" "$host" "$port"; then
    echo "密钥认证已工作；跳过密码输入。"
    return 0
  fi

  if need_cmd ssh-copy-id; then
    echo "将要求输入密码以安装密钥..."
    ssh-copy-id -p "$port" -o StrictHostKeyChecking=accept-new "${user}@${host}"
  else
    echo "将要求输入密码以安装密钥..."
    ssh -p "$port" -o StrictHostKeyChecking=accept-new "${user}@${host}" \
      "mkdir -p ~/.ssh && chmod 700 ~/.ssh"
    ssh -p "$port" -o StrictHostKeyChecking=accept-new "${user}@${host}" \
      "cat >> ~/.ssh/authorized_keys" < "$HOME/.ssh/id_rsa.pub"
  fi
}

# 检查本地文件是否存在
require_file() {
  local path="$1"
  if [[ ! -f "$path" ]]; then
    echo "本地文件未找到: $path" >&2
    exit 1
  fi
}

# 运行备份脚本
run_backup() {
  sudo /bin/bash /usr/local/SSR-Bash-Python/user/backup.sh
}

port_open() {
  local host="$1" port="$2"
  timeout 3 bash -c '>/dev/tcp/"$1"/"$2"' _ "$host" "$port" 2>/dev/null
}

choose_host() {
  local entries=() input
  if [[ -f "$HOSTS_FILE" ]]; then
    mapfile -t entries < <(awk 'NF && !seen[$0]++' "$HOSTS_FILE")
  fi
  if (( ${#entries[@]} )); then
    echo "已保存的目标 IP："
    for i in "${!entries[@]}"; do
      echo "$((i+1))) ${entries[$i]}"
    done
    read -r -p "请输入目标 IP 地址或选择编号: " input
    input="$(echo "$input" | xargs)"
    [[ -n "$input" ]] || { echo "远程 IP 地址是必需的。" >&2; exit 1; }
    if [[ "$input" =~ ^[0-9]+$ ]] && (( input >= 1 && input <= ${#entries[@]} )); then
      remote_ip="${entries[$((input-1))]}"
    else
      remote_ip="$input"
    fi
  else
    read -r -p "远程 IP 地址: " remote_ip
    remote_ip="$(echo "$remote_ip" | xargs)"
    [[ -n "$remote_ip" ]] || { echo "远程 IP 地址是必需的。" >&2; exit 1; }
  fi
}

save_host() {
  mkdir -p "$(dirname "$HOSTS_FILE")"
  touch "$HOSTS_FILE"
  if ! grep -Fxq "$remote_ip" "$HOSTS_FILE"; then printf '%s\n' "$remote_ip" >> "$HOSTS_FILE"; fi
  chmod 600 "$HOSTS_FILE"
}

remote_restart() {
  local service="$1"
  ssh -p "$remote_port" "${remote_user}@${remote_ip}" "/bin/systemctl restart '${service}'"
}

# 仅根据目标机 /usr/local/shadowsocksr/mudb.json 中的端口覆盖同步 SSR 防火墙端口
# 清理目标机旧 SSR 端口规则（保留 SSH、80/443、在用非 SSR 服务及 NAT 转发端口），
# 不从源主机拷贝任何 iptables 规则、SSH 白名单或非 SSR 端口
sync_remote_ssr_iptables() {
  local remote_stamp="$1"
  local ssh_port="${2:-22}"
  ssh -p "$remote_port" "${remote_user}@${remote_ip}" "bash -s -- '$remote_stamp' '$ssh_port'" <<'EOF'
set -eu

stamp="${1:-$(date +%Y%m%d%H%M%S)}"
ssh_port="${2:-22}"
mudb="/usr/local/shadowsocksr/mudb.json"
old_mudb="/usr/local/shadowsocksr/mudb.json.before-transfer.${stamp}"
[ -f "$mudb" ] || { echo "警告：未找到 $mudb，跳过 SSR 防火墙端口放行。" >&2; exit 0; }

py_bin=""
if command -v python3 >/dev/null 2>&1; then
  py_bin="python3"
elif command -v python >/dev/null 2>&1; then
  py_bin="python"
else
  echo "警告：目标主机未找到 python3/python，无法自动放行 SSR 端口。" >&2
  exit 0
fi

if [ -f /etc/iptables.up.rules ]; then
  cp -a /etc/iptables.up.rules "/etc/iptables.up.rules.before-transfer.${stamp}"
fi

"$py_bin" - "$mudb" "$old_mudb" "$ssh_port" <<'PY'
import json
import os
import re
import subprocess
import sys


def which(cmd):
    for d in os.environ.get('PATH', '').split(os.pathsep):
        p = os.path.join(d, cmd)
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    return None


def run_cmd(args, stdin_data=None):
    proc = subprocess.Popen(
        args,
        stdin=subprocess.PIPE if stdin_data is not None else None,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        universal_newlines=True,
    )
    out, err = proc.communicate(stdin_data)
    return proc.returncode, out, err


def load_mudb_ports(path):
    if not path or not os.path.isfile(path):
        return set()
    try:
        with open(path, 'r') as f:
            data = json.load(f)
    except Exception:
        return set()
    if not isinstance(data, list):
        return set()
    return {
        int(u['port'])
        for u in data
        if isinstance(u, dict) and str(u.get('port', '')).isdigit() and 1 <= int(u['port']) <= 65535
    }


def is_ssr_pid(pid):
    try:
        with open('/proc/%s/cmdline' % pid, 'rb') as f:
            cmd = f.read().replace(b'\x00', b' ').decode('utf-8', 'ignore')
        return 'shadowsocksr' in cmd or 'server.py' in cmd
    except Exception:
        return False


def detect_live_non_ssr_ports():
    live = set()
    ss_bin = which('ss')
    if ss_bin:
        rc, out, _ = run_cmd([ss_bin, '-nltup'])
        if rc == 0:
            for line in out.splitlines():
                if not (line.startswith('tcp') or line.startswith('udp')):
                    continue
                pids = re.findall(r'pid=(\d+)', line)
                if pids and all(is_ssr_pid(p) for p in pids):
                    continue
                parts = line.split()
                if len(parts) < 5:
                    continue
                local_addr = parts[4]
                m = re.search(r':(\d+)$', local_addr)
                if m:
                    port = int(m.group(1))
                    if 1 <= port <= 65535:
                        live.add(port)
    return live


def detect_nat_dports(raw_save):
    nat_ports = set()
    in_nat = False
    for line in raw_save.splitlines():
        if line.startswith('*'):
            in_nat = (line.strip() == '*nat')
            continue
        if in_nat and line.startswith('-A PREROUTING '):
            for m in re.finditer(r'--dport (\d+)(?::(\d+))?\b', line):
                p1 = int(m.group(1))
                p2 = int(m.group(2)) if m.group(2) else p1
                if p2 - p1 <= 256:
                    for p in range(p1, p2 + 1):
                        if 1 <= p <= 65535:
                            nat_ports.add(p)
    return nat_ports


mudb_path = sys.argv[1]
old_mudb_path = sys.argv[2]
ssh_port_arg = sys.argv[3]

ports = sorted(load_mudb_ports(mudb_path))
old_ports = load_mudb_ports(old_mudb_path)

protected_base = {22, 80, 443}
if ssh_port_arg.isdigit() and 1 <= int(ssh_port_arg) <= 65535:
    protected_base.add(int(ssh_port_arg))
protected_base |= detect_live_non_ssr_ports()
# 旧 mudb.json 明确属于旧 SSR 端口，除核心基础端口外一律允许覆盖清理
core_protected = {22, 80, 443}
if ssh_port_arg.isdigit() and 1 <= int(ssh_port_arg) <= 65535:
    core_protected.add(int(ssh_port_arg))
protected_base -= (old_ports - core_protected)

port_set = set(ports)
ssr_rule_pat = re.compile(
    r'^-A INPUT (?:'
    r'-p (tcp|udp) -m state --state NEW -m \1 --dport (\d+)|'
    r'-m state --state NEW -p (tcp|udp) -m \3 --dport (\d+)|'
    r'-m state --state NEW -m (tcp|udp) -p \5 --dport (\d+)'
    r') -j ACCEPT$'
)
catchall_block_pat = re.compile(r'^-A INPUT (?:-p (?:all|tcp|udp)\s+)?-j (?:DROP|REJECT)(?:\s|$)')


def extract_ssr_rule_port(line):
    m = ssr_rule_pat.match(line.strip())
    if not m:
        return None
    for idx in (2, 4, 6):
        if m.group(idx):
            return int(m.group(idx))
    return None


def should_remove_old_ssr_rule(line, protected_ports):
    p = extract_ssr_rule_port(line)
    if p is None:
        return False
    # 新 SSR 端口去重重建；非受保护的旧 SSR 端口直接清理覆盖
    if p in port_set:
        return True
    if p in protected_ports:
        return False
    return True


def build_rules(raw_save, add_new=True):
    lines = raw_save.splitlines()
    protected_ports = set(protected_base) | detect_nat_dports(raw_save)
    new_rules = []
    if add_new:
        for p in ports:
            new_rules.append("-A INPUT -p tcp -m state --state NEW -m tcp --dport %d -j ACCEPT" % p)
            new_rules.append("-A INPUT -p udp -m state --state NEW -m udp --dport %d -j ACCEPT" % p)

    has_filter = any(l.strip() == '*filter' for l in lines)
    if not has_filter:
        if not new_rules:
            return raw_save, 0
        payload = '\n'.join(
            lines + [
                '*filter',
                ':INPUT ACCEPT [0:0]',
                ':FORWARD ACCEPT [0:0]',
                ':OUTPUT ACCEPT [0:0]',
            ] + new_rules + ['COMMIT']
        ) + '\n'
        return payload, 0

    out_lines = []
    in_filter = False
    inserted = False
    removed = 0
    for line in lines:
        if line.startswith('*'):
            in_filter = (line.strip() == '*filter')
            out_lines.append(line)
            continue
        if in_filter:
            if should_remove_old_ssr_rule(line, protected_ports):
                p = extract_ssr_rule_port(line)
                if p not in port_set:
                    removed += 1
                continue
            if add_new and not inserted and (catchall_block_pat.match(line) or line.strip() == 'COMMIT'):
                out_lines.extend(new_rules)
                inserted = True
        out_lines.append(line)
    return '\n'.join(out_lines) + '\n', removed


def apply_backend(save_bin, restore_bin, persist_paths=None, add_new=True):
    rc, raw, err = run_cmd([save_bin])
    if rc != 0:
        raise RuntimeError("%s 失败: %s" % (save_bin, err.strip()))
    payload, removed = build_rules(raw, add_new=add_new)
    rc, _, err = run_cmd([restore_bin], stdin_data=payload)
    if rc != 0:
        raise RuntimeError("%s 失败: %s" % (restore_bin, err.strip()))
    if persist_paths:
        rc, saved, err = run_cmd([save_bin])
        if rc != 0:
            raise RuntimeError("%s 保存失败: %s" % (save_bin, err.strip()))
        for persist_path in persist_paths:
            tmp = persist_path + '.new'
            with open(tmp, 'w') as f:
                f.write(saved)
            os.rename(tmp, persist_path)
    return removed


def inspect_backend(save_bin):
    rc, raw, _ = run_cmd([save_bin])
    if rc != 0:
        return False, 0
    protected_ports = set(protected_base) | detect_nat_dports(raw)
    in_filter = False
    blocking = False
    stale_count = 0
    for line in raw.splitlines():
        if line.startswith('*'):
            in_filter = (line.strip() == '*filter')
            continue
        if not in_filter:
            continue
        if line.startswith(':INPUT DROP'):
            blocking = True
        if line.startswith('-A INPUT ') and (' -j DROP' in line or ' -j REJECT' in line):
            blocking = True
        p = extract_ssr_rule_port(line)
        if p is not None and p not in port_set and p not in protected_ports:
            stale_count += 1
    return blocking, stale_count


legacy_save = which('iptables-legacy-save')
legacy_restore = which('iptables-legacy-restore') or which('iptables-restore-legacy')
nft_save = which('iptables-nft-save')
nft_restore = which('iptables-nft-restore')
default_save = which('iptables-save')
default_restore = which('iptables-restore')

# 与 sr.sh / /usr/local/bin/ssr 一致：优先使用 iptables-legacy 并持久化到 /etc/iptables.up.rules
primary_save = legacy_save or default_save
primary_restore = legacy_restore or default_restore
rules_v4_exists = os.path.isfile('/etc/iptables/rules.v4')
default_save_real = os.path.realpath(default_save) if default_save else ''

if primary_save and primary_restore:
    persist = ['/etc/iptables.up.rules']
    if rules_v4_exists and os.path.realpath(primary_save) == default_save_real:
        persist.append('/etc/iptables/rules.v4')
    removed = apply_backend(primary_save, primary_restore, persist_paths=persist, add_new=True)
    print("已通过 %s 覆盖同步 SSR 防火墙：清理旧规则 %d 条，放行新端口 %d 个，已更新 %s" % (
        os.path.basename(primary_restore), removed, len(ports), ', '.join(persist)
    ))
else:
    print("警告：目标主机未找到 iptables-save/iptables-restore，跳过 iptables 规则更新。")

# 若系统同时存在独立的 iptables-nft：有拦截规则时覆盖同步新端口，无拦截但有旧 SSR 规则时也清理残留
if nft_save and nft_restore and os.path.realpath(nft_save) != os.path.realpath(primary_save or ''):
    nft_blocking, nft_stale = inspect_backend(nft_save)
    if nft_blocking:
        nft_persist = ['/etc/iptables/rules.v4'] if (rules_v4_exists and os.path.realpath(nft_save) == default_save_real) else None
        nft_removed = apply_backend(nft_save, nft_restore, persist_paths=nft_persist, add_new=True)
        print("检测到 iptables-nft 存在拦截规则，已清理旧规则 %d 条并同步放行 %d 个 SSR 端口。" % (nft_removed, len(ports)))
    elif nft_stale > 0:
        nft_persist = ['/etc/iptables/rules.v4'] if (rules_v4_exists and os.path.realpath(nft_save) == default_save_real) else None
        nft_removed = apply_backend(nft_save, nft_restore, persist_paths=nft_persist, add_new=False)
        print("检测到 iptables-nft 残留 %d 条旧 SSR 规则，已自动清理。" % nft_removed)
PY

# 仅重放目标主机本地安全钩子（不从源主机带入任何白名单）
hooks_ran=0
if [ -x "/usr/local/sbin/net-scan-cleanup-apply" ]; then
  "/usr/local/sbin/net-scan-cleanup-apply" || true
  hooks_ran=1
fi
if [ -x "/usr/local/sbin/ssh22-whitelist-apply" ]; then
  "/usr/local/sbin/ssh22-whitelist-apply" || true
  hooks_ran=1
fi
if [ "$hooks_ran" -eq 1 ]; then
  if command -v iptables-legacy-save >/dev/null 2>&1; then
    iptables-legacy-save > /etc/iptables.up.rules.new && mv /etc/iptables.up.rules.new /etc/iptables.up.rules
  elif command -v iptables-save >/dev/null 2>&1; then
    iptables-save > /etc/iptables.up.rules.new && mv /etc/iptables.up.rules.new /etc/iptables.up.rules
  fi
fi

# 若目标主机启用了 firewalld，清理旧 SSR 端口并同步放行新 SSR 端口
if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  fw_rm_args=$("$py_bin" - "$mudb" "$old_mudb" "$ssh_port" <<'PY'
import json, os, sys
def load_p(p):
    if not p or not os.path.isfile(p):
        return set()
    try:
        with open(p, 'r') as f:
            d = json.load(f)
        return {int(u['port']) for u in d if isinstance(u, dict) and str(u.get('port', '')).isdigit() and 1 <= int(u['port']) <= 65535}
    except Exception:
        return set()
new_p = load_p(sys.argv[1])
old_p = load_p(sys.argv[2])
keep = {22, 80, 443}
if sys.argv[3].isdigit():
    keep.add(int(sys.argv[3]))
for p in sorted(old_p - new_p - keep):
    print("--remove-port=%d/tcp" % p)
    print("--remove-port=%d/udp" % p)
PY
)
  fw_add_args=$("$py_bin" - "$mudb" <<'PY'
import json, sys
with open(sys.argv[1], 'r') as f:
    data = json.load(f)
ports = sorted({
    int(u['port'])
    for u in data
    if isinstance(u, dict) and str(u.get('port', '')).isdigit() and 1 <= int(u['port']) <= 65535
})
for p in ports:
    print("--add-port=%d/tcp" % p)
    print("--add-port=%d/udp" % p)
PY
)
  if [ -n "$fw_rm_args" ]; then
    # shellcheck disable=SC2086
    firewall-cmd --permanent $fw_rm_args >/dev/null 2>&1 || true
  fi
  if [ -n "$fw_add_args" ]; then
    # shellcheck disable=SC2086
    firewall-cmd --permanent $fw_add_args >/dev/null 2>&1 || true
  fi
  if [ -n "$fw_rm_args" ] || [ -n "$fw_add_args" ]; then
    firewall-cmd --reload >/dev/null 2>&1 || true
    echo "已覆盖同步 firewalld SSR 端口。"
  fi
fi
EOF
}

# 主函数
main() {
  if [[ "$(id -u)" -ne 0 ]]; then
    echo "警告：当前不是以 root 用户运行。您可能需要使用 sudo 来安装软件或访问文件。"
  fi

  ensure_rsync
  ensure_ssh_key

  choose_host
  remote_port=22
  if ! port_open "$remote_ip" "$remote_port"; then
    echo "${remote_ip}:22 无法连接。"
    read -r -p "请输入对方 SSH 端口: " remote_port
  fi
  if [[ ! "$remote_port" =~ ^[0-9]+$ ]] || (( remote_port < 1 || remote_port > 65535 )); then
    echo "无效端口：请输入 1-65535 之间的数字。" >&2
    exit 1
  fi

  remote_user="root"

  # 设置密钥认证
  setup_key_auth "$remote_user" "$remote_ip" "$remote_port"
  save_host

  # 选择传输类型（支持多个数字，用空格分隔，如 "1 3 5"）
  echo "选择传输类型:"
  echo "1) ssr 包"
  echo "2) hui 包"
  echo "3) 证书目录"
  echo "4) xui 数据库"
  echo "5) v2bx 数据"
  echo "6) sui 数据"
  echo "7) ml 转移"
  read -r -p "输入要转移的类型编号（多个用空格分隔，如 1 3 5）: " choices

  # 将输入拆分为数组并去重
  read -r -a choice_array <<< "$choices"
  declare -A seen_choices
  unique_choices=()
  for c in "${choice_array[@]}"; do
    if [[ -n "$c" ]] && [[ -z "${seen_choices[$c]+x}" ]]; then
      seen_choices[$c]=1
      unique_choices+=("$c")
    fi
  done

  # 验证输入是否有效
  for c in "${unique_choices[@]}"; do
    if [[ "$c" != "1" && "$c" != "2" && "$c" != "3" && "$c" != "4" && "$c" != "5" && "$c" != "6" && "$c" != "7" ]]; then
      echo "无效选择: $c。请输入 1-7 之间的数字。" >&2
      exit 1
    fi
  done

  if [[ ${#unique_choices[@]} -eq 0 ]]; then
    echo "未输入任何选择。" >&2
    exit 1
  fi

  # 标记是否需要运行备份脚本（选项1和2需要）
  need_backup=false
  for c in "${unique_choices[@]}"; do
    if [[ "$c" == "1" || "$c" == "2" ]]; then
      need_backup=true
      break
    fi
  done

  # 如果需要，执行一次备份
  if $need_backup; then
    run_backup
  fi

  # 根据选择的编号执行对应传输
  for c in "${unique_choices[@]}"; do
    case "$c" in
      1)
        echo "=== 正在转移 ssr 包 ==="
        require_file "$LOCAL_SSR"
        remote_stamp="$(date +%Y%m%d%H%M%S)"
        ssh -p "$remote_port" "${remote_user}@${remote_ip}" "mkdir -p /root/backup; stamp='$remote_stamp'; for f in /usr/local/shadowsocksr/mudb.json /usr/local/SSR-Bash-Python/timelimit.db; do if [ -f \$f ]; then cp -a \$f \$f.before-transfer.\$stamp; fi; done; if [ -f '$REMOTE_SSR' ]; then cp -a '$REMOTE_SSR' '$REMOTE_SSR.before-transfer.'\$stamp; fi"
        rsync -avz -e "ssh -p $remote_port" "$LOCAL_SSR" "${remote_user}@${remote_ip}:/root/backup/ssr-conf.incoming.tar.gz"
        ssh -p "$remote_port" "${remote_user}@${remote_ip}" "set -e; a=/root/backup/ssr-conf.incoming.tar.gz; tar -tzf \$a | grep -Fxq './mudb.json'; tar -tzf \$a | grep -Fxq './timelimit.db'; /bin/systemctl stop ssr-bash-python.service 2>/dev/null || bash /usr/local/shadowsocksr/stop.sh 2>/dev/null || true; mkdir -p /usr/local/shadowsocksr /usr/local/SSR-Bash-Python; tar -xOf \$a ./mudb.json > /usr/local/shadowsocksr/mudb.json.new; chmod 600 /usr/local/shadowsocksr/mudb.json.new; mv /usr/local/shadowsocksr/mudb.json.new /usr/local/shadowsocksr/mudb.json; tar -xOf \$a ./timelimit.db > /usr/local/SSR-Bash-Python/timelimit.db.new; chmod 755 /usr/local/SSR-Bash-Python/timelimit.db.new; mv /usr/local/SSR-Bash-Python/timelimit.db.new /usr/local/SSR-Bash-Python/timelimit.db; mv \$a '$REMOTE_SSR'"
        sync_remote_ssr_iptables "$remote_stamp" "$remote_port"
        ssh -p "$remote_port" "${remote_user}@${remote_ip}" "/bin/systemctl restart ssr-bash-python.service 2>/dev/null || bash /usr/local/shadowsocksr/logrun.sh"
        ;;
      2)
        echo "=== 正在转移 hui 包 ==="
        require_file "$LOCAL_HUI"
        ssh -p "$remote_port" "${remote_user}@${remote_ip}" "mkdir -p /usr/local/h-ui/data; if [ -f '$REMOTE_HUI' ]; then cp -a '$REMOTE_HUI' '$REMOTE_HUI.before-transfer.'\$(date +%Y%m%d%H%M%S); fi"
        rsync -avz -e "ssh -p $remote_port" "$LOCAL_HUI" "${remote_user}@${remote_ip}:$REMOTE_HUI"
        remote_restart h-ui
        ;;
      3)
        echo "=== 正在转移证书目录 ==="
        if [[ ! -d "$LOCAL_CERT_DIR" ]]; then
          echo "本地目录未找到: $LOCAL_CERT_DIR" >&2
          exit 1
        fi
        ssh -p "$remote_port" "${remote_user}@${remote_ip}" "mkdir -p \"$REMOTE_CERT_DIR\""
        rsync -avz -e "ssh -p $remote_port" "${LOCAL_CERT_DIR}/" "${remote_user}@${remote_ip}:${REMOTE_CERT_DIR}/"
        if [[ -d "$LOCAL_EXTRA_CERT_DIR" ]]; then
          ssh -p "$remote_port" "${remote_user}@${remote_ip}" "mkdir -p \"$REMOTE_EXTRA_CERT_DIR\""
          rsync -avz -e "ssh -p $remote_port" "${LOCAL_EXTRA_CERT_DIR}/" "${remote_user}@${remote_ip}:${REMOTE_EXTRA_CERT_DIR}/"
        else
          echo "可选目录未找到，跳过: $LOCAL_EXTRA_CERT_DIR"
        fi
        ;;
      4)
        echo "=== 正在转移 xui 数据库 ==="
        require_file "$LOCAL_XUI"
        ssh -p "$remote_port" "${remote_user}@${remote_ip}" "mkdir -p /etc/x-ui; if [ -f '$REMOTE_XUI' ]; then cp -a '$REMOTE_XUI' '$REMOTE_XUI.before-transfer.'\$(date +%Y%m%d%H%M%S); fi"
        rsync -avz -e "ssh -p $remote_port" "$LOCAL_XUI" "${remote_user}@${remote_ip}:$REMOTE_XUI"
        remote_restart x-ui
        ;;
      5)
        echo "=== 正在转移 v2bx 数据 ==="
        if [[ ! -d "$LOCAL_V2BX_DIR" ]]; then
          echo "本地目录未找到: $LOCAL_V2BX_DIR" >&2
          exit 1
        fi
        ssh -p "$remote_port" "${remote_user}@${remote_ip}" "mkdir -p '$REMOTE_V2BX_DIR'; if [ -d '$REMOTE_V2BX_DIR' ] && [ \"\$(ls -A '$REMOTE_V2BX_DIR' 2>/dev/null)\" ]; then cp -a '$REMOTE_V2BX_DIR' '${REMOTE_V2BX_DIR}.before-transfer.'\$(date +%Y%m%d%H%M%S); fi"
        rsync -avz -e "ssh -p $remote_port" "${LOCAL_V2BX_DIR}/" "${remote_user}@${remote_ip}:${REMOTE_V2BX_DIR}/"
        ssh -p "$remote_port" "${remote_user}@${remote_ip}" "/bin/systemctl restart V2bX 2>/dev/null || /bin/systemctl restart v2bx 2>/dev/null || true"
        ;;
      6)
        echo "=== 正在转移 sui 数据 ==="
        if [[ ! -d "$LOCAL_SUI_DIR" ]]; then
          echo "本地目录未找到: $LOCAL_SUI_DIR" >&2
          exit 1
        fi
        ssh -p "$remote_port" "${remote_user}@${remote_ip}" "mkdir -p '$REMOTE_SUI_DIR'; if [ -d '$REMOTE_SUI_DIR' ] && [ \"\$(ls -A '$REMOTE_SUI_DIR' 2>/dev/null)\" ]; then cp -a '$REMOTE_SUI_DIR' '${REMOTE_SUI_DIR}.before-transfer.'\$(date +%Y%m%d%H%M%S); fi"
        rsync -avz -e "ssh -p $remote_port" "${LOCAL_SUI_DIR}/" "${remote_user}@${remote_ip}:${REMOTE_SUI_DIR}/"
        ssh -p "$remote_port" "${remote_user}@${remote_ip}" "/bin/systemctl restart sui 2>/dev/null || /bin/systemctl restart s-ui 2>/dev/null || true"
        ;;
      7)
        echo "=== 正在转移 ml 数据和配置 ==="
        if [[ ! -d "$LOCAL_ML_DIR" ]]; then
          echo "本地目录未找到: $LOCAL_ML_DIR" >&2
          exit 1
        fi
        remote_stamp="$(date +%Y%m%d%H%M%S)"
        ssh -p "$remote_port" "${remote_user}@${remote_ip}" "set -e; stamp='$remote_stamp'; if ! command -v rsync >/dev/null 2>&1; then if command -v apt-get >/dev/null 2>&1; then apt-get update -y && apt-get install -y rsync; elif command -v dnf >/dev/null 2>&1; then dnf install -y rsync; elif command -v yum >/dev/null 2>&1; then yum install -y rsync; elif command -v apk >/dev/null 2>&1; then apk add --no-cache rsync; else echo '目标机未找到 rsync 且无法自动安装，请手动安装 rsync。' >&2; exit 1; fi; fi; if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet aimilivpn.service 2>/dev/null; then systemctl stop aimilivpn.service || true; fi; mkdir -p '$REMOTE_ML_DIR'; if [ -d '$REMOTE_ML_DIR' ] && [ \"\$(ls -A '$REMOTE_ML_DIR' 2>/dev/null)\" ]; then cp -a '$REMOTE_ML_DIR' '${REMOTE_ML_DIR}.before-transfer.'\$stamp; fi; if [ -f '$REMOTE_ML_ENV' ]; then cp -a '$REMOTE_ML_ENV' '${REMOTE_ML_ENV}.before-transfer.'\$stamp; fi"
        rsync -avz --delete \
          --exclude='public_ip.txt' \
          --exclude='vpngate.log' \
          --exclude='logs/' \
          --exclude='*.tmp' \
          -e "ssh -p $remote_port" \
          "${LOCAL_ML_DIR}/" "${remote_user}@${remote_ip}:${REMOTE_ML_DIR}/"
        if [[ -f "$LOCAL_ML_ENV" ]]; then
          ssh -p "$remote_port" "${remote_user}@${remote_ip}" "mkdir -p \"\$(dirname '$REMOTE_ML_ENV')\""
          rsync -avz -e "ssh -p $remote_port" "$LOCAL_ML_ENV" "${remote_user}@${remote_ip}:$REMOTE_ML_ENV"
        fi
        ssh -p "$remote_port" "${remote_user}@${remote_ip}" "if command -v systemctl >/dev/null 2>&1 && { [ -f /etc/systemd/system/aimilivpn.service ] || [ -f /lib/systemd/system/aimilivpn.service ]; }; then systemctl restart aimilivpn.service && echo '目标机已安装 ml，已重启 aimilivpn.service 生效。'; else echo 'ml 数据和配置已转移完成；在目标机运行 bash <(curl -Ls https://raw.githubusercontent.com/scssw/mili/refs/heads/main/install.sh) 即可直接安装并启用。'; fi"
        ;;
    esac
  done

  echo "完成。"
}

main "$@"
