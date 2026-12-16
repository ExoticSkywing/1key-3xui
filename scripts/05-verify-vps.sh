#!/usr/bin/env bash
# 05-verify-vps.sh -- Strictly read-only end-to-end VPS verification for dual-443 3x-ui node
# Checks OS/RAM/swap, sysctl, tc qdisc, nftables, panel listen binding, x-ui/Xray version & config.json,
# Reality SNI TLS 1.3 + H2 + RTT, Hy2 Brutal/udpHop/Salamander/rejectUnknownSni, summary perms, sockets, IP & bandwidth.

set -euo pipefail

PANEL_PORT=""
SKIP_SPEEDTEST=0

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

XUI_DB="/etc/x-ui/x-ui.db"
XUI_INSTALL_ENV="/etc/x-ui/install-result.env"
XUI_CONFIG_JSON="/usr/local/x-ui/bin/config.json"
SUMMARY_FILE="/root/1key-3xui-summary.txt"
SYSCTL_MAIN="/etc/sysctl.conf"
SYSCTL_DROPIN="/etc/sysctl.d/99-zzz-proxy-tune.conf"

DETECTED_PANEL_PORT=""
DETECTED_PANEL_LISTEN=""
DETECTED_PANEL_SSL=0
EFFECTIVE_PANEL_PORT=""
PANEL_IS_LOOPBACK=0
NFT_PORTHOP_RANGE=""
NFT_GUARD_ACTIVE_FOR_PORT=0
DETECTED_REALITY_PORT="443"
DETECTED_HY2_PORT="443"

BROWSER_UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

# --- Logging helpers ---
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_GREEN='\033[0;32m'
    C_YELLOW='\033[0;33m'
    C_RED='\033[0;31m'
    C_CYAN='\033[0;36m'
    C_BOLD='\033[1m'
    C_RESET='\033[0m'
else
    C_GREEN='' C_YELLOW='' C_RED='' C_CYAN='' C_BOLD='' C_RESET=''
fi

