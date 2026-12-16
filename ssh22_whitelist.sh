#!/usr/bin/env bash
set -euo pipefail

CHAIN="SSH22_WHITELIST"
PORT="22"
WHITELIST_FILE="/etc/ssh22_whitelist.list"
APPLY_SCRIPT="/usr/local/sbin/ssh22-whitelist-apply"
RESTORE_HOOK="/etc/network/if-pre-up.d/ssh22-whitelist"
IPTABLES_RULES_FILE="/etc/iptables.up.rules"
SSR_DIR="/usr/local/SSR-Bash-Python"
SSR_SCRIPTS=(
    "$SSR_DIR/server.sh"
    "$SSR_DIR/user.sh"
    "$SSR_DIR/servercheck.sh"
    "$SSR_DIR/dev.sh"
    "$SSR_DIR/iptables2.sh"
    "$SSR_DIR/user/add.sh"
    "$SSR_DIR/user/easyadd.sh"
    "$SSR_DIR/user/edit.sh"
)
IPTABLES_BIN=""
IPTABLES_SAVE_BIN=""
IPTABLES_RESTORE_BIN=""

need_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        echo "请用 root 运行：sudo bash $0"
        exit 1
    fi
}

need_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "缺少命令：$1"
        exit 1
    fi
}

cmd_path() {
    command -v "$1" 2>/dev/null || true
}

chain_exists_with() {
    local bin="$1"
    [[ -n "$bin" ]] && "$bin" -nL "$CHAIN" >/dev/null 2>&1
}

has_append_rules_with_save() {
    local bin="$1"
    [[ -n "$bin" ]] || return 1
    "$bin" 2>/dev/null | awk '$1 == "-A" { found = 1; exit } END { exit !found }'
}

select_iptables_backend() {
    local default_iptables default_save default_restore legacy_iptables legacy_save legacy_restore nft_iptables nft_save nft_restore

    default_iptables="$(cmd_path iptables)"
    default_save="$(cmd_path iptables-save)"
    default_restore="$(cmd_path iptables-restore)"
    legacy_iptables="$(cmd_path iptables-legacy)"
    legacy_save="$(cmd_path iptables-legacy-save)"
    legacy_restore="$(cmd_path iptables-legacy-restore)"
    nft_iptables="$(cmd_path iptables-nft)"
    nft_save="$(cmd_path iptables-nft-save)"
    nft_restore="$(cmd_path iptables-nft-restore)"

    if chain_exists_with "$legacy_iptables"; then
        IPTABLES_BIN="$legacy_iptables"
        IPTABLES_SAVE_BIN="${legacy_save:-$default_save}"
        IPTABLES_RESTORE_BIN="${legacy_restore:-$default_restore}"
    elif chain_exists_with "$nft_iptables"; then
        IPTABLES_BIN="$nft_iptables"
        IPTABLES_SAVE_BIN="${nft_save:-$default_save}"
        IPTABLES_RESTORE_BIN="${nft_restore:-$default_restore}"
    elif has_append_rules_with_save "$legacy_save"; then
        IPTABLES_BIN="${legacy_iptables:-$default_iptables}"
        IPTABLES_SAVE_BIN="${legacy_save:-$default_save}"
        IPTABLES_RESTORE_BIN="${legacy_restore:-$default_restore}"
    else
        IPTABLES_BIN="$default_iptables"
        IPTABLES_SAVE_BIN="$default_save"
        IPTABLES_RESTORE_BIN="$default_restore"
    fi

    if [[ -z "$IPTABLES_BIN" || -z "$IPTABLES_SAVE_BIN" ]]; then
        echo "缺少命令：iptables 或 iptables-save"
        exit 1
    fi
}

iptables_cmd() {
    "$IPTABLES_BIN" "$@"
}

iptables_save_cmd() {
    "$IPTABLES_SAVE_BIN" "$@"
}

