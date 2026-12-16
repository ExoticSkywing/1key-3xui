#!/usr/bin/env bash
# 01-sys-tune.sh -- Debian/Ubuntu VPS kernel network tuning (BBR + FQ + QUIC/Hy2 + Swap)
# Idempotent, RAM-adaptive, --dry-run capable.

set -euo pipefail

DRY_RUN=0
SKIP_SWAP=0

SYSCTL_MAIN="/etc/sysctl.conf"
SYSCTL_BACKUP="/etc/sysctl.conf.bak-pre-proxy-tune"
SYSCTL_DROPIN="/etc/sysctl.d/99-zzz-proxy-tune.conf"
SWAPFILE="/swapfile"
SWAP_SIZE_MIB=1024

# Conflicting keys from legacy tuning scripts (e.g. tcp.sh / ./box) that must be
# commented out in /etc/sysctl.conf because Debian `sysctl --system` applies
# /etc/sysctl.conf LAST, overriding /etc/sysctl.d/*.conf.
CONFLICT_KEYS=(
    "net.ipv4.tcp_timestamps"
    "net.ipv4.tcp_syn_retries"
    "net.ipv4.tcp_synack_retries"
    "net.ipv4.tcp_rmem"
    "net.ipv4.tcp_wmem"
    "net.core.rmem_max"
    "net.core.wmem_max"
    "net.core.default_qdisc"
    "net.ipv4.tcp_congestion_control"
    "net.core.rmem_default"
    "net.core.wmem_default"
    "net.ipv4.tcp_slow_start_after_idle"
    "net.ipv4.tcp_mtu_probing"
    "net.ipv4.tcp_fastopen"
    "net.ipv4.tcp_notsent_lowat"
    "net.ipv4.udp_rmem_min"
    "net.ipv4.udp_wmem_min"
)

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
Usage: 01-sys-tune.sh [OPTIONS]

Tune a Debian/Ubuntu VPS kernel for VLESS+Reality (TCP BBR+FQ) and Hysteria2 (QUIC/UDP).

Options:
  --dry-run      Show detected values and planned changes without modifying the system
  --skip-swap    Do not create a 1 GiB /swapfile on <= 1536 MiB RAM hosts
  -h, --help     Show this help message
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            --skip-swap)
                SKIP_SWAP=1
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

require_root_if_live() {
    if [[ "$DRY_RUN" -eq 0 && "$EUID" -ne 0 ]]; then
        log_err "This script must be run as root (or pass --dry-run to preview)."
        exit 1
    fi
}

detect_mem_mib() {
    awk '/^MemTotal:/ { printf "%d", int($2 / 1024) }' /proc/meminfo
}

detect_swap_mib() {
    awk '/^SwapTotal:/ { printf "%d", int($2 / 1024) }' /proc/meminfo
}