section() { printf '\n%b=== %s ===%b\n' "$C_BOLD" "$*" "$C_RESET"; }
log_info() { printf '%b[INFO]%b %s\n' "$C_CYAN" "$C_RESET" "$*"; }
log_pass() { PASS_COUNT=$((PASS_COUNT + 1)); printf '%b[PASS]%b %s\n' "$C_GREEN" "$C_RESET" "$*"; }
log_warn() { WARN_COUNT=$((WARN_COUNT + 1)); printf '%b[WARN]%b %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
log_fail() { FAIL_COUNT=$((FAIL_COUNT + 1)); printf '%b[FAIL]%b %s\n' "$C_RED" "$C_RESET" "$*"; }

usage() {
    cat <<'EOF'
Usage: 05-verify-vps.sh [OPTIONS]

Run a strictly read-only health, stealth & configuration audit on a 3x-ui dual-protocol VPS.

Options:
  --panel-port <PORT>   Verify nftables xui_guard and socket listener for the 3x-ui panel TCP port
                        (auto-detected from /etc/x-ui/x-ui.db if omitted)
  --skip-speedtest      Skip local VPS outbound bandwidth checks (Vultr Tokyo & Cloudflare)
  -h, --help            Show this help message
EOF
}

require_value() {
    local flag="$1"
    if [[ $# -lt 2 || -z "$2" ]]; then
        printf '[ERR ] Option %s requires a value.\n' "$flag" >&2
        exit 1
    fi
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --panel-port)
                require_value "$@"
                PANEL_PORT="$2"
                if [[ ! "$PANEL_PORT" =~ ^[0-9]+$ ]] || (( PANEL_PORT < 1 || PANEL_PORT > 65535 )); then
                    printf '[ERR ] Invalid --panel-port: %s\n' "$PANEL_PORT" >&2
                    exit 1
                fi
                shift 2
                ;;
            --skip-speedtest)
                SKIP_SPEEDTEST=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                printf '[ERR ] Unknown option: %s\n' "$1" >&2
                usage >&2
                exit 1
                ;;
        esac
    done
}

detect_primary_iface() {
    local iface=""
    iface=$(ip -4 -o route show default 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')
    if [[ -z "$iface" ]]; then
        iface=$(ip -6 -o route show default 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')
    fi
    printf '%s' "$iface"
}

detect_panel_settings() {
    if command -v python3 >/dev/null 2>&1; then
        local out
        out="$(python3 - "$XUI_DB" "$XUI_INSTALL_ENV" <<'PY'
import os, sqlite3, sys

db_path, env_path = sys.argv[1], sys.argv[2]
port = ""
listen = ""
cert = ""
key = ""

if os.path.isfile(db_path) and os.access(db_path, os.R_OK):
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
        for k, v in conn.execute(
            "SELECT key, value FROM settings WHERE key IN ('webPort','webListen','webCertFile','webKeyFile')"
        ):
            val = "" if v is None else str(v).strip()
            if k == "webPort":
                port = val
            elif k == "webListen":
                listen = val
            elif k == "webCertFile":
                cert = val
            elif k == "webKeyFile":
                key = val
        conn.close()
    except Exception:
        pass

if not port and os.path.isfile(env_path) and os.access(env_path, os.R_OK):
    try:
        with open(env_path, encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.strip()
                if line.startswith("XUI_PANEL_PORT="):
                    port = line.split("=", 1)[1].strip().strip('"').strip("'")
                    break
    except Exception:
        pass

ssl_on = "1" if (cert and key and os.path.isfile(cert) and os.path.isfile(key)) else "0"
print(f"{port}|{listen}|{ssl_on}")
PY
)"
        IFS='|' read -r DETECTED_PANEL_PORT DETECTED_PANEL_LISTEN DETECTED_PANEL_SSL <<<"$out"
    fi

    EFFECTIVE_PANEL_PORT="${PANEL_PORT:-$DETECTED_PANEL_PORT}"

    # Determine whether live panel binding is loopback-only
    if [[ "$DETECTED_PANEL_LISTEN" == "127.0.0.1" || "$DETECTED_PANEL_LISTEN" == "::1" || "$DETECTED_PANEL_LISTEN" == "localhost" ]]; then
        PANEL_IS_LOOPBACK=1
    fi

    if [[ -n "$EFFECTIVE_PANEL_PORT" ]] && command -v ss >/dev/null 2>&1; then
        local sock_lines
        sock_lines="$(ss -H -tln "sport = :${EFFECTIVE_PANEL_PORT}" 2>/dev/null || true)"
        if [[ -n "$sock_lines" ]]; then
            local non_lo=0
            local local_addr
            while read -r _ _ _ local_addr _; do
                [[ -z "${local_addr:-}" ]] && continue
                case "$local_addr" in
                    127.0.0.1:*|"[::1]:"*|"::1:"*) ;;
                    *) non_lo=1 ;;
                esac
            done <<<"$sock_lines"
            if [[ "$non_lo" -eq 0 ]]; then
                PANEL_IS_LOOPBACK=1
            else
                PANEL_IS_LOOPBACK=0
            fi
        fi
    fi
}

check_system_basics() {
    section "1. OS / Kernel / RAM / Swap"
    if [[ "$EUID" -ne 0 ]]; then
        log_warn "Not running as root; nftables, ss process names, /root summary, and x-ui DB/config checks may be limited."
    fi

    local os_pretty="unknown"
    if [[ -r /etc/os-release ]]; then
        os_pretty="$(awk -F= '/^PRETTY_NAME=/{gsub(/^"|"$/,"",$2); print $2; exit}' /etc/os-release)"
    fi
    local kernel arch cpus
    kernel="$(uname -r)"
    arch="$(uname -m)"
    cpus="$(nproc 2>/dev/null || echo '?')"

    RAM_MIB="$(awk '/^MemTotal:/ { printf "%d", int($2 / 1024) }' /proc/meminfo)"
    SWAP_MIB="$(awk '/^SwapTotal:/ { printf "%d", int($2 / 1024) }' /proc/meminfo)"

    log_info "OS: ${os_pretty} | Kernel: ${kernel} | Arch: ${arch} | vCPU: ${cpus}"
    log_info "Memory: RAM=${RAM_MIB} MiB | Swap=${SWAP_MIB} MiB"

    if [[ "$RAM_MIB" -le 1536 && "$SWAP_MIB" -lt 512 ]]; then
        log_warn "Low-RAM host (${RAM_MIB} MiB) with Swap=${SWAP_MIB} MiB (< 512 MiB); consider running 01-sys-tune.sh for 1 GiB swap."
    else
        log_pass "RAM/Swap sizing looks healthy (RAM=${RAM_MIB} MiB, Swap=${SWAP_MIB} MiB)."
    fi
}

check_sysctl_and_qdisc() {
    section "2. Effective sysctl & Live tc qdisc"

    if [[ -f "$SYSCTL_DROPIN" ]]; then
        log_pass "Tuning drop-in exists: ${SYSCTL_DROPIN}"
    else
        log_warn "Tuning drop-in missing: ${SYSCTL_DROPIN}"
    fi

    if [[ -r "$SYSCTL_MAIN" ]]; then
        local conflicts
        conflicts="$(grep -nE '^[[:space:]]*(net\.ipv4\.tcp_timestamps|net\.ipv4\.tcp_syn_retries|net\.ipv4\.tcp_synack_retries|net\.ipv4\.tcp_rmem|net\.ipv4\.tcp_wmem|net\.core\.rmem_max|net\.core\.wmem_max|net\.core\.default_qdisc|net\.ipv4\.tcp_congestion_control)[[:space:]]*=' "$SYSCTL_MAIN" || true)"
        if [[ -n "$conflicts" ]]; then
            log_warn "Active conflicting keys still present in ${SYSCTL_MAIN} (overrides /etc/sysctl.d/*.conf on Debian):"
            printf '%s\n' "$conflicts" | sed 's/^/    /'
        else
            log_pass "No conflicting active keys in ${SYSCTL_MAIN}."
        fi
    fi

    local qdisc cc ts mtu idle lowat rmax wmax trmem twmem
    qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo 'N/A')"
    cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 'N/A')"
    ts="$(sysctl -n net.ipv4.tcp_timestamps 2>/dev/null || echo 'N/A')"
    mtu="$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null || echo 'N/A')"
    idle="$(sysctl -n net.ipv4.tcp_slow_start_after_idle 2>/dev/null || echo 'N/A')"
    lowat="$(sysctl -n net.ipv4.tcp_notsent_lowat 2>/dev/null || echo 'N/A')"
    rmax="$(sysctl -n net.core.rmem_max 2>/dev/null || echo '0')"
    wmax="$(sysctl -n net.core.wmem_max 2>/dev/null || echo '0')"
    trmem="$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null || echo '0 0 0')"
    twmem="$(sysctl -n net.ipv4.tcp_wmem 2>/dev/null || echo '0 0 0')"

    [[ "$qdisc" == "fq" ]] && log_pass "net.core.default_qdisc = fq" || log_fail "net.core.default_qdisc = ${qdisc} (expected fq)"
    [[ "$cc" == "bbr" ]]   && log_pass "net.ipv4.tcp_congestion_control = bbr" || log_fail "net.ipv4.tcp_congestion_control = ${cc} (expected bbr)"
    [[ "$ts" == "1" ]]     && log_pass "net.ipv4.tcp_timestamps = 1" || log_warn "net.ipv4.tcp_timestamps = ${ts} (expected 1 for BBR RTT)"
    [[ "$mtu" == "1" ]]    && log_pass "net.ipv4.tcp_mtu_probing = 1" || log_warn "net.ipv4.tcp_mtu_probing = ${mtu} (expected 1)"
    [[ "$idle" == "0" ]]   && log_pass "net.ipv4.tcp_slow_start_after_idle = 0" || log_warn "net.ipv4.tcp_slow_start_after_idle = ${idle} (expected 0)"
    [[ "$lowat" == "131072" ]] && log_pass "net.ipv4.tcp_notsent_lowat = 131072" || log_warn "net.ipv4.tcp_notsent_lowat = ${lowat} (recommended 131072)"

    if [[ "$rmax" =~ ^[0-9]+$ && "$wmax" =~ ^[0-9]+$ ]] && (( rmax >= 16777216 && wmax >= 16777216 )); then
        log_pass "Core UDP/QUIC buffers: rmem_max=${rmax}, wmem_max=${wmax} (>= 16 MiB)"
    else
        log_warn "Core buffers below 16 MiB (rmem_max=${rmax}, wmem_max=${wmax}); QUIC/Hysteria2 may suffer UDP drops."
    fi

    local trmem_max twmem_max
    trmem_max="$(awk '{print $3}' <<<"$trmem")"
    twmem_max="$(awk '{print $3}' <<<"$twmem")"
    log_info "TCP buffers: tcp_rmem='${trmem}' | tcp_wmem='${twmem}'"
    if [[ "$RAM_MIB" -le 1536 ]]; then
        if [[ "$trmem_max" =~ ^[0-9]+$ && "$twmem_max" =~ ^[0-9]+$ ]] && (( trmem_max <= 8388608 && twmem_max <= 8388608 )); then
            log_pass "Low-RAM TCP max <= 8 MiB (avoids tcp_mem pressure ceiling)."
        else
            log_warn "Low-RAM host (${RAM_MIB} MiB) has TCP max > 8 MiB (${trmem_max}/${twmem_max}); risk of hitting tcp_mem pressure wall."
        fi
    else
        log_pass "TCP rmem/wmem max=${trmem_max}/${twmem_max} on ${RAM_MIB} MiB RAM host."
    fi

    local iface
    iface="$(detect_primary_iface)"
    if [[ -n "$iface" ]] && command -v tc >/dev/null 2>&1; then
        local qline
        qline="$(tc qdisc show dev "$iface" 2>/dev/null | head -n 1 || true)"
        if grep -qE 'qdisc fq ' <<<"$qline"; then
            log_pass "Live tc qdisc on ${iface}: ${qline}"
        else
            log_fail "Live tc qdisc on ${iface} is NOT 'fq': ${qline:-none}"
        fi
    else
        log_warn "Unable to check live tc qdisc (iface='${iface:-none}', tc=$(command -v tc || echo missing))."
    fi
}

