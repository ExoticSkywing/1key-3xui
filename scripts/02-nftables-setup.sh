#!/usr/bin/env bash
# 02-nftables-setup.sh -- Configure nftables for Hysteria2 UDP port hopping & 3x-ui panel guard
# Idempotent, dual-stack (IPv4 + IPv6), validated with `nft -c` before reload, --dry-run capable.

set -euo pipefail

DRY_RUN=0
PANEL_PORT=""
HOP_RANGE="20000-40000"
HY2_PORT="443"
REMOVE_PANEL_GUARD=0
ALLOW_IPS=()

NFT_MAIN="/etc/nftables.conf"
NFT_MAIN_BACKUP="/etc/nftables.conf.bak-pre-proxy"
NFT_DIR="/etc/nftables.d"
NFT_PORTHOP="${NFT_DIR}/hy2-porthop.conf"
NFT_GUARD="${NFT_DIR}/xui-guard.conf"
NFT_BACKUP_DIR=""

cleanup_tmp() {
    if [[ -n "${NFT_BACKUP_DIR:-}" && -d "$NFT_BACKUP_DIR" ]]; then
        rm -rf "$NFT_BACKUP_DIR"
    fi
}
trap cleanup_tmp EXIT

# --- Logging helpers ---
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_GREEN='\033[0;32m'
    C_YELLOW='\033[0;33m'
    C_RED='\033[0;31m'
    C_CYAN='\033[0;36m'
    C_RESET='\033[0m'
else
    C_GREEN='' C_YELLOW='' C_RED='' C_CYAN='' C_RESET=''
fi

log_info() { printf '%b[INFO]%b %s\n' "$C_CYAN" "$C_RESET" "$*"; }
log_ok()   { printf '%b[ OK ]%b %s\n' "$C_GREEN" "$C_RESET" "$*"; }
log_warn() { printf '%b[WARN]%b %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
log_err()  { printf '%b[ERR ]%b %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
log_dry()  { printf '%b[DRY ]%b %s\n' "$C_YELLOW" "$C_RESET" "$*"; }

usage() {
    cat <<'EOF'
Usage: 02-nftables-setup.sh [OPTIONS]

Configure nftables with dual-stack Hysteria2 UDP port hopping and optional 3x-ui panel guard.

Options:
  --panel-port <PORT>       3x-ui panel TCP port to guard (allows loopback + --allow-ip, drops all else)
  --allow-ip <IP>           Allow IPv4/IPv6 (or CIDR) to reach --panel-port (repeatable, optional)
  --hop-range <START-END>   UDP port-hopping range redirected to --hy2-port (default: 20000-40000)
  --hy2-port <PORT>         Hysteria2 UDP listen port (default: 443)
  --remove-panel-guard      Remove /etc/nftables.d/xui-guard.conf and delete live 'table inet xui_guard'
  --dry-run                 Preview rules and validate syntax without modifying files or live rules
  -h, --help                Show this help message

Examples:
  02-nftables-setup.sh --hop-range 20000-40000 --hy2-port 443
  02-nftables-setup.sh --hop-range 20000-40000 --remove-panel-guard
  02-nftables-setup.sh --panel-port 2053 --allow-ip 198.51.100.10 --allow-ip 2001:db8::1
EOF
}

require_value() {
    local flag="$1"
    if [[ $# -lt 2 || -z "$2" ]]; then
        log_err "Option ${flag} requires a value."
        exit 1
    fi
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --panel-port)
                require_value "$@"
                PANEL_PORT="$2"
                shift 2
                ;;
            --allow-ip)
                require_value "$@"
                ALLOW_IPS+=("$2")
                shift 2
                ;;
            --hop-range)
                require_value "$@"
                HOP_RANGE="$2"
                shift 2
                ;;
            --hy2-port)
                require_value "$@"
                HY2_PORT="$2"
                shift 2
                ;;
            --remove-panel-guard)
                REMOVE_PANEL_GUARD=1
                shift
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_err "Unknown option: $1"
                usage >&2
                exit 1
                ;;
        esac
    done
}

validate_port() {
    local name="$1"
    local val="$2"
    if [[ ! "$val" =~ ^[0-9]+$ ]] || (( val < 1 || val > 65535 )); then
        log_err "Invalid ${name}: '${val}' (must be an integer between 1 and 65535)."
        exit 1
    fi
}