validate_ip_or_cidr() {
    local item="$1"
    local ip="${item%/*}"
    local cidr=""

    if [[ "$item" == */* ]]; then
        cidr="${item#*/}"
        [[ "$cidr" =~ ^[0-9]+$ ]] || return 1
        (( cidr >= 0 && cidr <= 32 )) || return 1
    fi

    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1

    local IFS=.
    local -a octets
    read -r -a octets <<< "$ip"
    local octet
    for octet in "${octets[@]}"; do
        [[ "$octet" =~ ^[0-9]+$ ]] || return 1
        (( octet >= 0 && octet <= 255 )) || return 1
    done
}

ensure_chain() {
    if ! iptables_cmd -nL "$CHAIN" >/dev/null 2>&1; then
        iptables_cmd -N "$CHAIN"
    fi

    while iptables_cmd -C "$CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT >/dev/null 2>&1; do
        iptables_cmd -D "$CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    done
    iptables_cmd -I "$CHAIN" 1 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

    while iptables_cmd -C "$CHAIN" -j DROP >/dev/null 2>&1; do
        iptables_cmd -D "$CHAIN" -j DROP
    done
    iptables_cmd -A "$CHAIN" -j DROP

    while iptables_cmd -C INPUT -p tcp --dport "$PORT" -j "$CHAIN" >/dev/null 2>&1; do
        iptables_cmd -D INPUT -p tcp --dport "$PORT" -j "$CHAIN"
    done
    iptables_cmd -I INPUT 1 -p tcp --dport "$PORT" -j "$CHAIN"
}

whitelist_file_has_entries() {
    [[ -f "$WHITELIST_FILE" ]] || return 1
    awk '
        /^[[:space:]]*($|#)/ { next }
        { found = 1; exit }
        END { exit !found }
    ' "$WHITELIST_FILE"
}

restore_chain_from_whitelist_file() {
    local item

    if ! iptables_cmd -nL "$CHAIN" >/dev/null 2>&1; then
        iptables_cmd -N "$CHAIN"
    fi

    iptables_cmd -F "$CHAIN"
    iptables_cmd -A "$CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

    while IFS= read -r item; do
        item="${item%%#*}"
        item="${item//[[:space:]]/}"
        [[ -z "$item" ]] && continue
        if validate_ip_or_cidr "$item"; then
            iptables_cmd -A "$CHAIN" -s "$item" -j ACCEPT
        else
            echo "跳过白名单文件中的无效项：$item"
        fi
    done < "$WHITELIST_FILE"

    iptables_cmd -A "$CHAIN" -j DROP
    while iptables_cmd -C INPUT -p tcp --dport "$PORT" -j "$CHAIN" >/dev/null 2>&1; do
        iptables_cmd -D INPUT -p tcp --dport "$PORT" -j "$CHAIN"
    done
    iptables_cmd -I INPUT 1 -p tcp --dport "$PORT" -j "$CHAIN"
}

repair_existing_whitelist() {
    if iptables_cmd -nL "$CHAIN" >/dev/null 2>&1; then
        ensure_chain
        install_restore_files
        echo "已修复现有白名单规则：22 端口跳转已放到 INPUT 链最前。"
    elif whitelist_file_has_entries; then
        restore_chain_from_whitelist_file
        install_restore_files
        echo "已根据 $WHITELIST_FILE 恢复 22 端口白名单规则。"
    fi
}

install_restore_files() {
    mkdir -p "$(dirname "$RESTORE_HOOK")"
    mkdir -p "$(dirname "$APPLY_SCRIPT")"

    cat > "$APPLY_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail

CHAIN="SSH22_WHITELIST"
PORT="22"
WHITELIST_FILE="/etc/ssh22_whitelist.list"
IPTABLES_BIN="$IPTABLES_BIN"

if [[ ! -x "\$IPTABLES_BIN" || ! -f "\$WHITELIST_FILE" ]]; then
    exit 0
fi

if ! "\$IPTABLES_BIN" -nL "\$CHAIN" >/dev/null 2>&1; then
    "\$IPTABLES_BIN" -N "\$CHAIN"
fi

"\$IPTABLES_BIN" -F "\$CHAIN"
"\$IPTABLES_BIN" -A "\$CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

while IFS= read -r item; do
    [[ -z "\$item" || "\$item" == \#* ]] && continue
    "\$IPTABLES_BIN" -A "\$CHAIN" -s "\$item" -j ACCEPT
done < "\$WHITELIST_FILE"

"\$IPTABLES_BIN" -A "\$CHAIN" -j DROP

while "\$IPTABLES_BIN" -C INPUT -p tcp --dport "\$PORT" -j "\$CHAIN" >/dev/null 2>&1; do
    "\$IPTABLES_BIN" -D INPUT -p tcp --dport "\$PORT" -j "\$CHAIN"
done
"\$IPTABLES_BIN" -I INPUT 1 -p tcp --dport "\$PORT" -j "\$CHAIN"
EOF
    chmod +x "$APPLY_SCRIPT"

    cat > "$RESTORE_HOOK" <<EOF
#!/bin/sh
[ -x "$APPLY_SCRIPT" ] && "$APPLY_SCRIPT"
exit 0
EOF
    chmod +x "$RESTORE_HOOK"

    install_ssr_restore_hook
}

patch_one_ssr_script() {
    local script_path="$1"
    [[ -f "$script_path" && -w "$script_path" ]] || return 0
    grep -Eq '^[[:space:]]*iptables-restore[[:space:]]*<[[:space:]]*/etc/iptables\.up\.rules[[:space:]]*$' "$script_path" || return 0

    local tmp_file rc=0
    tmp_file="$(mktemp)"
    awk -v apply_script="$APPLY_SCRIPT" '
        {
            lines[NR] = $0
        }
        END {
            changed = 0
            for (i = 1; i <= NR; i++) {
                line = lines[i]
                print line
                if (line ~ /^[[:space:]]*iptables-restore[[:space:]]*<[[:space:]]*\/etc\/iptables\.up\.rules[[:space:]]*$/) {
                    next_line = (i < NR) ? lines[i + 1] : ""
                    if (index(next_line, apply_script) == 0) {
                        indent = ""
                        if (match(line, /^[[:space:]]*/)) {
                            indent = substr(line, RSTART, RLENGTH)
                        }
                        print indent "[ -x " apply_script " ] && " apply_script
                        changed = 1
                    }
                }
            }
            if (!changed) exit 10
        }
    ' "$script_path" > "$tmp_file" || rc=$?
    if [[ "$rc" -eq 10 ]]; then
        rm -f "$tmp_file"
        return 0
    elif [[ "$rc" -ne 0 ]]; then
        rm -f "$tmp_file"
        return 0
    fi

    if bash -n "$tmp_file" >/dev/null 2>&1; then
        cp -a "$script_path" "${script_path}.bak.$(date +%Y%m%d%H%M%S)"
        cp "$tmp_file" "$script_path"
    fi
    rm -f "$tmp_file"
}

install_ssr_restore_hook() {
    local script_path
    for script_path in "${SSR_SCRIPTS[@]}"; do
        patch_one_ssr_script "$script_path"
    done
}

sync_iptables_rules_file() {
    local mode="${1:-whitelist}"
    local tmp_file backup_file

    if [[ ! -e "$IPTABLES_RULES_FILE" ]]; then
        return 0
    fi

    # Never replace the whole SSR rules file with iptables-save output: it may
    # contain persistent rules which are not currently loaded. Surgically sync
    # only the SSH22_WHITELIST chain (and TCP/22 allow rule), keeping every
    # other rule intact.
    tmp_file="$(mktemp "${IPTABLES_RULES_FILE}.tmp.XXXXXX")"
    if awk -v mode="$mode" -v chain="$CHAIN" -v port="$PORT" -v wf="$WHITELIST_FILE" '
        BEGIN {
            in_filter = 0
            has_chain_decl = 0
            has_jump = 0
            has_accept22 = 0
            n_items = 0
            if (mode == "whitelist" && wf != "") {
                while ((getline wline < wf) > 0) {
                    sub(/#.*/, "", wline)
                    gsub(/[[:space:]]+/, "", wline)
                    if (wline != "") {
                        if (index(wline, "/") == 0) {
                            wline = wline "/32"
                        }
                        items[++n_items] = wline
                    }
                }
                close(wf)
            }
        }
        function emit_chain_rules(    i) {
            print "-A " chain " -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
            for (i = 1; i <= n_items; i++) {
                print "-A " chain " -s " items[i] " -j ACCEPT"
            }
            print "-A " chain " -j DROP"
        }
        /^\*filter[[:space:]]*$/ {
            in_filter = 1
            print
            next
        }
        /^\*/ && $0 !~ /^\*filter[[:space:]]*$/ {
            in_filter = 0
            print
            next
        }
        !in_filter {
            print
            next
        }
        # Strip existing SSH22_WHITELIST chain declaration, jumps, and rules
        $0 ~ ("^:" chain "[[:space:]]") { next }
        $1 == "-A" && $2 == chain { next }
        $1 == "-A" && $2 == "INPUT" && $0 ~ ("(^|[[:space:]])-j[[:space:]]+" chain "([[:space:]]|$)") { next }
        $1 == "-A" && $2 == "INPUT" && $0 ~ ("--dport[[:space:]]+" port "([[:space:]]|$)") && $0 ~ /(^|[[:space:]])-j[[:space:]]+ACCEPT([[:space:]]|$)/ {
            has_accept22 = 1
        }
        # Before the first rule in *filter, emit :SSH22_WHITELIST declaration if whitelist mode
        mode == "whitelist" && !has_chain_decl && /^-/ {
            print ":" chain " - [0:0]"
            has_chain_decl = 1
        }
        # Before the first -A INPUT rule, emit the jump to SSH22_WHITELIST
        mode == "whitelist" && !has_jump && /^-A INPUT[[:space:]]/ {
            print "-A INPUT -p tcp -m tcp --dport " port " -j " chain
            has_jump = 1
        }
        /^COMMIT[[:space:]]*$/ {
            if (mode == "whitelist") {
                if (!has_chain_decl) {
                    print ":" chain " - [0:0]"
                    has_chain_decl = 1
                }
                if (!has_jump) {
                    print "-A INPUT -p tcp -m tcp --dport " port " -j " chain
                    has_jump = 1
                }
                emit_chain_rules()
            } else if (!has_accept22) {
                print "-A INPUT -p tcp --dport " port " -j ACCEPT"
                has_accept22 = 1
            }
            print
            in_filter = 0
            next
        }
        { print }
    ' "$IPTABLES_RULES_FILE" > "$tmp_file"; then
        if cmp -s "$IPTABLES_RULES_FILE" "$tmp_file"; then
            rm -f "$tmp_file"
            echo "$IPTABLES_RULES_FILE 中的白名单规则已是最新，无需更新。"
            return 0
        fi
        if [[ -n "$IPTABLES_RESTORE_BIN" ]] && ! "$IPTABLES_RESTORE_BIN" --test < "$tmp_file" >/dev/null 2>&1; then
            rm -f "$tmp_file"
            echo "警告：生成的 $IPTABLES_RULES_FILE 未通过 iptables-restore --test 校验；原文件保持不变。"
            return 0
        fi
        backup_file="${IPTABLES_RULES_FILE}.bak.$(date +%Y%m%d%H%M%S)"
        cp -a "$IPTABLES_RULES_FILE" "$backup_file"
        chmod --reference="$IPTABLES_RULES_FILE" "$tmp_file" 2>/dev/null || chmod 600 "$tmp_file"
        chown --reference="$IPTABLES_RULES_FILE" "$tmp_file" 2>/dev/null || true
        mv "$tmp_file" "$IPTABLES_RULES_FILE"
        if [[ "$mode" == "whitelist" ]]; then
            echo "已同步 $CHAIN 规则到：$IPTABLES_RULES_FILE（其他 SSR/系统规则保持不变）"
        else
            echo "已从 $IPTABLES_RULES_FILE 移除 $CHAIN 并确保 TCP/$PORT 放行。"
        fi
        echo "旧规则备份为：$backup_file"
    else
        rm -f "$tmp_file"
        echo "警告：同步 $IPTABLES_RULES_FILE 失败，原文件保持不变。"
    fi
}

print_whitelist_sources() {
    iptables_save_cmd | awk -v chain="$CHAIN" '
        $1 == "-A" && $2 == chain && $0 ~ /(^| )-j ACCEPT( |$)/ {
            source = ""
            for (i = 1; i <= NF; i++) {
                if ($i == "-s" && (i + 1) <= NF) {
                    source = $(i + 1)
                    break
                }
            }
            if (source != "") {
                print source
            }
        }
    '
}

persist_whitelist() {
    install_restore_files

    if iptables_cmd -nL "$CHAIN" >/dev/null 2>&1; then
        print_whitelist_sources > "$WHITELIST_FILE"
    else
        : > "$WHITELIST_FILE"
    fi

    echo "已持久化白名单到：$WHITELIST_FILE"
    echo "已安装独立开机恢复钩子：$RESTORE_HOOK"
    echo "当前使用 iptables 后端：$IPTABLES_BIN"
    sync_iptables_rules_file whitelist
}

read_batch_items() {
    local line item
    BATCH_ITEMS=()

    echo "请输入 IP 或 CIDR，例如：1.2.3.4 或 1.2.3.0/24"
    echo "支持一行多个，空格/逗号分隔；输入空行后生效。"

    while true; do
        read -r line || true
        [[ -z "${line//[[:space:]]/}" ]] && break

        line="${line//,/ }"
        for item in $line; do
            BATCH_ITEMS+=("$item")
        done
    done
}

insert_allow_rule() {
    local item="$1"

    if iptables_cmd -C "$CHAIN" -s "$item" -j ACCEPT >/dev/null 2>&1; then
        echo "已存在：$item"
        return
    fi

    local drop_line
    drop_line="$(iptables_cmd -nL "$CHAIN" --line-numbers | awk '$2 == "DROP" {print $1; exit}')"
    if [[ -n "$drop_line" ]]; then
        iptables_cmd -I "$CHAIN" "$drop_line" -s "$item" -j ACCEPT
    else
        iptables_cmd -A "$CHAIN" -s "$item" -j ACCEPT
        iptables_cmd -A "$CHAIN" -j DROP
    fi

    echo "已添加：$item"
}

add_whitelist() {
    local ssh_ip="${SSH_CLIENT:-}"
    ssh_ip="${ssh_ip%% *}"
    if [[ -n "${ssh_ip:-}" ]]; then
        echo "当前 SSH 来源 IP 可能是：$ssh_ip"
        echo "如果你想保留当前连接来源，请把它也加入白名单。"
    fi

    read_batch_items
    if [[ "${#BATCH_ITEMS[@]}" -eq 0 ]]; then
        echo "未输入任何 IP。"
        return
    fi

    local -a valid_items=()
    local item
    for item in "${BATCH_ITEMS[@]}"; do
        if validate_ip_or_cidr "$item"; then
            valid_items+=("$item")
        else
            echo "跳过无效输入：$item"
        fi
    done

    if [[ "${#valid_items[@]}" -eq 0 ]]; then
        echo "没有有效 IP，未修改规则。"
        return
    fi

    ensure_chain
    for item in "${valid_items[@]}"; do
        insert_allow_rule "$item"
    done

    persist_whitelist
}

list_whitelist() {
    if ! iptables_cmd -nL "$CHAIN" >/dev/null 2>&1; then
        echo "当前没有启用 22 端口白名单。"
        return
    fi

    echo "当前 22 端口白名单："
    print_whitelist_sources | awk '
        NF > 0 {
            printf "%s. %s\n", ++n, $1
        }
        END {
            if (n == 0) print "无白名单 IP。启用状态下，新 SSH 连接会被拒绝。"
        }
    '
}

copy_whitelist() {
    if ! iptables_cmd -nL "$CHAIN" >/dev/null 2>&1; then
        echo "当前没有启用 22 端口白名单。"
        return
    fi

    local output
    output="$(print_whitelist_sources | awk '
        NF > 0 {
            sub(/\/32$/, "", $1)
            print $1
        }
    ')"
    if [[ -z "$output" ]]; then
        echo "无白名单 IP。"
        return
    fi

    printf '%s\n' "$output"
}

delete_one_source() {
    local item="$1"
    local deleted=0

    while iptables_cmd -C "$CHAIN" -s "$item" -j ACCEPT >/dev/null 2>&1; do
        iptables_cmd -D "$CHAIN" -s "$item" -j ACCEPT
        deleted=1
    done

    if [[ "$deleted" -eq 1 ]]; then
        echo "已删除：$item"
    else
        echo "未找到：$item"
    fi
}

delete_whitelist() {
    if ! iptables_cmd -nL "$CHAIN" >/dev/null 2>&1; then
        echo "当前没有启用 22 端口白名单。"
        return
    fi

    read_batch_items
    if [[ "${#BATCH_ITEMS[@]}" -eq 0 ]]; then
        echo "未输入任何 IP。"
        return
    fi

    local item
    for item in "${BATCH_ITEMS[@]}"; do
        if validate_ip_or_cidr "$item"; then
            delete_one_source "$item"
        else
            echo "跳过无效输入：$item"
        fi
    done

    persist_whitelist
}

restore_open() {
    while iptables_cmd -C INPUT -p tcp --dport "$PORT" -j "$CHAIN" >/dev/null 2>&1; do
        iptables_cmd -D INPUT -p tcp --dport "$PORT" -j "$CHAIN"
    done

    if iptables_cmd -nL "$CHAIN" >/dev/null 2>&1; then
        iptables_cmd -F "$CHAIN"
        iptables_cmd -X "$CHAIN"
    fi

    # Put an unconditional SSH allow before any later INPUT restrictions.
    while iptables_cmd -C INPUT -p tcp --dport "$PORT" -j ACCEPT >/dev/null 2>&1; do
        iptables_cmd -D INPUT -p tcp --dport "$PORT" -j ACCEPT
    done
    iptables_cmd -I INPUT 1 -p tcp --dport "$PORT" -j ACCEPT

    rm -f "$WHITELIST_FILE" "$RESTORE_HOOK" "$APPLY_SCRIPT"
    echo "已恢复：22 端口不再使用白名单限制。"
    sync_iptables_rules_file open
    echo "已删除本脚本的持久化文件。"
}

show_menu() {
    clear || true
    echo "SSH 22 端口白名单管理"
    echo "======================"
    echo "1. 添加 22 端口白名单 IP"
    echo "2. 查看白名单 IP"
    echo "3. 删除白名单 IP"
    echo "4. 恢复 22 端口开放"
    echo "5. 复制白名单"
    echo "0. 退出"
    echo
    printf "请选择："
}

main() {
    need_root
    select_iptables_backend
    repair_existing_whitelist

    local choice
    while true; do
        show_menu
        read -r choice || exit 0
        case "$choice" in
            1) add_whitelist ;;
            2) list_whitelist ;;
            3) delete_whitelist ;;
            4) restore_open ;;
            5) copy_whitelist ;;
            0) exit 0 ;;
            *) echo "无效选项。" ;;
        esac
        echo
        read -r -p "按回车返回菜单..." _
    done
}

main "$@"