check_nftables() {
    section "3. nftables (Port Hopping & Panel Guard)"
    if ! command -v nft >/dev/null 2>&1; then
        log_fail "nft command not found (nftables not installed)."
        return 0
    fi

    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-enabled --quiet nftables.service 2>/dev/null; then
            log_pass "nftables.service is enabled on boot."
        else
            log_warn "nftables.service is NOT enabled on boot."
        fi
    fi

    local porthop_out
    if porthop_out="$(nft list table inet hy2_porthop 2>/dev/null)"; then
        if grep -qE 'udp dport [0-9]+-[0-9]+ redirect to :[0-9]+' <<<"$porthop_out"; then
            local rule_line
            rule_line="$(grep -E 'udp dport [0-9]+-[0-9]+ redirect to :[0-9]+' <<<"$porthop_out" | head -n 1 | sed 's/^[[:space:]]*//')"
            NFT_PORTHOP_RANGE="$(sed -nE 's/.*udp dport ([0-9]+-[0-9]+) redirect to :[0-9]+.*/\1/p' <<<"$rule_line")"
            log_pass "table inet hy2_porthop active: ${rule_line}"
        else
            log_fail "table inet hy2_porthop exists but lacks expected 'udp dport <range> redirect to :<port>' rule."
        fi
    else
        log_fail "table inet hy2_porthop not found in live nftables ruleset."
    fi

    local guard_out
    if guard_out="$(nft list table inet xui_guard 2>/dev/null)"; then
        if [[ -n "$EFFECTIVE_PANEL_PORT" ]]; then
            local has_drop=0 has_lo=0
            grep -qE "tcp dport ${EFFECTIVE_PANEL_PORT} drop" <<<"$guard_out" && has_drop=1
            grep -qE '(iif|iifname) "lo" tcp dport '"${EFFECTIVE_PANEL_PORT}"' accept' <<<"$guard_out" && has_lo=1
            if [[ "$has_drop" -eq 1 && "$has_lo" -eq 1 ]]; then
                NFT_GUARD_ACTIVE_FOR_PORT=1
                log_pass "table inet xui_guard protects TCP:${EFFECTIVE_PANEL_PORT} (loopback accept + default drop)."
            else
                log_fail "table inet xui_guard incomplete for TCP:${EFFECTIVE_PANEL_PORT} (lo_accept=${has_lo}, drop=${has_drop})."
            fi
        else
            log_pass "table inet xui_guard is active (pass --panel-port <PORT> to verify a specific port)."
        fi
        printf '%s\n' "$guard_out" | grep -E 'dport|policy' | sed 's/^/    /'
    else
        if [[ -n "$PANEL_PORT" && "$PANEL_IS_LOOPBACK" -eq 0 ]]; then
            log_fail "table inet xui_guard NOT found while --panel-port ${PANEL_PORT} is not loopback-only!"
        elif [[ "$PANEL_IS_LOOPBACK" -eq 1 ]]; then
            log_pass "table inet xui_guard not required (3x-ui panel TCP:${EFFECTIVE_PANEL_PORT:-?} is bound to loopback only)."
        else
            log_info "table inet xui_guard not present (audited alongside panel listen binding below)."
        fi
    fi
}