validate_hop_range() {
    local range="$1"
    if [[ ! "$range" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        log_err "Invalid --hop-range: '${range}' (expected format START-END, e.g. 20000-40000)."
        exit 1
    fi
    local start="${BASH_REMATCH[1]}"
    local end="${BASH_REMATCH[2]}"
    if (( start < 1 || end > 65535 || start >= end )); then
        log_err "Invalid --hop-range: '${range}' (require 1 <= START < END <= 65535)."
        exit 1
    fi
}

# Echoes 'ipv4' or 'ipv6' if valid IP/CIDR, exits non-zero otherwise.
classify_ip() {
    local raw="$1"
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$raw" <<'PY'
import ipaddress, sys
val = sys.argv[1]
try:
    net = ipaddress.ip_network(val, strict=False)
except ValueError:
    sys.exit(1)
print("ipv6" if net.version == 6 else "ipv4")
PY
        return $?
    fi

    # Fallback validation when python3 is absent
    if [[ "$raw" == *:* ]]; then
        if [[ "$raw" =~ ^[0-9a-fA-F:]+(/[0-9]{1,3})?$ ]]; then
            echo "ipv6"
            return 0
        fi
        return 1
    fi
    if [[ "$raw" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ ]]; then
        echo "ipv4"
        return 0
    fi
    return 1
}

validate_inputs() {
    validate_port "--hy2-port" "$HY2_PORT"
    validate_hop_range "$HOP_RANGE"

    if [[ "$REMOVE_PANEL_GUARD" -eq 1 && ( -n "$PANEL_PORT" || "${#ALLOW_IPS[@]}" -gt 0 ) ]]; then
        log_err "--remove-panel-guard cannot be combined with --panel-port or --allow-ip."
        exit 1
    fi

    if [[ -n "$PANEL_PORT" ]]; then
        validate_port "--panel-port" "$PANEL_PORT"
    elif [[ "${#ALLOW_IPS[@]}" -gt 0 ]]; then
        log_err "--allow-ip requires --panel-port to be specified."
        exit 1
    fi

    local ip family
    for ip in "${ALLOW_IPS[@]+"${ALLOW_IPS[@]}"}"; do
        if ! family="$(classify_ip "$ip")"; then
            log_err "Invalid --allow-ip value: '${ip}' (expected valid IPv4/IPv6 address or CIDR)."
            exit 1
        fi
        log_info "Allowlist entry validated: ${ip} (${family})"
    done
}

require_root_if_live() {
    if [[ "$DRY_RUN" -eq 0 && "$EUID" -ne 0 ]]; then
        log_err "This script must be run as root (or pass --dry-run to preview)."
        exit 1
    fi
}

ensure_nftables_installed() {
    if command -v nft >/dev/null 2>&1; then
        log_ok "nftables is installed ($(nft --version 2>/dev/null || echo 'nft'))."
        return 0
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry "nftables not found; would run: apt-get update -qq && apt-get install -y nftables"
        return 0
    fi

    log_info "Installing nftables..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq nftables
    log_ok "Installed nftables."
}

render_default_nftables_conf() {
    cat <<'EOF'
#!/usr/sbin/nft -f

flush ruleset

table inet filter {
	chain input {
		type filter hook input priority filter;
	}
	chain forward {
		type filter hook forward priority filter;
	}
	chain output {
		type filter hook output priority filter;
	}
}

include "/etc/nftables.d/*.conf"
EOF
}

render_porthop_conf() {
    cat <<EOF
# Hysteria2 UDP port-hopping (IPv4 + IPv6 dual-stack)
# Managed by 02-nftables-setup.sh
table inet hy2_porthop {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        udp dport ${HOP_RANGE} redirect to :${HY2_PORT}
    }
}
EOF
}

render_guard_conf() {
    cat <<EOF
# 3x-ui panel TCP port guard (IPv4 + IPv6 dual-stack)
# Managed by 02-nftables-setup.sh
table inet xui_guard {
    chain input {
        type filter hook input priority filter; policy accept;
        iif "lo" tcp dport ${PANEL_PORT} accept
EOF

    local ip family
    for ip in "${ALLOW_IPS[@]+"${ALLOW_IPS[@]}"}"; do
        family="$(classify_ip "$ip")"
        if [[ "$family" == "ipv6" ]]; then
            printf '        ip6 saddr %s tcp dport %s accept\n' "$ip" "$PANEL_PORT"
        else
            printf '        ip saddr %s tcp dport %s accept\n' "$ip" "$PANEL_PORT"
        fi
    done

    cat <<EOF
        tcp dport ${PANEL_PORT} drop
    }
}
EOF
}

ensure_main_nft_include() {
    local include_regex='^[[:space:]]*include[[:space:]]+["'\'']/etc/nftables\.d/\*\.conf["'\'']'

    if [[ ! -f "$NFT_MAIN" ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry "${NFT_MAIN} does not exist; would create default skeleton with include \"/etc/nftables.d/*.conf\"."
            return 0
        fi
        render_default_nftables_conf > "$NFT_MAIN"
        chmod 755 "$NFT_MAIN"
        log_ok "Created ${NFT_MAIN} with include \"/etc/nftables.d/*.conf\"."
        return 0
    fi

    if grep -qE "$include_regex" "$NFT_MAIN"; then
        log_ok "${NFT_MAIN} already includes /etc/nftables.d/*.conf."
        return 0
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry "Would back up ${NFT_MAIN} -> ${NFT_MAIN_BACKUP} (once) and append: include \"/etc/nftables.d/*.conf\""
        return 0
    fi

    if [[ ! -f "$NFT_MAIN_BACKUP" ]]; then
        cp -a "$NFT_MAIN" "$NFT_MAIN_BACKUP"
        log_ok "Backed up ${NFT_MAIN} -> ${NFT_MAIN_BACKUP}"
    fi

    printf '\ninclude "/etc/nftables.d/*.conf"\n' >> "$NFT_MAIN"
    log_ok "Appended include \"/etc/nftables.d/*.conf\" to ${NFT_MAIN}."
}

dry_run_preview() {
    local porthop_content="$1"
    local guard_content="$2"

    log_dry "Would write ${NFT_PORTHOP}:"
    printf '%s\n' "$porthop_content" | sed 's/^/    /'

    if [[ "$REMOVE_PANEL_GUARD" -eq 1 ]]; then
        if [[ -f "$NFT_GUARD" ]]; then
            log_dry "Would remove ${NFT_GUARD} and flush/delete live 'table inet xui_guard' (if loaded)."
        else
            log_dry "${NFT_GUARD} is not present; would still ensure live 'table inet xui_guard' is deleted (if loaded)."
        fi
    elif [[ -n "$PANEL_PORT" ]]; then
        log_dry "Would write ${NFT_GUARD}:"
        printf '%s\n' "$guard_content" | sed 's/^/    /'
        if [[ "${#ALLOW_IPS[@]}" -eq 0 ]]; then
            log_info "Note: No --allow-ip given; only loopback (lo) will be allowed to reach TCP:${PANEL_PORT}."
        fi
    else
        log_info "No --panel-port given; pure port-hopping mode will touch only ${NFT_PORTHOP} and leave any existing ${NFT_GUARD} untouched."
    fi

    if command -v nft >/dev/null 2>&1; then
        local combined
        combined=$'flush ruleset\n'"${porthop_content}"
        if [[ -n "$guard_content" ]]; then
            combined="${combined}"$'\n'"${guard_content}"
        fi
        if printf '%s\n' "$combined" | nft -c -f - >/dev/null 2>&1; then
            log_ok "Dry-run syntax check passed via 'nft -c -f -'."
        else
            log_warn "Dry-run 'nft -c -f -' check returned non-zero (may require root CAP_NET_ADMIN on some kernels)."
        fi
    fi

    log_dry "Would validate with: nft -c -f ${NFT_MAIN}"
    log_dry "Would reload live with: nft -f ${NFT_MAIN}"
    log_dry "Would enable service: systemctl enable nftables.service"
    log_dry "Dry-run complete. No system changes were made."
}

apply_live_config() {
    local porthop_content="$1"
    local guard_content="$2"

    mkdir -p "$NFT_DIR"

    # Stage backup of any existing drop-ins so we can rollback cleanly if `nft -c` fails
    NFT_BACKUP_DIR="$(mktemp -d)"

    local had_porthop=0 had_guard=0
    if [[ -f "$NFT_PORTHOP" ]]; then
        cp -a "$NFT_PORTHOP" "${NFT_BACKUP_DIR}/hy2-porthop.conf"
        had_porthop=1
    fi
    if [[ -f "$NFT_GUARD" ]]; then
        cp -a "$NFT_GUARD" "${NFT_BACKUP_DIR}/xui-guard.conf"
        had_guard=1
    fi

    printf '%s\n' "$porthop_content" > "$NFT_PORTHOP"
    chmod 644 "$NFT_PORTHOP"
    log_ok "Wrote ${NFT_PORTHOP}"

    if [[ "$REMOVE_PANEL_GUARD" -eq 1 ]]; then
        if [[ -f "$NFT_GUARD" ]]; then
            rm -f "$NFT_GUARD"
            log_ok "Removed ${NFT_GUARD}"
        else
            log_info "${NFT_GUARD} already absent."
        fi
    elif [[ -n "$PANEL_PORT" ]]; then
        printf '%s\n' "$guard_content" > "$NFT_GUARD"
        chmod 644 "$NFT_GUARD"
        log_ok "Wrote ${NFT_GUARD}"
        if [[ "${#ALLOW_IPS[@]}" -eq 0 ]]; then
            log_info "Note: No --allow-ip given; only loopback (lo) can reach TCP:${PANEL_PORT}."
        fi
    else
        log_info "--panel-port not specified; pure port-hopping mode left any existing ${NFT_GUARD} untouched."
    fi

    log_info "Validating ${NFT_MAIN} with 'nft -c -f ${NFT_MAIN}'..."
    if ! nft -c -f "$NFT_MAIN"; then
        log_err "nftables syntax/validation check FAILED! Rolling back drop-in changes..."
        if [[ "$had_porthop" -eq 1 ]]; then
            cp -a "${NFT_BACKUP_DIR}/hy2-porthop.conf" "$NFT_PORTHOP"
        else
            rm -f "$NFT_PORTHOP"
        fi
        if [[ -n "$PANEL_PORT" || "$REMOVE_PANEL_GUARD" -eq 1 ]]; then
            if [[ "$had_guard" -eq 1 ]]; then
                cp -a "${NFT_BACKUP_DIR}/xui-guard.conf" "$NFT_GUARD"
            else
                rm -f "$NFT_GUARD"
            fi
        fi
        exit 1
    fi
    log_ok "Validation passed (nft -c -f ${NFT_MAIN})."

    rm -rf "$NFT_BACKUP_DIR"
    NFT_BACKUP_DIR=""

    # If /etc/nftables.conf does not begin with flush ruleset, clear our managed tables first to stay idempotent
    local has_flush=0
    if grep -qE '^[[:space:]]*flush[[:space:]]+ruleset' "$NFT_MAIN"; then
        has_flush=1
    else
        log_warn "${NFT_MAIN} does not contain 'flush ruleset'; removing prior managed tables before reload for idempotency."
        nft delete table inet hy2_porthop 2>/dev/null || true
        if [[ -n "$PANEL_PORT" || "$REMOVE_PANEL_GUARD" -eq 1 ]]; then
            nft flush table inet xui_guard 2>/dev/null || true
            nft delete table inet xui_guard 2>/dev/null || true
        fi
    fi

    log_info "Reloading nftables live..."
    nft -f "$NFT_MAIN"
    log_ok "Live nftables rules reloaded."

    if [[ "$REMOVE_PANEL_GUARD" -eq 1 ]]; then
        if nft list table inet xui_guard >/dev/null 2>&1; then
            nft flush table inet xui_guard 2>/dev/null || true
            nft delete table inet xui_guard 2>/dev/null || true
        fi
        log_ok "Ensured live 'table inet xui_guard' is removed."
    fi

    if command -v systemctl >/dev/null 2>&1; then
        systemctl enable nftables.service >/dev/null 2>&1 || true
        if [[ "$has_flush" -eq 1 ]]; then
            systemctl start nftables.service >/dev/null 2>&1 || true
        fi
        log_ok "Enabled nftables.service."
    fi

    log_info "Active hy2_porthop table:"
    nft list table inet hy2_porthop | sed 's/^/    /'
    if nft list table inet xui_guard >/dev/null 2>&1; then
        log_info "Active xui_guard table:"
        nft list table inet xui_guard | sed 's/^/    /'
    fi
}

main() {
    parse_args "$@"
    validate_inputs
    require_root_if_live

    ensure_nftables_installed
    ensure_main_nft_include

    local porthop_content guard_content=""
    porthop_content="$(render_porthop_conf)"
    if [[ -n "$PANEL_PORT" ]]; then
        guard_content="$(render_guard_conf)"
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        dry_run_preview "$porthop_content" "$guard_content"
    else
        apply_live_config "$porthop_content" "$guard_content"
        log_ok "02-nftables-setup.sh completed successfully."
    fi
}

main "$@"