detect_primary_iface() {
    local iface=""
    iface=$(ip -4 -o route show default 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')
    if [[ -z "$iface" ]]; then
        iface=$(ip -6 -o route show default 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')
    fi
    printf '%s' "$iface"
}

build_conflict_regex() {
    local joined=""
    local k
    for k in "${CONFLICT_KEYS[@]}"; do
        local esc="${k//./\\.}"
        if [[ -z "$joined" ]]; then
            joined="$esc"
        else
            joined="${joined}|${esc}"
        fi
    done
    printf '^[[:space:]]*(%s)[[:space:]]*=' "$joined"
}

sanitize_sysctl_conf() {
    if [[ ! -f "$SYSCTL_MAIN" ]]; then
        log_info "${SYSCTL_MAIN} not present; no legacy override conflicts."
        return 0
    fi

    local regex
    regex="$(build_conflict_regex)"

    local matches
    matches="$(grep -nE "$regex" "$SYSCTL_MAIN" || true)"

    if [[ -z "$matches" ]]; then
        log_ok "No conflicting keys found in ${SYSCTL_MAIN}."
        return 0
    fi

    log_warn "Found conflicting active keys in ${SYSCTL_MAIN} (Debian applies it after /etc/sysctl.d/*.conf):"
    printf '%s\n' "$matches" | sed 's/^/    /'

    if [[ "$DRY_RUN" -eq 1 ]]; then
        if [[ ! -f "$SYSCTL_BACKUP" ]]; then
            log_dry "Would back up ${SYSCTL_MAIN} -> ${SYSCTL_BACKUP}"
        else
            log_dry "Backup ${SYSCTL_BACKUP} already exists; would keep original backup untouched"
        fi
        log_dry "Would comment out matching conflicting lines in ${SYSCTL_MAIN} with '# [disabled-by-proxy-tune] '"
        return 0
    fi

    if [[ ! -f "$SYSCTL_BACKUP" ]]; then
        cp -a "$SYSCTL_MAIN" "$SYSCTL_BACKUP"
        log_ok "Backed up ${SYSCTL_MAIN} -> ${SYSCTL_BACKUP}"
    else
        log_info "Preserving existing backup ${SYSCTL_BACKUP}"
    fi

    local tmp_file
    tmp_file="$(mktemp)"
    awk -v re="$regex" '
        $0 ~ re { print "# [disabled-by-proxy-tune] " $0; next }
        { print }
    ' "$SYSCTL_MAIN" > "$tmp_file"
    chmod 644 "$tmp_file"
    mv "$tmp_file" "$SYSCTL_MAIN"
    log_ok "Commented out conflicting keys in ${SYSCTL_MAIN}."
}

render_sysctl_dropin() {
    local ram_mib="$1"
    local tcp_buf_max="$2"
    local tcp_label="$3"
    local include_swappiness="$4"

    cat <<EOF
# Clean proxy/BBR/QUIC(Hysteria2) network tuning
# Managed by 01-sys-tune.sh (detected RAM: ${ram_mib} MiB -> TCP max: ${tcp_label})

# 1. Official BBR + Fair Queue pacing
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# 2. BBR-friendly TCP behavior
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_syn_retries = 4
net.ipv4.tcp_synack_retries = 4
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_notsent_lowat = 131072

# 3. Right-sized buffers: ${tcp_label} TCP max + 16 MiB core max for QUIC/Hy2 UDP
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 131072 ${tcp_buf_max}
net.ipv4.tcp_wmem = 4096 65536 ${tcp_buf_max}
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
EOF

    if [[ "$include_swappiness" -eq 1 ]]; then
        cat <<'EOF'

# 4. Conservative swap usage on low-RAM proxy host
vm.swappiness = 10
EOF
    fi
}

write_and_apply_sysctl() {
    local ram_mib="$1"
    local tcp_buf_max="$2"
    local tcp_label="$3"
    local include_swappiness="$4"
    local iface="$5"

    local content
    content="$(render_sysctl_dropin "$ram_mib" "$tcp_buf_max" "$tcp_label" "$include_swappiness")"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry "Would write ${SYSCTL_DROPIN}:"
        printf '%s\n' "$content" | sed 's/^/    /'
        log_dry "Would run: modprobe tcp_bbr (best-effort) && sysctl --system"
        if [[ -n "$iface" ]]; then
            log_dry "Would run: tc qdisc replace dev ${iface} root fq"
        fi
        return 0
    fi

    mkdir -p /etc/sysctl.d
    local tmp_dropin
    tmp_dropin="$(mktemp)"
    printf '%s\n' "$content" > "$tmp_dropin"
    chmod 644 "$tmp_dropin"

    if [[ -f "$SYSCTL_DROPIN" ]] && cmp -s "$tmp_dropin" "$SYSCTL_DROPIN"; then
        rm -f "$tmp_dropin"
        log_ok "${SYSCTL_DROPIN} is already up to date."
    else
        mv "$tmp_dropin" "$SYSCTL_DROPIN"
        log_ok "Wrote ${SYSCTL_DROPIN}"
    fi

    # Load BBR module if built as a module
    if command -v modprobe >/dev/null 2>&1; then
        modprobe tcp_bbr 2>/dev/null || true
    fi

    log_info "Applying sysctl --system ..."
    sysctl --system >/dev/null
    log_ok "sysctl --system applied."

    if [[ -n "$iface" ]]; then
        if command -v tc >/dev/null 2>&1; then
            if tc qdisc replace dev "$iface" root fq 2>/dev/null; then
                log_ok "Applied live qdisc 'fq' on ${iface}."
            else
                log_warn "Could not replace qdisc on ${iface} (virtual/unsupported interface?)."
            fi
        else
            log_warn "'tc' (iproute2) not found; skipping live qdisc replacement (default_qdisc=fq will take effect on new interfaces/reboot)."
        fi
    else
        log_warn "Could not detect default-route interface; skipped 'tc qdisc replace'."
    fi
}

setup_swap_if_needed() {
    local ram_mib="$1"
    local swap_mib="$2"

    if [[ "$SKIP_SWAP" -eq 1 ]]; then
        log_info "Swap check skipped (--skip-swap)."
        return 0
    fi

    if [[ "$ram_mib" -gt 1536 ]]; then
        log_info "RAM is ${ram_mib} MiB (> 1536 MiB); 1 GiB swapfile not required."
        return 0
    fi

    if [[ "$swap_mib" -ge 512 ]]; then
        log_ok "Swap is already ${swap_mib} MiB (>= 512 MiB); skipping swapfile creation."
        return 0
    fi

    if grep -qE "^${SWAPFILE}[[:space:]]" /proc/swaps 2>/dev/null; then
        log_ok "${SWAPFILE} is already active in /proc/swaps."
        return 0
    fi

    if [[ -e "$SWAPFILE" ]]; then
        log_warn "${SWAPFILE} already exists on disk but is not active; refusing to overwrite automatically."
        log_warn "Inspect it manually or remove it and re-run this script."
        return 0
    fi

    local avail_mib
    avail_mib="$(df -Pm / | awk 'NR==2 {print $4}')"
    if [[ -z "$avail_mib" || "$avail_mib" -lt 2048 ]]; then
        log_warn "Free disk space on / is ${avail_mib:-unknown} MiB (< 2048 MiB); skipping ${SWAP_SIZE_MIB} MiB swapfile creation for safety."
        return 0
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry "RAM (${ram_mib} MiB <= 1536 MiB) and Swap (${swap_mib} MiB < 512 MiB); would create ${SWAP_SIZE_MIB} MiB ${SWAPFILE}:"
        log_dry "  dd if=/dev/zero of=${SWAPFILE} bs=1M count=${SWAP_SIZE_MIB}"
        log_dry "  chmod 600 ${SWAPFILE} && mkswap ${SWAPFILE} && swapon ${SWAPFILE}"
        log_dry "  append '${SWAPFILE} none swap sw 0 0' to /etc/fstab (if absent)"
        return 0
    fi

    log_info "Creating ${SWAP_SIZE_MIB} MiB swapfile at ${SWAPFILE} (RAM=${ram_mib} MiB, Swap=${swap_mib} MiB)..."
    local root_fstype
    root_fstype="$(df -T / | awk 'NR==2 {print $2}')"
    if [[ "$root_fstype" == "btrfs" ]]; then
        truncate -s 0 "$SWAPFILE"
        if command -v chattr >/dev/null 2>&1; then
            chattr +C "$SWAPFILE" 2>/dev/null || true
        fi
    fi

    dd if=/dev/zero of="$SWAPFILE" bs=1M count="$SWAP_SIZE_MIB" status=none
    chmod 600 "$SWAPFILE"
    mkswap "$SWAPFILE" >/dev/null
    swapon "$SWAPFILE"

    if ! grep -qE "^[[:space:]]*${SWAPFILE}[[:space:]]" /etc/fstab 2>/dev/null; then
        printf '%s none swap sw 0 0\n' "$SWAPFILE" >> /etc/fstab
        log_ok "Persisted ${SWAPFILE} in /etc/fstab."
    fi
    log_ok "Enabled ${SWAP_SIZE_MIB} MiB swapfile at ${SWAPFILE}."
}

print_effective_summary() {
    local iface="$1"
    log_info "Effective kernel parameters:"
    local keys=(
        net.core.default_qdisc
        net.ipv4.tcp_congestion_control
        net.ipv4.tcp_timestamps
        net.ipv4.tcp_mtu_probing
        net.ipv4.tcp_slow_start_after_idle
        net.ipv4.tcp_notsent_lowat
        net.core.rmem_max
        net.core.wmem_max
        net.ipv4.tcp_rmem
        net.ipv4.tcp_wmem
    )
    local k v
    for k in "${keys[@]}"; do
        v="$(sysctl -n "$k" 2>/dev/null || echo 'N/A')"
        printf '    %-36s = %s\n' "$k" "$v"
    done
    if [[ -n "$iface" ]] && command -v tc >/dev/null 2>&1; then
        printf '    %-36s = %s\n' "tc qdisc (${iface})" "$(tc qdisc show dev "$iface" 2>/dev/null | head -n 1)"
    fi
    printf '    %-36s = %s MiB\n' "SwapTotal" "$(detect_swap_mib)"
}

main() {
    parse_args "$@"
    require_root_if_live

    local ram_mib swap_mib iface tcp_buf_max tcp_label include_swappiness
    ram_mib="$(detect_mem_mib)"
    swap_mib="$(detect_swap_mib)"
    iface="$(detect_primary_iface)"

    if [[ "$ram_mib" -le 1536 ]]; then
        tcp_buf_max=8388608
        tcp_label="8 MiB (low-RAM safe under tcp_mem pressure ceiling)"
        include_swappiness=1
    else
        tcp_buf_max=16777216
        tcp_label="16 MiB"
        include_swappiness=0
    fi

    log_info "Detected: RAM=${ram_mib} MiB, Swap=${swap_mib} MiB, Primary NIC=${iface:-none}"
    log_info "Selected TCP max buffer: ${tcp_buf_max} bytes (${tcp_label})"

    sanitize_sysctl_conf
    setup_swap_if_needed "$ram_mib" "$swap_mib"
    write_and_apply_sysctl "$ram_mib" "$tcp_buf_max" "$tcp_label" "$include_swappiness" "$iface"

    if [[ "$DRY_RUN" -eq 0 ]]; then
        print_effective_summary "$iface"
        log_ok "01-sys-tune.sh completed successfully."
    else
        log_dry "Dry-run complete. No system changes were made."
    fi
}

main "$@"