check_xui_and_xray() {
    section "4. 3x-ui Service, Xray Version, Reality SNI Probe & Hy2 Stealth Audit"

    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet x-ui; then
            log_pass "x-ui.service is active (running)."
        else
            log_fail "x-ui.service is NOT active!"
        fi
    fi

    local arch xray_bin
    case "$(uname -m)" in
        x86_64|amd64)  arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        *)             arch="amd64" ;;
    esac
    xray_bin="/usr/local/x-ui/bin/xray-linux-${arch}"

    if [[ ! -x "$xray_bin" ]]; then
        log_fail "Xray binary not found at ${xray_bin}."
        return 0
    fi

    local xray_ver
    xray_ver="$("$xray_bin" version 2>/dev/null | awk 'NR==1 {print $2}')"
    log_info "Xray binary: ${xray_bin} (version: ${xray_ver:-unknown})"

    if command -v python3 >/dev/null 2>&1 && [[ -n "$xray_ver" ]]; then
        local ver_status
        ver_status="$(python3 - "$xray_ver" <<'PY'
import re, sys
v = sys.argv[1]
nums = [int(x) for x in re.findall(r"\d+", v)[:3]]
while len(nums) < 3:
    nums.append(0)
t = tuple(nums)
if t >= (26, 7, 11):
    print("WARN_NEW")
else:
    print("OK")
PY
)"
        if [[ "$ver_status" == "WARN_NEW" ]]; then
            log_warn "Xray ${xray_ver} >= 26.7.11 may break Mihomo/Clash Verge Reality (1.8.2) & enforce X25519MLKEM768; recommended: v26.6.27."
        else
            log_pass "Xray version ${xray_ver} is compatible with Mihomo/Clash Verge Reality (< 26.7.11)."
        fi
    fi

    if [[ ! -r "$XUI_CONFIG_JSON" ]]; then
        log_fail "Cannot read ${XUI_CONFIG_JSON} (missing or insufficient permissions)."
        return 0
    fi

    if "$xray_bin" run -test -c "$XUI_CONFIG_JSON" >/dev/null 2>&1; then
        log_pass "Xray config test passed: ${xray_bin} run -test -c ${XUI_CONFIG_JSON}"
    else
        log_fail "Xray config test FAILED on ${XUI_CONFIG_JSON}!"
    fi

    if ! command -v python3 >/dev/null 2>&1; then
        log_warn "python3 not available; skipping detailed bin/config.json structural audit."
        return 0
    fi

    # Strictly read-only JSON & TLS probe inspection (never prints UUIDs, private keys, or passwords)
    local audit_lines
    audit_lines="$(python3 - "$XUI_CONFIG_JSON" "$NFT_PORTHOP_RANGE" <<'PY'
import json, os, socket, ssl, subprocess, sys, time

cfg_path = sys.argv[1]
nft_hop_range = sys.argv[2]

try:
    with open(cfg_path, encoding="utf-8") as f:
        cfg = json.load(f)
except Exception as e:
    print(f"FAIL|Could not parse {cfg_path}: {e}")
    sys.exit(0)


def probe_tls13_h2(host, timeout=4.0):
    try:
        infos = socket.getaddrinfo(host, 443, 0, socket.SOCK_STREAM)
    except Exception as e:
        return False, "-", "-", 0.0, 0.0, f"DNS: {e}"
    ctx = ssl.create_default_context()
    ctx.set_alpn_protocols(["h2", "http/1.1"])
    last_err = "connect failed"
    for af, socktype, proto, _, sockaddr in infos[:4]:
        sock = None
        try:
            sock = socket.socket(af, socktype, proto)
            sock.settimeout(timeout)
            t0 = time.monotonic()
            sock.connect(sockaddr)
            t_tcp = (time.monotonic() - t0) * 1000.0
            with ctx.wrap_socket(sock, server_hostname=host) as ssock:
                t_tls = (time.monotonic() - t0) * 1000.0
                ver = ssock.version() or "unknown"
                alpn = ssock.selected_alpn_protocol() or "none"
                return (ver == "TLSv1.3" and alpn == "h2"), ver, alpn, t_tcp, t_tls, ""
        except Exception as e:
            last_err = str(e)
            if sock is not None:
                try:
                    sock.close()
                except Exception:
                    pass
    return False, "-", "-", 0.0, 0.0, last_err


inbounds = cfg.get("inbounds", [])
vless_candidates = [ib for ib in inbounds if ib.get("protocol") == "vless"]
vless_ib = next((ib for ib in vless_candidates if int(ib.get("port", 0)) == 443), vless_candidates[0] if vless_candidates else None)
hy2_candidates = [ib for ib in inbounds if ib.get("protocol") == "hysteria"]
hy2_ib = next((ib for ib in hy2_candidates if int(ib.get("port", 0)) == 443), hy2_candidates[0] if hy2_candidates else None)

# Audit VLESS + Reality
if not vless_ib:
    print("FAIL|No VLESS inbound found in config.json")
else:
    v_port = int(vless_ib.get("port", 443) or 443)
    print(f"PORT_VLESS|{v_port}")
    ss = vless_ib.get("streamSettings", {})
    rs = ss.get("realitySettings", {})
    clients = vless_ib.get("settings", {}).get("clients", [])
    flows = [c.get("flow", "") for c in clients if isinstance(c, dict)]
    snames = rs.get("serverNames", []) if isinstance(rs.get("serverNames"), list) else []
    target = rs.get("target") or rs.get("dest") or ""
    snf = vless_ib.get("sniffing", {}) if isinstance(vless_ib.get("sniffing"), dict) else {}

    if ss.get("security") == "reality" and "xtls-rprx-vision" in flows:
        print(
            f"PASS|Reality TCP:{v_port} OK (tag={vless_ib.get('tag')}, target={target}, "
            f"serverNames={snames}, routeOnly={snf.get('routeOnly', False)}, clients={len(clients)})"
        )
    else:
        print(f"FAIL|VLESS:{v_port} missing reality security or xtls-rprx-vision flow (security={ss.get('security')}, flows={flows})")

    if rs.get("minClientVer"):
        print(f"WARN|Reality minClientVer is set to '{rs.get('minClientVer')}' (may reject older Mihomo clients)")
    if rs.get("mldsa65Seed"):
        print("WARN|Reality mldsa65Seed is non-empty (may break clients without ML-DSA-65 support)")

    probe_sni = snames[0] if snames else str(target).split(":")[0]
    if probe_sni:
        ok, ver, alpn, tcp_ms, tls_ms, err = probe_tls13_h2(probe_sni)
        if ok:
            print(f"PASS|Reality SNI '{probe_sni}' live probe OK: {ver} + ALPN {alpn} (TCP={tcp_ms:.1f} ms, TLS={tls_ms:.1f} ms)")
        else:
            print(f"WARN|Reality SNI '{probe_sni}' live probe failed (TLS={ver}, ALPN={alpn}, err={err or 'incompatible'})")

# Audit Hysteria2 + Brutal + udpHop + Salamander + rejectUnknownSni
if not hy2_ib:
    print("FAIL|No Hysteria inbound found in config.json")
else:
    h_port = int(hy2_ib.get("port", 443) or 443)
    print(f"PORT_HY2|{h_port}")
    ver = hy2_ib.get("settings", {}).get("version")
    ss = hy2_ib.get("streamSettings", {})
    tls = ss.get("tlsSettings", {})
    alpn = tls.get("alpn", [])
    min_ver = tls.get("minVersion", "")
    certs = tls.get("certificates", [])
    cert_file = certs[0].get("certificateFile", "") if certs and isinstance(certs[0], dict) else ""
    key_file = certs[0].get("keyFile", "") if certs and isinstance(certs[0], dict) else ""
    reject_unknown = bool(tls.get("rejectUnknownSni", False))

    if ver == 2 and ss.get("security") == "tls" and "h3" in alpn and min_ver == "1.3":
        print(
            f"PASS|Hysteria2 UDP:{h_port} TLS OK (tag={hy2_ib.get('tag')}, sni={tls.get('serverName')}, "
            f"alpn={alpn}, minVersion={min_ver})"
        )
    else:
        print(f"FAIL|Hysteria2:{h_port} TLS/version check failed (version={ver}, security={ss.get('security')}, alpn={alpn}, minVersion={min_ver})")

    hy2_clients = hy2_ib.get("settings", {}).get("clients", [])
    hy2_auths = [c.get("auth", "") for c in hy2_clients if isinstance(c, dict) and c.get("auth")]
    if hy2_auths:
        print(f"PASS|Hysteria2 UDP:{h_port} active clients OK (clients={len(hy2_auths)})")
    else:
        print(f"FAIL|Hysteria2:{h_port} has 0 active clients in config.json (3x-ui clients/client_inbounds sync missing!)")

    cert_kind = "unknown"
    if cert_file and key_file and os.path.isfile(cert_file) and os.path.isfile(key_file):
        try:
            subj = subprocess.check_output(
                ["openssl", "x509", "-in", cert_file, "-noout", "-subject", "-issuer", "-enddate"],
                text=True,
                stderr=subprocess.DEVNULL,
            )
            lines = [ln.strip() for ln in subj.splitlines() if ln.strip()]
            s_line = next((ln for ln in lines if ln.startswith("subject=")), "")
            i_line = next((ln for ln in lines if ln.startswith("issuer=")), "")
            e_line = next((ln for ln in lines if ln.startswith("notAfter=")), "")
            cert_kind = "self-signed" if s_line.replace("subject=", "", 1).strip() == i_line.replace("issuer=", "", 1).strip() else "CA-issued"
            print(f"INFO|Hy2 cert ({cert_kind}): {cert_file} | {s_line} | {e_line}")
        except Exception:
            print(f"INFO|Hy2 cert files exist: {cert_file}, {key_file}")
    else:
        print(f"FAIL|Hy2 cert/key file missing on disk (cert={cert_file}, key={key_file})")

    if reject_unknown:
        print("PASS|Hysteria2 tlsSettings.rejectUnknownSni = true (anti-active-probe hardened)")
    elif cert_kind == "CA-issued":
        print("INFO|Hysteria2 tlsSettings.rejectUnknownSni = false (tip: pass --reject-unknown-sni on ACME domains for max stealth)")
    else:
        print("INFO|Hysteria2 tlsSettings.rejectUnknownSni = false")

    fm = ss.get("finalmask", {}) if isinstance(ss.get("finalmask"), dict) else {}
    qp = fm.get("quicParams", {})
    if not isinstance(qp, dict) or not qp:
        print("FAIL|Hysteria2 missing streamSettings.finalmask.quicParams (Brutal not configured!)")
    else:
        cong = qp.get("congestion")
        b_up = qp.get("brutalUp")
        b_dn = qp.get("brutalDown")
        ok_types = isinstance(b_up, str) and isinstance(b_dn, str) and bool(b_up.strip()) and bool(b_dn.strip())
        if cong == "brutal" and ok_types:
            print(
                f"PASS|Hysteria2 Brutal OK (congestion={cong}, brutalUp='{b_up}', brutalDown='{b_dn}', "
                f"idle={qp.get('maxIdleTimeout')}, keepAlive={qp.get('keepAlivePeriod')})"
            )
        else:
            print(
                f"FAIL|Hysteria2 finalmask.quicParams invalid (congestion={cong!r}, brutalUp={b_up!r} "
                f"[{type(b_up).__name__}], brutalDown={b_dn!r} [{type(b_dn).__name__}] -- must be strings with unit e.g. '200 mbps')"
            )

        udp_hop = qp.get("udpHop") if isinstance(qp.get("udpHop"), dict) else {}
        hop_ports = str(udp_hop.get("ports") or "").strip()
        if hop_ports:
            if nft_hop_range and hop_ports != nft_hop_range:
                print(f"WARN|Hysteria2 udpHop.ports ('{hop_ports}') differs from nftables hy2_porthop ('{nft_hop_range}')!")
            else:
                print(f"PASS|Hysteria2 udpHop OK (ports='{hop_ports}')")
        else:
            print("WARN|Hysteria2 finalmask.quicParams.udpHop.ports is not configured")

    udp_masks = fm.get("udp") if isinstance(fm.get("udp"), list) else []
    sal_entries = [m for m in udp_masks if isinstance(m, dict) and str(m.get("type", "")).lower() == "salamander"]
    if sal_entries:
        pw = (sal_entries[0].get("settings") or {}).get("password")
        if isinstance(pw, str) and len(pw) >= 4:
            print(f"PASS|Hysteria2 Salamander obfuscation active (finalmask.udp type=salamander, password_len={len(pw)}, masked)")
        else:
            print("FAIL|Hysteria2 finalmask.udp salamander entry has missing/empty password!")
    else:
        print("INFO|Hysteria2 Salamander obfuscation: disabled (none)")
PY
)"
    local level msg
    while IFS='|' read -r level msg; do
        [[ -z "$level" ]] && continue
        case "$level" in
            PORT_VLESS) DETECTED_REALITY_PORT="$msg" ;;
            PORT_HY2)   DETECTED_HY2_PORT="$msg" ;;
            PASS) log_pass "$msg" ;;
            WARN) log_warn "$msg" ;;
            FAIL) log_fail "$msg" ;;
            *)    log_info "$msg" ;;
        esac
    done <<<"$audit_lines"
}

check_sockets_and_security() {
    section "5. Listening Sockets, Panel Binding Security & Summary Permissions"
    if ! command -v ss >/dev/null 2>&1; then
        log_warn "'ss' command not found; skipping socket listener audit."
    else
        local tcp_sock udp_sock
        tcp_sock="$(ss -H -tlnp "sport = :${DETECTED_REALITY_PORT}" 2>/dev/null || true)"
        udp_sock="$(ss -H -ulnp "sport = :${DETECTED_HY2_PORT}" 2>/dev/null || true)"

        if [[ -n "$tcp_sock" ]]; then
            if grep -qi 'xray' <<<"$tcp_sock"; then
                log_pass "TCP :${DETECTED_REALITY_PORT} is listening (xray):"
                printf '%s\n' "$tcp_sock" | sed 's/^/    /'
            elif [[ "$EUID" -ne 0 ]] && ! grep -q 'users:((' <<<"$tcp_sock"; then
                log_warn "TCP :${DETECTED_REALITY_PORT} is listening (run as root to verify owning process is xray):"
                printf '%s\n' "$tcp_sock" | sed 's/^/    /'
            else
                log_fail "TCP :${DETECTED_REALITY_PORT} is occupied by another process (NOT xray -- port conflict! Use --reality-port <FREE_PORT> e.g. 8443/2443):"
                printf '%s\n' "$tcp_sock" | sed 's/^/    /'
            fi
        else
            log_fail "TCP :${DETECTED_REALITY_PORT} is NOT listening!"
        fi

        if [[ -n "$udp_sock" ]]; then
            if grep -qi 'xray' <<<"$udp_sock"; then
                log_pass "UDP :${DETECTED_HY2_PORT} is listening (xray):"
                printf '%s\n' "$udp_sock" | sed 's/^/    /'
            elif [[ "$EUID" -ne 0 ]] && ! grep -q 'users:((' <<<"$udp_sock"; then
                log_warn "UDP :${DETECTED_HY2_PORT} is listening (run as root to verify owning process is xray):"
                printf '%s\n' "$udp_sock" | sed 's/^/    /'
            else
                log_fail "UDP :${DETECTED_HY2_PORT} is occupied by another process (NOT xray -- port conflict! Use --hy2-port <FREE_PORT>):"
                printf '%s\n' "$udp_sock" | sed 's/^/    /'
            fi
        else
            log_fail "UDP :${DETECTED_HY2_PORT} is NOT listening!"
        fi

        if [[ -n "$EFFECTIVE_PANEL_PORT" ]]; then
            local panel_sock
            panel_sock="$(ss -H -tlnp "sport = :${EFFECTIVE_PANEL_PORT}" 2>/dev/null || true)"
            if [[ -n "$panel_sock" ]]; then
                log_info "Panel TCP :${EFFECTIVE_PANEL_PORT} socket:"
                printf '%s\n' "$panel_sock" | sed 's/^/    /'
                if [[ "$PANEL_IS_LOOPBACK" -eq 1 ]]; then
                    log_pass "3x-ui panel TCP:${EFFECTIVE_PANEL_PORT} is bound to loopback only (${DETECTED_PANEL_LISTEN:-127.0.0.1}) -- SSH-tunnel safe (zero public exposure)."
                elif [[ "$NFT_GUARD_ACTIVE_FOR_PORT" -eq 1 ]]; then
                    log_pass "3x-ui panel TCP:${EFFECTIVE_PANEL_PORT} listens on ${DETECTED_PANEL_LISTEN:-0.0.0.0} and is protected by nftables xui_guard."
                elif [[ "$DETECTED_PANEL_SSL" -eq 1 ]]; then
                    log_warn "3x-ui panel TCP:${EFFECTIVE_PANEL_PORT} listens publicly (${DETECTED_PANEL_LISTEN:-0.0.0.0}) without xui_guard (panel SSL enabled; ensure strong auth or switch to 127.0.0.1 SSH tunnel)."
                else
                    log_fail "3x-ui panel TCP:${EFFECTIVE_PANEL_PORT} listens publicly (${DETECTED_PANEL_LISTEN:-0.0.0.0}) over plain HTTP with NO nftables xui_guard! Run 03 --listen-localhost or 02 --panel-port ${EFFECTIVE_PANEL_PORT}."
                fi
            else
                log_fail "Panel TCP :${EFFECTIVE_PANEL_PORT} is NOT listening!"
            fi
        else
            log_info "Panel port not detected (pass --panel-port <PORT> or run as root to audit panel binding)."
        fi
    fi

    # Audit /root/1key-3xui-summary.txt permissions (must be 600 if present)
    if [[ -e "$SUMMARY_FILE" ]]; then
        local mode
        mode="$(stat -c '%a' "$SUMMARY_FILE" 2>/dev/null || echo 'unknown')"
        if [[ "$mode" == "600" || "$mode" == "400" ]]; then
            log_pass "${SUMMARY_FILE} permissions OK (mode ${mode})."
        else
            log_fail "${SUMMARY_FILE} has overly permissive mode '${mode}' (expected 600)! Run: chmod 600 ${SUMMARY_FILE}"
        fi
    else
        log_info "${SUMMARY_FILE} not present (created by 04-provision-dual-nodes.sh unless --summary-file none)."
    fi
}

check_ip_outbound() {
    section "6. IPv4 / IPv6 Outbound Connectivity"
    if ! command -v curl >/dev/null 2>&1; then
        log_warn "'curl' not found; skipping outbound connectivity check."
        return 0
    fi

    local trace4 ip4 colo4
    trace4="$(curl -4 -fsS --max-time 6 https://1.1.1.1/cdn-cgi/trace 2>/dev/null || true)"
    ip4="$(awk -F= '/^ip=/{print $2; exit}' <<<"$trace4")"
    colo4="$(awk -F= '/^colo=/{print $2; exit}' <<<"$trace4")"
    if [[ -z "$ip4" ]]; then
        ip4="$(curl -4 -fsS --max-time 6 https://api.ipify.org 2>/dev/null || true)"
    fi
    if [[ -n "$ip4" ]]; then
        log_pass "IPv4 outbound OK (egress=${ip4}${colo4:+, CF colo=${colo4}})"
    else
        log_fail "IPv4 outbound check failed."
    fi

    local trace6 ip6 colo6
    trace6="$(curl -6 -fsS --max-time 6 'https://[2606:4700:4700::1111]/cdn-cgi/trace' 2>/dev/null || true)"
    ip6="$(awk -F= '/^ip=/{print $2; exit}' <<<"$trace6")"
    colo6="$(awk -F= '/^colo=/{print $2; exit}' <<<"$trace6")"
    if [[ -z "$ip6" ]]; then
        ip6="$(curl -6 -fsS --max-time 6 https://api64.ipify.org 2>/dev/null || true)"
    fi
    if [[ -n "$ip6" ]]; then
        log_pass "IPv6 outbound OK (egress=${ip6}${colo6:+, CF colo=${colo6}})"
    else
        log_info "IPv6 outbound unavailable or IPv4-only VPS (informational)."
    fi
}

run_single_speed_probe() {
    local label="$1"
    local url="$2"
    local out
    # curl returns 28 when --max-time cap is reached during a large file download; that's expected
    out="$(curl -sS --max-time 8 -A "$BROWSER_UA" -o /dev/null \
        -w '%{http_code} %{size_download} %{time_total} %{speed_download}' \
        "$url" 2>/dev/null || true)"

    local http_code size_bytes time_s speed_bps
    read -r http_code size_bytes time_s speed_bps <<<"$out"

    if [[ -z "${size_bytes:-}" || "${size_bytes%.*}" -le 0 ]]; then
        log_warn "${label}: download failed (HTTP=${http_code:-err})."
        return 0
    fi

    local formatted
    formatted="$(awk -v sz="$size_bytes" -v t="$time_s" -v spd="$speed_bps" \
        'BEGIN { printf "%.1f MiB in %.2fs -> %.1f Mbps", sz/1048576, t, (spd*8)/1000000 }')"
    log_pass "${label}: ${formatted} (HTTP ${http_code})"
}

check_bandwidth() {
    section "7. Local VPS Outbound Bandwidth Check"
    if [[ "$SKIP_SPEEDTEST" -eq 1 ]]; then
        log_info "Skipped (--skip-speedtest)."
        return 0
    fi
    if ! command -v curl >/dev/null 2>&1; then
        log_warn "'curl' not found; skipping bandwidth check."
        return 0
    fi

    log_info "Probing Vultr Tokyo & Cloudflare with browser User-Agent (never uses overloaded SpaceCore nodes)..."
    run_single_speed_probe "Vultr Tokyo (100MB)" "https://hnd-jp-ping.vultr.com/vultr.com.100MB.bin"
    run_single_speed_probe "Cloudflare  (50MB) " "https://speed.cloudflare.com/__down?bytes=50000000"
}

main() {
    parse_args "$@"
    detect_panel_settings
    check_system_basics
    check_sysctl_and_qdisc
    check_nftables
    check_xui_and_xray
    check_sockets_and_security
    check_ip_outbound
    check_bandwidth

    section "Summary"
    printf '  PASS: %d | WARN: %d | FAIL: %d\n' "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT"
    if [[ "$FAIL_COUNT" -gt 0 ]]; then
        log_fail "Verification completed with ${FAIL_COUNT} failure(s)."
        exit 1
    fi
    log_pass "All critical VPS verification checks passed!"
}

main "$@"
