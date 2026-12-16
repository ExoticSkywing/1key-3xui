#!/usr/bin/env bash
# 04-provision-dual-nodes.sh -- Provision dual-protocol 443 inbounds in 3x-ui:
#   - TCP:443  VLESS + Vision + Reality (auto lowest-RTT TLS 1.3 + H2 SNI probe, fp=chrome, routeOnly)
#   - UDP:443  Hysteria2 + TLS 1.3 (ACME or Self-Signed) + Brutal + Port Hopping + optional Salamander/rejectUnknownSni
# Also supports --show-links (read-only) and chmod 600 --summary-file output.
# Idempotent, validates SNI + Xray config before restarting x-ui, auto-rollbacks DB on failure, --dry-run capable.

set -euo pipefail

DRY_RUN=0
SHOW_LINKS=0
HOST=""
REMARK_PREFIX="vps"
REALITY_PORT="443"
HY2_PORT="443"
REALITY_SNI="www.icloud.com"
HY2_CERT_MODE="selfsigned"
HY2_DOMAIN=""
HY2_SNI=""
HY2_OBFS="none"
REJECT_UNKNOWN_SNI=0
HOP_RANGE="20000-40000"
BRUTAL_UP="200"
BRUTAL_DOWN="200"
CLIENT_UP="50"
CLIENT_DOWN="150"
SUMMARY_FILE="/root/1key-3xui-summary.txt"

XUI_DB="/etc/x-ui/x-ui.db"
XUI_INSTALL_ENV="/etc/x-ui/install-result.env"
XUI_CONFIG_JSON="/usr/local/x-ui/bin/config.json"
HY2_CERT="/etc/x-ui/hy2.crt"
HY2_KEY="/etc/x-ui/hy2.key"

RESULT_JSON_FILE=""
SNI_RESULT_FILE=""
DB_BACKUP=""
XRAY_BIN=""

cleanup_tmp() {
    if [[ -n "${RESULT_JSON_FILE:-}" && -f "$RESULT_JSON_FILE" ]]; then
        rm -f "$RESULT_JSON_FILE"
    fi
    if [[ -n "${SNI_RESULT_FILE:-}" && -f "$SNI_RESULT_FILE" ]]; then
        rm -f "$SNI_RESULT_FILE"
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
Usage: 04-provision-dual-nodes.sh --host <IP_OR_DOMAIN> [OPTIONS]
       04-provision-dual-nodes.sh --show-links [--host <IP_OR_DOMAIN>] [--client-up <MBPS>] [--client-down <MBPS>]

Provision TCP:443 (VLESS+Vision+Reality) and UDP:443 (Hysteria2+Brutal+PortHop) in 3x-ui,
or read and display existing links & panel SSH-tunnel info (--show-links).

Required (provisioning mode):
  --host <IP_OR_DOMAIN>          Public VPS IP (IPv4/IPv6) or domain for share links & YAML

Options:
  --remark-prefix <PREFIX>       Inbound remark prefix (default: vps)
  --reality-port <PORT>          TCP listen port for VLESS+Reality (default: 443; e.g. 8443/2443 if 443 is used by Nginx/OpenResty)
  --hy2-port <PORT>              UDP listen port for Hysteria2 (default: 443)
  --reality-sni <SNI|auto>       Reality target/SNI domain, or 'auto' to probe curated high-reputation
                                 targets and auto-pick the lowest-RTT TLS 1.3 + ALPN h2 host (default: www.icloud.com)
  --hy2-cert-mode <acme|selfsigned>
                                 Hysteria2 TLS certificate mode (default: selfsigned)
  --hy2-domain <DOMAIN>          Domain for Let's Encrypt ACME HTTP-01 (required if mode=acme)
  --hy2-sni <SNI>                Hysteria2 TLS SNI (default: --hy2-domain if acme; www.bing.com if selfsigned)
  --hy2-obfs <none|salamander>   Hysteria2 UDP obfuscation via finalmask.udp (default: none)
  --reject-unknown-sni           Set tlsSettings.rejectUnknownSni=true on Hysteria2 (anti-active-probe stealth)
  --hop-range <START-END>        UDP port-hopping range (default: 20000-40000)
  --brutal-up <MBPS>             Server-side Brutal max upload Mbps (default: 200)
  --brutal-down <MBPS>           Server-side Brutal max download Mbps (default: 200)
  --client-up <MBPS>             Client-side Hy2 URI/YAML upload Mbps (default: 50)
  --client-down <MBPS>           Client-side Hy2 URI/YAML download Mbps (default: 150)
  --show-links                   Read-only mode: inspect live /etc/x-ui/x-ui.db and print panel SSH tunnel,
                                 ready-to-copy VLESS/Hy2 links, manual-append hint, and Clash YAML
  --summary-file <PATH|none>     Write chmod 600 summary file on live runs (default: /root/1key-3xui-summary.txt;
                                 pass 'none' to disable)
  --dry-run                      Probe SNI and preview cert/DB/output without modifying anything
  -h, --help                     Show this help message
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
            --host)
                require_value "$@"
                HOST="$2"
                shift 2
                ;;
            --remark-prefix)
                require_value "$@"
                REMARK_PREFIX="$2"
                shift 2
                ;;
            --reality-port)
                require_value "$@"
                REALITY_PORT="$2"
                shift 2
                ;;
            --hy2-port)
                require_value "$@"
                HY2_PORT="$2"
                shift 2
                ;;
            --reality-sni)
                require_value "$@"
                REALITY_SNI="$2"
                shift 2
                ;;
            --hy2-cert-mode)
                require_value "$@"
                HY2_CERT_MODE="$2"
                shift 2
                ;;
            --hy2-domain)
                require_value "$@"
                HY2_DOMAIN="$2"
                shift 2
                ;;
            --hy2-sni)
                require_value "$@"
                HY2_SNI="$2"
                shift 2
                ;;
            --hy2-obfs)
                require_value "$@"
                HY2_OBFS="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
                shift 2
                ;;
            --reject-unknown-sni)
                REJECT_UNKNOWN_SNI=1
                shift
                ;;
            --hop-range)
                require_value "$@"
                HOP_RANGE="$2"
                shift 2
                ;;
            --brutal-up)
                require_value "$@"
                BRUTAL_UP="$2"
                shift 2
                ;;
            --brutal-down)
                require_value "$@"
                BRUTAL_DOWN="$2"
                shift 2
                ;;
            --client-up)
                require_value "$@"
                CLIENT_UP="$2"
                shift 2
                ;;
            --client-down)
                require_value "$@"
                CLIENT_DOWN="$2"
                shift 2
                ;;
            --show-links)
                SHOW_LINKS=1
                shift
                ;;
            --summary-file)
                require_value "$@"
                SUMMARY_FILE="$2"
                shift 2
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

validate_positive_int() {
    local name="$1"
    local val="$2"
    if [[ ! "$val" =~ ^[0-9]+$ ]] || (( val < 1 || val > 100000 )); then
        log_err "Invalid ${name}: '${val}' (must be a positive integer Mbps)."
        exit 1
    fi
}

validate_inputs() {
    validate_positive_int "--client-up" "$CLIENT_UP"
    validate_positive_int "--client-down" "$CLIENT_DOWN"

    if [[ "$SHOW_LINKS" -eq 1 ]]; then
        return 0
    fi

    if [[ -z "$HOST" ]]; then
        log_err "--host <IP_OR_DOMAIN> is required (or pass --show-links to inspect existing nodes)."
        usage >&2
        exit 1
    fi

    if [[ "$HY2_CERT_MODE" != "acme" && "$HY2_CERT_MODE" != "selfsigned" ]]; then
        log_err "Invalid --hy2-cert-mode: '${HY2_CERT_MODE}' (must be 'acme' or 'selfsigned')."
        exit 1
    fi

    if [[ "$HY2_OBFS" != "none" && "$HY2_OBFS" != "salamander" ]]; then
        log_err "Invalid --hy2-obfs: '${HY2_OBFS}' (must be 'none' or 'salamander')."
        exit 1
    fi

    if [[ "$HY2_CERT_MODE" == "acme" ]]; then
        if [[ -z "$HY2_DOMAIN" ]]; then
            log_err "--hy2-domain <DOMAIN> is required when --hy2-cert-mode acme is selected."
            exit 1
        fi
        if [[ -z "$HY2_SNI" ]]; then
            HY2_SNI="$HY2_DOMAIN"
        elif [[ "$HY2_SNI" != "$HY2_DOMAIN" ]]; then
            log_warn "--hy2-sni (${HY2_SNI}) differs from --hy2-domain (${HY2_DOMAIN}); CA verification requires SNI to match cert SAN."
        fi
    else
        if [[ -z "$HY2_SNI" ]]; then
            HY2_SNI="www.bing.com"
        fi
    fi

    if [[ ! "$REALITY_PORT" =~ ^[0-9]+$ ]] || (( REALITY_PORT < 1 || REALITY_PORT > 65535 )); then
        log_err "Invalid --reality-port: '${REALITY_PORT}' (must be 1..65535)."
        exit 1
    fi
    if [[ ! "$HY2_PORT" =~ ^[0-9]+$ ]] || (( HY2_PORT < 1 || HY2_PORT > 65535 )); then
        log_err "Invalid --hy2-port: '${HY2_PORT}' (must be 1..65535)."
        exit 1
    fi

    if [[ ! "$HOP_RANGE" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        log_err "Invalid --hop-range: '${HOP_RANGE}' (expected START-END, e.g. 20000-40000)."
        exit 1
    fi
    local hop_start="${BASH_REMATCH[1]}"
    local hop_end="${BASH_REMATCH[2]}"
    if (( hop_start < 1 || hop_end > 65535 || hop_start >= hop_end )); then
        log_err "Invalid --hop-range: '${HOP_RANGE}' (require 1 <= START < END <= 65535)."
        exit 1
    fi
    if (( hop_start <= HY2_PORT && hop_end >= HY2_PORT )); then
        log_err "Invalid --hop-range: '${HOP_RANGE}' must not overlap --hy2-port (${HY2_PORT})."
        exit 1
    fi

    validate_positive_int "--brutal-up" "$BRUTAL_UP"
    validate_positive_int "--brutal-down" "$BRUTAL_DOWN"

    local summary_lc
    summary_lc="$(printf '%s' "$SUMMARY_FILE" | tr '[:upper:]' '[:lower:]')"
    if [[ "$summary_lc" == "none" ]]; then
        SUMMARY_FILE="none"
    fi
}

require_root_if_live() {
    if [[ "$DRY_RUN" -eq 0 && "$SHOW_LINKS" -eq 0 && "$EUID" -ne 0 ]]; then
        log_err "This script must be run as root (or pass --dry-run / --show-links)."
        exit 1
    fi
}

detect_xray_bin() {
    local raw arch
    raw="$(uname -m)"
    case "$raw" in
        x86_64|amd64)  arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        *)
            log_err "Unsupported CPU architecture: ${raw}"
            exit 1
            ;;
    esac
    XRAY_BIN="/usr/local/x-ui/bin/xray-linux-${arch}"
    if [[ ! -x "$XRAY_BIN" ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_warn "Xray binary not found at ${XRAY_BIN} (continuing dry-run preview without live xray x25519/run -test)."
            XRAY_BIN=""
        else
            log_err "Xray binary not found at ${XRAY_BIN}. Run scripts/03-install-3xui-xray.sh first."
            exit 1
        fi
    fi
}

check_required_tools() {
    if ! command -v python3 >/dev/null 2>&1; then
        log_err "Missing required tool: python3. Install it (e.g. apt-get install -y python3) and retry."
        exit 1
    fi

    if [[ "$SHOW_LINKS" -eq 1 ]]; then
        return 0
    fi

    local missing=()
    local cmd
    for cmd in openssl curl; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done
    if [[ "${#missing[@]}" -gt 0 ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_warn "Optional tools missing in --dry-run (${missing[*]})."
        else
            log_err "Missing required tools: ${missing[*]}. Install them (e.g. apt-get install -y ${missing[*]}) and retry."
            exit 1
        fi
    fi
}

resolve_and_check_reality_sni() {
    local sni_lc
    sni_lc="$(printf '%s' "$REALITY_SNI" | tr '[:upper:]' '[:lower:]')"
    SNI_RESULT_FILE="$(mktemp)"

    if [[ "$sni_lc" == "auto" ]]; then
        log_info "Auto-probing curated high-reputation Reality SNI pool for lowest-RTT TLS 1.3 + ALPN h2..."
    else
        log_info "Probing Reality SNI '${REALITY_SNI}:443' for TLS 1.3 + ALPN h2 & RTT..."
    fi

    local probe_rc=0
    python3 - "$REALITY_SNI" "$SNI_RESULT_FILE" <<'PY' || probe_rc=$?
import concurrent.futures
import socket
import ssl
import sys
import time

requested = sys.argv[1]
out_file = sys.argv[2]

CANDIDATES = [
    "www.icloud.com",
    "swdist.apple.com",
    "updates.cdn-apple.com",
    "gateway.icloud.com",
    "www.microsoft.com",
    "learn.microsoft.com",
    "www.amazon.com",
    "www.apple.com",
    "dl.google.com",
]


def probe_one(host, timeout=4.0):
    try:
        infos = socket.getaddrinfo(host, 443, 0, socket.SOCK_STREAM)
    except Exception as e:
        return {
            "host": host,
            "ok": False,
            "proto": "-",
            "alpn": "-",
            "tcp_ms": 9999.0,
            "tls_ms": 9999.0,
            "err": f"DNS: {e}"[:64],
        }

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
                tls_ver = ssock.version() or "unknown"
                alpn = ssock.selected_alpn_protocol() or "none"
                ok = tls_ver == "TLSv1.3" and alpn == "h2"
                return {
                    "host": host,
                    "ok": ok,
                    "proto": tls_ver,
                    "alpn": alpn,
                    "tcp_ms": t_tcp,
                    "tls_ms": t_tls,
                    "err": "",
                }
        except Exception as e:
            last_err = str(e)[:64]
            if sock is not None:
                try:
                    sock.close()
                except Exception:
                    pass
    return {
        "host": host,
        "ok": False,
        "proto": "-",
        "alpn": "-",
        "tcp_ms": 9999.0,
        "tls_ms": 9999.0,
        "err": last_err,
    }


if requested.lower() == "auto":
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(CANDIDATES)) as ex:
        results = list(ex.map(probe_one, CANDIDATES))

    results.sort(key=lambda r: (0 if r["ok"] else 1, r["tls_ms"], r["tcp_ms"]))

    print(f"    {'Candidate':<24} {'Status':<6} {'TLS':<8} {'ALPN':<8} {'TCP(ms)':>8} {'TLS(ms)':>8}")
    print("    " + "-" * 68)
    for r in results:
        st = "OK" if r["ok"] else "SKIP"
        tcp_s = f"{r['tcp_ms']:.1f}" if r["tcp_ms"] < 9000 else "-"
        tls_s = f"{r['tls_ms']:.1f}" if r["tls_ms"] < 9000 else "-"
        extra = f"  ({r['err']})" if r["err"] else ""
        print(f"    {r['host']:<24} {st:<6} {r['proto']:<8} {r['alpn']:<8} {tcp_s:>8} {tls_s:>8}{extra}")

    valid = [r for r in results if r["ok"]]
    if not valid:
        sys.exit(2)
    best = valid[0]
    with open(out_file, "w", encoding="utf-8") as f:
        f.write(f"{best['host']}|{best['tcp_ms']:.1f}|{best['tls_ms']:.1f}\n")
    sys.exit(0)
else:
    r = probe_one(requested)
    if r["ok"]:
        with open(out_file, "w", encoding="utf-8") as f:
            f.write(f"{r['host']}|{r['tcp_ms']:.1f}|{r['tls_ms']:.1f}\n")
        sys.exit(0)
    print(
        f"    Probe details: host={r['host']}, TLS={r['proto']}, ALPN={r['alpn']}, err={r['err'] or 'none'}",
        file=sys.stderr,
    )
    sys.exit(3)
PY

    if [[ "$probe_rc" -eq 0 && -s "$SNI_RESULT_FILE" ]]; then
        local chosen tcp_ms tls_ms
        IFS='|' read -r chosen tcp_ms tls_ms <"$SNI_RESULT_FILE"
        REALITY_SNI="$chosen"
        if [[ "$sni_lc" == "auto" ]]; then
            log_ok "Auto-selected lowest-RTT Reality SNI: '${REALITY_SNI}' (TLSv1.3 + ALPN h2, TCP=${tcp_ms} ms, TLS=${tls_ms} ms)."
        else
            log_ok "Reality SNI '${REALITY_SNI}' supports TLSv1.3 + ALPN h2 (TCP=${tcp_ms} ms, TLS=${tls_ms} ms)."
        fi
        rm -f "$SNI_RESULT_FILE"
        SNI_RESULT_FILE=""
        return 0
    fi

    rm -f "$SNI_RESULT_FILE"
    SNI_RESULT_FILE=""

    if [[ "$sni_lc" == "auto" ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            REALITY_SNI="www.icloud.com"
            log_warn "Auto-probe could not reach a valid TLS 1.3 + H2 target (offline/restricted network?); falling back to default '${REALITY_SNI}' for --dry-run."
            return 0
        fi
        log_err "Auto-probe found no reachable TLS 1.3 + ALPN h2 candidate! Check outbound TCP:443 or pass --reality-sni <SNI> manually."
        exit 1
    fi

    log_err "Reality SNI '${REALITY_SNI}' failed TLS 1.3 + ALPN h2 probe."
    log_err "Choose a domain that responds on TCP:443 with TLSv1.3 and ALPN h2 (or pass --reality-sni auto)."
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_warn "Continuing --dry-run preview despite SNI probe failure (live mode will abort here)."
        return 0
    fi
    exit 1
}

cert_matches_sni_and_valid() {
    local cert="$1"
    local key="$2"
    local expected_sni="$3"
    [[ -f "$cert" && -f "$key" ]] || return 1
    # Must be valid for at least 30 days
    openssl x509 -in "$cert" -noout -checkend 2592000 >/dev/null 2>&1 || return 1
    # Check SAN contains DNS:<expected_sni>
    openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null | grep -q "DNS:${expected_sni}" || return 1
    return 0
}

provision_selfsigned_cert() {
    if command -v openssl >/dev/null 2>&1 && cert_matches_sni_and_valid "$HY2_CERT" "$HY2_KEY" "$HY2_SNI"; then
        log_ok "Existing self-signed certificate at ${HY2_CERT} already matches SAN DNS:${HY2_SNI} (>30d validity); reusing."
        return 0
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry "Would generate 10-year ECDSA P-256 self-signed cert+key:"
        log_dry "  cert: ${HY2_CERT} (644), key: ${HY2_KEY} (600), CN/SAN: DNS:${HY2_SNI}"
        return 0
    fi

    mkdir -p "$(dirname "$HY2_CERT")"
    log_info "Generating 10-year ECDSA P-256 self-signed certificate for SAN DNS:${HY2_SNI}..."
    openssl req -x509 \
        -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -nodes -days 3650 \
        -subj "/CN=${HY2_SNI}" \
        -addext "subjectAltName=DNS:${HY2_SNI}" \
        -keyout "$HY2_KEY" \
        -out "$HY2_CERT" >/dev/null 2>&1
    chmod 644 "$HY2_CERT"
    chmod 600 "$HY2_KEY"
    log_ok "Generated ${HY2_CERT} & ${HY2_KEY}."
}

verify_acme_prerequisites() {
    log_info "Verifying ACME prerequisites for domain '${HY2_DOMAIN}'..."

    # 1. Verify DNS resolution matches VPS IP (IPv4 or IPv6)
    local dns_check_rc=0
    python3 - "$HY2_DOMAIN" <<'PY' || dns_check_rc=$?
import socket, subprocess, sys

domain = sys.argv[1]
try:
    infos = socket.getaddrinfo(domain, None)
except socket.gaierror as e:
    print(f"DNS lookup failed for {domain}: {e}", file=sys.stderr)
    sys.exit(2)

resolved = sorted({info[4][0] for info in infos})
if not resolved:
    print(f"No DNS A/AAAA records found for {domain}", file=sys.stderr)
    sys.exit(2)

local_ips = set()
try:
    out = subprocess.check_output(["ip", "-o", "addr", "show", "scope", "global"], text=True, stderr=subprocess.DEVNULL)
    for line in out.splitlines():
        parts = line.split()
        for idx, tok in enumerate(parts):
            if tok in ("inet", "inet6") and idx + 1 < len(parts):
                local_ips.add(parts[idx + 1].split("/")[0])
except Exception:
    pass

for flag, url in (("-4", "https://api.ipify.org"), ("-6", "https://api64.ipify.org")):
    try:
        out = subprocess.check_output(["curl", flag, "-fsS", "--max-time", "6", url], text=True, stderr=subprocess.DEVNULL).strip()
        if out:
            local_ips.add(out)
    except Exception:
        pass

matched = [ip for ip in resolved if ip in local_ips]
print(f"Resolved {domain} -> {', '.join(resolved)}")
print(f"VPS public/global IPs -> {', '.join(sorted(local_ips)) or 'none detected'}")
if not matched:
    print(f"ERROR: {domain} does not resolve to any detected IP of this VPS!", file=sys.stderr)
    sys.exit(3)
print(f"Matched VPS IP: {', '.join(matched)}")
PY

    if [[ "$dns_check_rc" -ne 0 ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_warn "ACME DNS check failed in --dry-run (live mode will abort until DNS A/AAAA points to this VPS)."
        else
            log_err "ACME DNS verification failed; fix DNS A/AAAA records for ${HY2_DOMAIN} and retry."
            exit 1
        fi
    else
        log_ok "DNS for '${HY2_DOMAIN}' points to this VPS."
    fi

    # 2. Verify TCP port 80 is free for standalone HTTP-01
    local port80_listeners=""
    if command -v ss >/dev/null 2>&1; then
        port80_listeners="$(ss -H -tlnp 'sport = :80' 2>/dev/null || true)"
    fi
    if [[ -n "$port80_listeners" ]]; then
        log_err "TCP port 80 is currently in use (required for acme.sh --standalone HTTP-01):"
        printf '%s\n' "$port80_listeners" | sed 's/^/    /' >&2
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_warn "Continuing --dry-run preview (live mode requires TCP:80 to be free)."
        else
            exit 1
        fi
    else
        log_ok "TCP port 80 is free for standalone HTTP-01 challenge."
    fi
}

provision_acme_cert() {
    verify_acme_prerequisites

    local acme_sh="/root/.acme.sh/acme.sh"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry "Would ensure 'socat' and '${acme_sh}' are installed."
        log_dry "Would issue Let's Encrypt EC-256 cert: ${acme_sh} --issue -d ${HY2_DOMAIN} --standalone --keylength ec-256"
        log_dry "Would install cert: ${acme_sh} --install-cert -d ${HY2_DOMAIN} --ecc --fullchain-file ${HY2_CERT} --key-file ${HY2_KEY} --reloadcmd \"systemctl restart x-ui\""
        return 0
    fi

    if ! command -v socat >/dev/null 2>&1; then
        log_info "Installing socat (required by acme.sh standalone mode)..."
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq socat
    fi

    if [[ ! -x "$acme_sh" ]]; then
        log_info "Installing acme.sh..."
        curl -fsSL https://get.acme.sh | sh -s -- email="acme@${HY2_DOMAIN}"
    fi

    if [[ ! -x "$acme_sh" ]]; then
        log_err "acme.sh installation did not produce ${acme_sh}."
        exit 1
    fi

    "$acme_sh" --set-default-ca --server letsencrypt >/dev/null

    log_info "Issuing Let's Encrypt EC-256 certificate for ${HY2_DOMAIN} (standalone HTTP-01)..."
    local issue_rc=0
    "$acme_sh" --issue -d "$HY2_DOMAIN" --standalone --keylength ec-256 || issue_rc=$?
    # acme.sh returns 2 when cert is already issued and renewal is skipped
    if [[ "$issue_rc" -ne 0 && "$issue_rc" -ne 2 ]]; then
        log_err "acme.sh --issue failed with exit code ${issue_rc}."
        exit 1
    fi

    mkdir -p "$(dirname "$HY2_CERT")"
    "$acme_sh" --install-cert -d "$HY2_DOMAIN" --ecc \
        --fullchain-file "$HY2_CERT" \
        --key-file "$HY2_KEY" \
        --reloadcmd "systemctl restart x-ui"

    chmod 644 "$HY2_CERT"
    chmod 600 "$HY2_KEY"
    log_ok "Installed Let's Encrypt certificate to ${HY2_CERT} & ${HY2_KEY} with auto-reload hook."
}

provision_certificates() {
    if [[ "$HY2_CERT_MODE" == "acme" ]]; then
        provision_acme_cert
    else
        provision_selfsigned_cert
    fi
}

backup_database() {
    DB_BACKUP="${XUI_DB}.bak-$(date +%Y%m%d-%H%M%S)"
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry "Would back up ${XUI_DB} -> ${DB_BACKUP} (via SQLite online backup API)"
        return 0
    fi

    if [[ ! -f "$XUI_DB" ]]; then
        log_err "3x-ui database not found at ${XUI_DB}. Ensure 3x-ui is installed and has started at least once."
        exit 1
    fi

    python3 - "$XUI_DB" "$DB_BACKUP" <<'PY'
import os, sqlite3, sys
src_path, dst_path = sys.argv[1], sys.argv[2]
src = sqlite3.connect(src_path, timeout=15)
dst = sqlite3.connect(dst_path)
try:
    with dst:
        src.backup(dst)
finally:
    dst.close()
    src.close()
os.chmod(dst_path, 0o600)
PY
    log_ok "Backed up ${XUI_DB} -> ${DB_BACKUP}"
}

restore_database() {
    local backup_path="$1"
    if [[ -z "$backup_path" || ! -f "$backup_path" ]]; then
        log_err "Cannot restore DB: backup '${backup_path}' not found."
        return 1
    fi
    log_warn "Restoring ${XUI_DB} from ${backup_path}..."
    python3 - "$backup_path" "$XUI_DB" <<'PY'
import sqlite3, sys
src_path, dst_path = sys.argv[1], sys.argv[2]
src = sqlite3.connect(src_path)
dst = sqlite3.connect(dst_path, timeout=15)
try:
    with dst:
        src.backup(dst)
finally:
    dst.close()
    src.close()
PY
    log_ok "Restored ${XUI_DB} from backup."
}

show_live_links() {
    if [[ ! -f "$XUI_DB" ]]; then
        log_err "3x-ui database not found at ${XUI_DB}. Deploy 3x-ui and dual nodes first."
        exit 1
    fi
    if [[ ! -r "$XUI_DB" ]]; then
        log_err "Cannot read ${XUI_DB} (try running as root)."
        exit 1
    fi

    python3 - "$XUI_DB" "$XUI_INSTALL_ENV" "$HOST" "$CLIENT_UP" "$CLIENT_DOWN" <<'PY'
import json
import os
import sqlite3
import subprocess
import sys
import urllib.parse

db_path, env_path, cli_host, client_up_s, client_down_s = sys.argv[1:6]
client_up = int(client_up_s)
client_down = int(client_down_s)


def format_uri_host(h):
    if ":" in h and not (h.startswith("[") and h.endswith("]")):
        return f"[{h}]"
    return h


def detect_public_ip():
    try:
        out = subprocess.check_output(
            ["curl", "-4", "-fsS", "--max-time", "4", "https://api.ipify.org"],
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
        if out:
            return out
    except Exception:
        pass
    try:
        out = subprocess.check_output(
            ["ip", "-4", "route", "get", "1.1.1.1"],
            text=True,
            stderr=subprocess.DEVNULL,
        )
        parts = out.split()
        if "src" in parts:
            idx = parts.index("src")
            if idx + 1 < len(parts):
                return parts[idx + 1]
    except Exception:
        pass
    return "<VPS_IP>"


def read_panel_info(conn, env_file):
    info = {
        "port": "",
        "base_path": "",
        "listen": "",
        "cert_file": "",
        "key_file": "",
        "username": "",
        "init_password": "",
    }
    try:
        for k, v in conn.execute(
            "SELECT key, value FROM settings WHERE key IN ('webPort','webBasePath','webListen','webCertFile','webKeyFile')"
        ):
            val = "" if v is None else str(v).strip()
            if k == "webPort":
                info["port"] = val
            elif k == "webBasePath":
                info["base_path"] = val
            elif k == "webListen":
                info["listen"] = val
            elif k == "webCertFile":
                info["cert_file"] = val
            elif k == "webKeyFile":
                info["key_file"] = val
        u_row = conn.execute("SELECT username FROM users ORDER BY id LIMIT 1").fetchone()
        if u_row and u_row[0]:
            info["username"] = str(u_row[0]).strip()
    except Exception:
        pass

    if os.path.isfile(env_file) and os.access(env_file, os.R_OK):
        try:
            with open(env_file, encoding="utf-8", errors="ignore") as f:
                for line in f:
                    line = line.strip()
                    if not line or line.startswith("#") or "=" not in line:
                        continue
                    k, v = line.split("=", 1)
                    k = k.strip()
                    v = v.strip().strip('"').strip("'")
                    if k == "XUI_PANEL_PORT" and not info["port"]:
                        info["port"] = v
                    elif k == "XUI_WEB_BASE_PATH" and not info["base_path"]:
                        info["base_path"] = v
                    elif k == "XUI_USERNAME" and not info["username"]:
                        info["username"] = v
                    elif k == "XUI_PASSWORD" and not info["init_password"]:
                        info["init_password"] = v
        except Exception:
            pass

    info["port"] = info["port"] or "2053"
    info["base_clean"] = info["base_path"].strip("/")
    info["url_path"] = f"/{info['base_clean']}" if info["base_clean"] else "/"
    info["scheme"] = "https" if (info["cert_file"] and info["key_file"]) else "http"
    return info


def is_cert_selfsigned(cert_file, sni):
    if cert_file and os.path.isfile(cert_file):
        try:
            out = subprocess.check_output(
                ["openssl", "x509", "-in", cert_file, "-noout", "-subject", "-issuer"],
                text=True,
                stderr=subprocess.DEVNULL,
            )
            subj = ""
            iss = ""
            for ln in out.splitlines():
                ln = ln.strip()
                if ln.startswith("subject="):
                    subj = ln.replace("subject=", "", 1).strip()
                elif ln.startswith("issuer="):
                    iss = ln.replace("issuer=", "", 1).strip()
            if subj and iss:
                return subj == iss
        except Exception:
            pass
    return sni == "www.bing.com"


conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
conn.row_factory = sqlite3.Row
try:
    panel = read_panel_info(conn, env_path)
    vless_row = conn.execute(
        "SELECT * FROM inbounds WHERE tag = 'in-443-tcp' OR (port = 443 AND protocol = 'vless') OR protocol = 'vless' "
        "ORDER BY CASE WHEN tag = 'in-443-tcp' THEN 0 WHEN port = 443 THEN 1 ELSE 2 END, enable DESC, id LIMIT 1"
    ).fetchone()
    hy2_row = conn.execute(
        "SELECT * FROM inbounds WHERE tag = 'in-443-udp' OR (port = 443 AND protocol = 'hysteria') OR protocol = 'hysteria' "
        "ORDER BY CASE WHEN tag = 'in-443-udp' THEN 0 WHEN port = 443 THEN 1 ELSE 2 END, enable DESC, id LIMIT 1"
    ).fetchone()
finally:
    conn.close()

# Determine host
host = cli_host
if not host:
    for row in (vless_row, hy2_row):
        if row and "share_addr" in row.keys() and row["share_addr"]:
            host = str(row["share_addr"]).strip()
            if host:
                break
if not host:
    host = detect_public_ip()

uri_host = format_uri_host(host)
yq = lambda s: json.dumps(str(s), ensure_ascii=False)

print("========================================================================")
print(" 0. 3x-ui Panel Access Info")
print("========================================================================")
listen_val = panel["listen"]
if listen_val in ("127.0.0.1", "::1", "localhost"):
    ssh_target = host if host != "<VPS_IP>" else detect_public_ip()
    print(f"  Mode       : Loopback-only ({listen_val}) -- SSH tunnel (zero public exposure)")
    print(f"  SSH Tunnel : ssh -L {panel['port']}:127.0.0.1:{panel['port']} root@{ssh_target}")
    print(f"  Local URL  : {panel['scheme']}://127.0.0.1:{panel['port']}{panel['url_path']}")
else:
    print(f"  Mode       : Listen {listen_val or '0.0.0.0'}:{panel['port']} ({panel['scheme'].upper()})")
    print(f"  Panel URL  : {panel['scheme']}://{uri_host}:{panel['port']}{panel['url_path']}")
if panel.get("username"):
    print(f"  Username   : {panel['username']}")
if panel.get("init_password"):
    print(f"  Password   : {panel['init_password']}  (初始密码，来自 /etc/x-ui/install-result.env)")
else:
    print("  Password   : cat /etc/x-ui/install-result.env")
print("  Reset Cmd  : /usr/local/x-ui/x-ui setting -username <新用户名> -password <新密码> && systemctl restart x-ui")
print()

yaml_entries = []

if vless_row:
    v_set = json.loads(vless_row["settings"] or "{}")
    v_str = json.loads(vless_row["stream_settings"] or "{}")
    clients = v_set.get("clients") if isinstance(v_set.get("clients"), list) else []
    c0 = clients[0] if clients and isinstance(clients[0], dict) else {}
    rs = v_str.get("realitySettings") if isinstance(v_str.get("realitySettings"), dict) else {}
    rs_inner = rs.get("settings") if isinstance(rs.get("settings"), dict) else {}

    v_port = int(vless_row["port"] or 443)
    v_remark = vless_row["remark"] or "vps-reality"
    v_uuid = c0.get("id", "")
    v_flow = c0.get("flow", "xtls-rprx-vision")
    snames = rs.get("serverNames") if isinstance(rs.get("serverNames"), list) else []
    target_host = str(rs.get("target") or rs.get("dest") or "").split(":")[0]
    v_sni = snames[0] if snames else (target_host or "www.icloud.com")
    v_pbk = rs_inner.get("publicKey", "")
    v_fp = rs_inner.get("fingerprint") or "chrome"
    sids = rs.get("shortIds") if isinstance(rs.get("shortIds"), list) else []
    v_sid = next((s for s in sids if isinstance(s, str) and s), "")
    v_spx = rs_inner.get("spiderX") or "/"

    vless_params = urllib.parse.urlencode(
        [
            ("type", "tcp"),
            ("encryption", "none"),
            ("security", "reality"),
            ("pbk", v_pbk),
            ("fp", v_fp),
            ("sni", v_sni),
            ("sid", v_sid),
            ("spx", v_spx),
            ("flow", v_flow),
        ],
        quote_via=urllib.parse.quote,
    )
    vless_uri = f"vless://{v_uuid}@{uri_host}:{v_port}?{vless_params}#{urllib.parse.quote(v_remark, safe='')}"

    print("========================================================================")
    print(f" 1. Ready-to-copy VLESS + Vision + Reality URI (TCP:{v_port})")
    print("========================================================================")
    print(vless_uri)
    print()

    yaml_entries.append(
        f"""  - name: {yq(v_remark)}
    type: vless
    server: {yq(host)}
    port: {v_port}
    uuid: {yq(v_uuid)}
    network: tcp
    tls: true
    udp: true
    flow: {yq(v_flow)}
    servername: {yq(v_sni)}
    client-fingerprint: {yq(v_fp)}
    reality-opts:
      public-key: {yq(v_pbk)}
      short-id: {yq(v_sid)}"""
    )
else:
    print("[WARN] No VLESS+Reality inbound found in /etc/x-ui/x-ui.db.", file=sys.stderr)

if hy2_row:
    h_set = json.loads(hy2_row["settings"] or "{}")
    h_str = json.loads(hy2_row["stream_settings"] or "{}")
    clients = h_set.get("clients") if isinstance(h_set.get("clients"), list) else []
    c0 = clients[0] if clients and isinstance(clients[0], dict) else {}
    tls = h_str.get("tlsSettings") if isinstance(h_str.get("tlsSettings"), dict) else {}
    fm = h_str.get("finalmask") if isinstance(h_str.get("finalmask"), dict) else {}
    qp = fm.get("quicParams") if isinstance(fm.get("quicParams"), dict) else {}
    udp_masks = fm.get("udp") if isinstance(fm.get("udp"), list) else []

    h_port = int(hy2_row["port"] or 443)
    h_remark = hy2_row["remark"] or "vps-hy2"
    h_auth = c0.get("auth") or c0.get("password") or ""
    h_sni = tls.get("serverName") or "www.bing.com"
    alpn_list = tls.get("alpn") if isinstance(tls.get("alpn"), list) and tls.get("alpn") else ["h3"]
    h_alpn = str(alpn_list[0])
    udp_hop = qp.get("udpHop") if isinstance(qp.get("udpHop"), dict) else {}
    h_hop = str(udp_hop.get("ports") or "")
    certs = tls.get("certificates") if isinstance(tls.get("certificates"), list) else []
    cert_file = certs[0].get("certificateFile", "") if certs and isinstance(certs[0], dict) else ""
    insecure = is_cert_selfsigned(cert_file, h_sni)

    obfs_type = "none"
    obfs_pw = ""
    for m in udp_masks:
        if isinstance(m, dict) and str(m.get("type", "")).lower() == "salamander":
            obfs_type = "salamander"
            obfs_pw = str((m.get("settings") or {}).get("password") or "")
            break

    hy2_q = [
        ("sni", h_sni),
        ("alpn", h_alpn),
    ]
    if h_hop:
        hy2_q.append(("mport", h_hop))
    hy2_q.append(("upmbps", str(client_up)))
    hy2_q.append(("downmbps", str(client_down)))
    if obfs_type == "salamander" and obfs_pw:
        hy2_q.append(("obfs", "salamander"))
        hy2_q.append(("obfs-password", obfs_pw))
    if insecure:
        hy2_q.append(("insecure", "1"))

    hy2_params = urllib.parse.urlencode(hy2_q, quote_via=urllib.parse.quote)
    hy2_uri = f"hysteria2://{urllib.parse.quote(h_auth, safe='')}@{uri_host}:{h_port}/?{hy2_params}#{urllib.parse.quote(h_remark, safe='')}"

    included_tags = ["upmbps", "downmbps"]
    if h_hop:
        included_tags.insert(0, "mport")
    if obfs_type == "salamander" and obfs_pw:
        included_tags.append("obfs=salamander")
    if insecure:
        included_tags.append("insecure=1")

    print("========================================================================")
    print(f" 2. Ready-to-copy Hysteria2 URI (subhub full-param: {', '.join(included_tags)})")
    print("========================================================================")
    print(hy2_uri)
    print()
    tip_extra = ""
    if obfs_type == "salamander" and obfs_pw:
        tip_extra = f"；当前已开启 Salamander 混淆，再补 &obfs=salamander&obfs-password={obfs_pw}"
    print(
        f"  [提示] 以后在 3x-ui 面板新增用户后直接复制 Hy2 链接，只需在末尾补 &upmbps={client_up}&downmbps={client_down}"
        f"（自签模式再补 &insecure=1）{tip_extra}"
    )
    print()

    hy2_yaml_lines = [
        f"  - name: {yq(h_remark)}",
        "    type: hysteria2",
        f"    server: {yq(host)}",
        f"    port: {h_port}",
    ]
    if h_hop:
        hy2_yaml_lines.append(f"    ports: {yq(h_hop)}")
        hy2_yaml_lines.append("    hop-interval: 30")
    hy2_yaml_lines.extend(
        [
            f"    password: {yq(h_auth)}",
            f"    up: {yq(f'{client_up} Mbps')}",
            f"    down: {yq(f'{client_down} Mbps')}",
        ]
    )
    if obfs_type == "salamander" and obfs_pw:
        hy2_yaml_lines.append("    obfs: salamander")
        hy2_yaml_lines.append(f"    obfs-password: {yq(obfs_pw)}")
    hy2_yaml_lines.extend(
        [
            f"    sni: {yq(h_sni)}",
            "    alpn:",
            f"      - {h_alpn}",
            f"    skip-cert-verify: {'true' if insecure else 'false'}",
        ]
    )
    yaml_entries.append("\n".join(hy2_yaml_lines))
else:
    print("[WARN] No Hysteria2 inbound found in /etc/x-ui/x-ui.db.", file=sys.stderr)

if yaml_entries:
    print("========================================================================")
    print(" 3. Clash Verge / Mihomo YAML Block")
    print("========================================================================")
    print("proxies:\n" + "\n\n".join(yaml_entries))
    print()
else:
    sys.exit(1)
PY
}

provision_and_validate_db() {
    RESULT_JSON_FILE="$(mktemp)"

    local py_rc=0
    python3 - \
        "$DRY_RUN" \
        "$XUI_DB" \
        "$XUI_INSTALL_ENV" \
        "$XRAY_BIN" \
        "$HOST" \
        "$REMARK_PREFIX" \
        "$REALITY_PORT" \
        "$HY2_PORT" \
        "$REALITY_SNI" \
        "$HY2_CERT_MODE" \
        "$HY2_SNI" \
        "$HY2_CERT" \
        "$HY2_KEY" \
        "$HY2_OBFS" \
        "$REJECT_UNKNOWN_SNI" \
        "$HOP_RANGE" \
        "$BRUTAL_UP" \
        "$BRUTAL_DOWN" \
        "$CLIENT_UP" \
        "$CLIENT_DOWN" \
        "${DB_BACKUP:-}" \
        "$SUMMARY_FILE" \
        "$RESULT_JSON_FILE" <<'PY' || py_rc=$?
import json
import os
import re
import secrets
import sqlite3
import string
import subprocess
import sys
import tempfile
import time
import urllib.parse
import uuid

(
    dry_run_s,
    db_path,
    env_path,
    xray_bin,
    host,
    remark_prefix,
    reality_port_s,
    hy2_port_s,
    reality_sni,
    hy2_cert_mode,
    hy2_sni,
    hy2_cert,
    hy2_key,
    hy2_obfs,
    reject_unknown_sni_s,
    hop_range,
    brutal_up,
    brutal_down,
    client_up,
    client_down,
    db_backup,
    summary_file,
    result_json_file,
) = sys.argv[1:24]

dry_run = dry_run_s == "1"
reject_unknown_sni = reject_unknown_sni_s == "1"
reality_port = int(reality_port_s)
hy2_port = int(hy2_port_s)
vless_tag = f"in-{reality_port}-tcp"
hy2_tag = f"in-{hy2_port}-udp"
now_ms = int(time.time() * 1000)

ALNUM = string.ascii_letters + string.digits
LOWER_ALNUM = string.ascii_lowercase + string.digits


def rand_str(length, alphabet=ALNUM):
    return "".join(secrets.choice(alphabet) for _ in range(length))


def gen_x25519(xray_path):
    if not xray_path:
        return ("<DRY_RUN_PRIVATE_KEY>", "<DRY_RUN_PUBLIC_KEY>")
    out = subprocess.check_output([xray_path, "x25519"], text=True, stderr=subprocess.STDOUT)
    priv = None
    pub = None
    for line in out.splitlines():
        line = line.strip()
        # Supports Xray >= 25/26 ("PrivateKey:" / "Password (PublicKey):") and older ("Private key:" / "Public key:")
        m_priv = re.match(r"^Private\s*Key\s*:\s*(\S+)", line, re.IGNORECASE)
        if m_priv:
            priv = m_priv.group(1)
            continue
        m_pub = re.match(r"^(?:Password\s*\(PublicKey\)|Password|Public\s*Key)\s*:\s*(\S+)", line, re.IGNORECASE)
        if m_pub:
            pub = m_pub.group(1)
            continue
    if not priv or not pub:
        raise RuntimeError(f"Failed to parse '{xray_path} x25519' output:\n{out}")
    return priv, pub


def format_uri_host(h):
    if ":" in h and not (h.startswith("[") and h.endswith("]")):
        return f"[{h}]"
    return h


def reality_server_names(sni):
    names = [sni]
    if sni.startswith("www.") and len(sni) > 4:
        apex = sni[4:]
        if "." in apex:
            names.append(apex)
    return names


def read_panel_info(conn, env_file):
    info = {
        "port": "",
        "base_path": "",
        "listen": "",
        "cert_file": "",
        "key_file": "",
        "username": "",
        "init_password": "",
    }
    if conn is not None:
        try:
            for k, v in conn.execute(
                "SELECT key, value FROM settings WHERE key IN ('webPort','webBasePath','webListen','webCertFile','webKeyFile')"
            ):
                val = "" if v is None else str(v).strip()
                if k == "webPort":
                    info["port"] = val
                elif k == "webBasePath":
                    info["base_path"] = val
                elif k == "webListen":
                    info["listen"] = val
                elif k == "webCertFile":
                    info["cert_file"] = val
                elif k == "webKeyFile":
                    info["key_file"] = val
            u_row = conn.execute("SELECT username FROM users ORDER BY id LIMIT 1").fetchone()
            if u_row and u_row[0]:
                info["username"] = str(u_row[0]).strip()
        except Exception:
            pass

    if os.path.isfile(env_file) and os.access(env_file, os.R_OK):
        try:
            with open(env_file, encoding="utf-8", errors="ignore") as f:
                for line in f:
                    line = line.strip()
                    if not line or line.startswith("#") or "=" not in line:
                        continue
                    k, v = line.split("=", 1)
                    k = k.strip()
                    v = v.strip().strip('"').strip("'")
                    if k == "XUI_PANEL_PORT" and not info["port"]:
                        info["port"] = v
                    elif k == "XUI_WEB_BASE_PATH" and not info["base_path"]:
                        info["base_path"] = v
                    elif k == "XUI_USERNAME" and not info["username"]:
                        info["username"] = v
                    elif k == "XUI_PASSWORD" and not info["init_password"]:
                        info["init_password"] = v
        except Exception:
            pass

    info["port"] = info["port"] or "2053"
    info["base_clean"] = info["base_path"].strip("/")
    info["url_path"] = f"/{info['base_clean']}" if info["base_clean"] else "/"
    info["scheme"] = "https" if (info["cert_file"] and info["key_file"]) else "http"
    return info


def build_vless_payload(existing_row):
    old_settings = {}
    old_stream = {}
    if existing_row:
        try:
            old_settings = json.loads(existing_row["settings"] or "{}")
        except Exception:
            old_settings = {}
        try:
            old_stream = json.loads(existing_row["stream_settings"] or "{}")
        except Exception:
            old_stream = {}

    old_clients = old_settings.get("clients") if isinstance(old_settings.get("clients"), list) else []
    old_c = old_clients[0] if old_clients and isinstance(old_clients[0], dict) else {}
    extra_clients = [c for c in old_clients[1:] if isinstance(c, dict)]

    client_uuid = old_c.get("id") or str(uuid.uuid4())
    client_auth = old_c.get("auth") or old_c.get("password") or rand_str(16)
    email = old_c.get("email") or f"{remark_prefix}-reality-{rand_str(6, LOWER_ALNUM)}"
    sub_id = old_c.get("subId") or rand_str(16, LOWER_ALNUM)
    created_at = old_c.get("created_at") or now_ms

    old_rs = old_stream.get("realitySettings") if isinstance(old_stream.get("realitySettings"), dict) else {}
    old_rs_inner = old_rs.get("settings") if isinstance(old_rs.get("settings"), dict) else {}

    priv_key = old_rs.get("privateKey") or ""
    pub_key = old_rs_inner.get("publicKey") or ""
    if not priv_key or not pub_key:
        priv_key, pub_key = gen_x25519(xray_bin)

    old_sids = old_rs.get("shortIds") if isinstance(old_rs.get("shortIds"), list) else []
    valid_sids = [s for s in old_sids if isinstance(s, str) and len(s) >= 2]
    if valid_sids:
        short_ids = valid_sids
        short_id = valid_sids[0]
    else:
        # Random 8-16 hex chars (4, 6, or 8 random bytes)
        short_id = secrets.token_hex(secrets.choice((4, 6, 8)))
        short_ids = [short_id]

    spider_x = old_rs_inner.get("spiderX") or ("/" + rand_str(12))
    if not spider_x.startswith("/"):
        spider_x = "/" + spider_x

    settings = {
        "clients": [
            {
                "id": client_uuid,
                "auth": client_auth,
                "password": client_auth,
                "flow": "xtls-rprx-vision",
                "email": email,
                "limitIp": 0,
                "totalGB": 0,
                "expiryTime": 0,
                "enable": True,
                "tgId": 0,
                "subId": sub_id,
                "comment": "",
                "reset": 0,
                "resetDay": 0,
                "resetWeekday": 0,
                "resetMax": 0,
                "security": "auto",
                "trafficReset": "never",
                "trafficResetDay": 1,
                "created_at": created_at,
                "updated_at": now_ms,
            }
        ] + extra_clients,
        "decryption": "none",
        "encryption": "none",
    }

    stream_settings = {
        "network": "tcp",
        "tcpSettings": {
            "acceptProxyProtocol": False,
            "header": {
                "type": "none",
            },
        },
        "security": "reality",
        "realitySettings": {
            "show": False,
            "xver": 0,
            "target": f"{reality_sni}:443",
            "serverNames": reality_server_names(reality_sni),
            "privateKey": priv_key,
            "minClientVer": "",
            "maxClientVer": "",
            "maxTimediff": 0,
            "shortIds": short_ids,
            "mldsa65Seed": "",
            "settings": {
                "publicKey": pub_key,
                "fingerprint": "chrome",
                "serverName": "",
                "spiderX": spider_x,
                "mldsa65Verify": "",
            },
        },
    }

    sniffing = {
        "enabled": True,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": True,
    }

    meta = {
        "remark": f"{remark_prefix}-reality",
        "tag": vless_tag,
        "port": reality_port,
        "uuid": client_uuid,
        "email": email,
        "public_key": pub_key,
        "short_id": short_id,
        "spider_x": spider_x,
        "sni": reality_sni,
        "fp": "chrome",
        "flow": "xtls-rprx-vision",
    }
    return settings, stream_settings, sniffing, meta


def build_hy2_payload(existing_row):
    old_settings = {}
    old_stream = {}
    if existing_row:
        try:
            old_settings = json.loads(existing_row["settings"] or "{}")
        except Exception:
            old_settings = {}
        try:
            old_stream = json.loads(existing_row["stream_settings"] or "{}")
        except Exception:
            old_stream = {}

    old_clients = old_settings.get("clients") if isinstance(old_settings.get("clients"), list) else []
    old_c = old_clients[0] if old_clients and isinstance(old_clients[0], dict) else {}
    extra_clients = [c for c in old_clients[1:] if isinstance(c, dict)]

    auth_pass = old_c.get("auth") or old_c.get("password") or rand_str(16)
    client_uuid = old_c.get("id") or str(uuid.uuid4())
    email = old_c.get("email") or f"{remark_prefix}-hy2-{rand_str(6, LOWER_ALNUM)}"
    sub_id = old_c.get("subId") or rand_str(16, LOWER_ALNUM)
    created_at = old_c.get("created_at") or now_ms

    # Preserve existing Salamander password on idempotent re-run if still in salamander mode
    obfs_pw = ""
    if hy2_obfs == "salamander":
        old_fm = old_stream.get("finalmask") if isinstance(old_stream.get("finalmask"), dict) else {}
        old_udp = old_fm.get("udp") if isinstance(old_fm.get("udp"), list) else []
        for m in old_udp:
            if isinstance(m, dict) and str(m.get("type", "")).lower() == "salamander":
                cand = str((m.get("settings") or {}).get("password") or "").strip()
                if cand:
                    obfs_pw = cand
                    break
        if not obfs_pw:
            obfs_pw = rand_str(16)

    settings = {
        "clients": [
            {
                "auth": auth_pass,
                "password": auth_pass,
                "id": client_uuid,
                "email": email,
                "limitIp": 0,
                "totalGB": 0,
                "expiryTime": 0,
                "enable": True,
                "tgId": 0,
                "subId": sub_id,
                "security": "auto",
                "comment": "",
                "reset": 0,
                "resetDay": 0,
                "resetWeekday": 0,
                "resetMax": 0,
                "trafficReset": "never",
                "trafficResetDay": 1,
                "created_at": created_at,
                "updated_at": now_ms,
            }
        ] + extra_clients,
        "version": 2,
    }

    # IMPORTANT: brutalUp & brutalDown MUST be strings with units (e.g. "200 mbps"), NEVER ints!
    finalmask = {
        "quicParams": {
            "congestion": "brutal",
            "brutalUp": f"{brutal_up} mbps",
            "brutalDown": f"{brutal_down} mbps",
            "maxIdleTimeout": 30,
            "keepAlivePeriod": 10,
            "udpHop": {
                "ports": hop_range,
            },
        }
    }
    if hy2_obfs == "salamander":
        finalmask["udp"] = [
            {
                "type": "salamander",
                "settings": {
                    "password": obfs_pw,
                },
            }
        ]

    stream_settings = {
        "network": "hysteria",
        "hysteriaSettings": {
            "version": 2,
            "udpIdleTimeout": 60,
        },
        "security": "tls",
        "tlsSettings": {
            "serverName": hy2_sni,
            "minVersion": "1.3",
            "maxVersion": "1.3",
            "cipherSuites": "",
            "rejectUnknownSni": reject_unknown_sni,
            "disableSystemRoot": False,
            "enableSessionResumption": False,
            "certificates": [
                {
                    "ocspStapling": 0,
                    "oneTimeLoading": False,
                    "usage": "encipherment",
                    "buildChain": False,
                    "certificateFile": hy2_cert,
                    "keyFile": hy2_key,
                }
            ],
            "alpn": ["h3"],
            "echServerKeys": "",
            "settings": {
                "echConfigList": "",
                "pinnedPeerCertSha256": [],
                "verifyPeerCertByName": "",
            },
        },
        "finalmask": finalmask,
    }

    sniffing = {
        "enabled": True,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": True,
    }

    meta = {
        "remark": f"{remark_prefix}-hy2",
        "tag": hy2_tag,
        "port": hy2_port,
        "auth": auth_pass,
        "email": email,
        "sni": hy2_sni,
        "alpn": "h3",
        "hop_range": hop_range,
        "brutal_up": f"{brutal_up} mbps",
        "brutal_down": f"{brutal_down} mbps",
        "client_up": int(client_up),
        "client_down": int(client_down),
        "cert_mode": hy2_cert_mode,
        "insecure": hy2_cert_mode == "selfsigned",
        "obfs": hy2_obfs,
        "obfs_password": obfs_pw if hy2_obfs == "salamander" else "",
        "reject_unknown_sni": reject_unknown_sni,
    }
    return settings, stream_settings, sniffing, meta


def row_to_xray_inbound(listen, port, protocol, settings, stream_settings, tag, sniffing):
    return {
        "listen": listen or "0.0.0.0",
        "port": int(port),
        "protocol": protocol,
        "settings": settings,
        "streamSettings": stream_settings,
        "tag": tag,
        "sniffing": sniffing,
    }


def upsert_inbound(conn, existing_row, user_id, sub_sort_index, port, protocol, tag, remark, settings, stream_settings, sniffing):
    cols_info = conn.execute("PRAGMA table_info(inbounds)").fetchall()
    valid_cols = {c[1] for c in cols_info}

    values = {
        "snapshot_revision": secrets.token_hex(16),
        "user_id": user_id,
        "up": existing_row["up"] if existing_row else 0,
        "down": existing_row["down"] if existing_row else 0,
        "total": existing_row["total"] if existing_row else 0,
        "remark": remark,
        "sub_sort_index": sub_sort_index,
        "exclude_from_sub": existing_row["exclude_from_sub"] if (existing_row and "exclude_from_sub" in existing_row.keys()) else 0,
        "enable": 1,
        "expiry_time": existing_row["expiry_time"] if existing_row else 0,
        "traffic_reset": existing_row["traffic_reset"] if (existing_row and "traffic_reset" in existing_row.keys()) else "never",
        "traffic_reset_day": existing_row["traffic_reset_day"] if (existing_row and "traffic_reset_day" in existing_row.keys()) else 1,
        "last_traffic_reset_time": existing_row["last_traffic_reset_time"] if (existing_row and "last_traffic_reset_time" in existing_row.keys()) else 0,
        "preserve_client_traffic": existing_row["preserve_client_traffic"] if (existing_row and "preserve_client_traffic" in existing_row.keys()) else 0,
        "listen": "",
        "port": int(port),
        "protocol": protocol,
        "settings": json.dumps(settings, indent=2, ensure_ascii=False),
        "stream_settings": json.dumps(stream_settings, indent=2, ensure_ascii=False),
        "tag": tag,
        "sniffing": json.dumps(sniffing, indent=2, ensure_ascii=False),
        "node_id": existing_row["node_id"] if (existing_row and "node_id" in existing_row.keys()) else None,
        "share_addr_strategy": "custom",
        "share_addr": host,
        "disable_flow": 0,
        "origin_node_guid": existing_row["origin_node_guid"] if (existing_row and "origin_node_guid" in existing_row.keys()) else "",
    }

    filtered = {k: v for k, v in values.items() if k in valid_cols}

    if existing_row:
        inbound_id = existing_row["id"]
        set_clause = ", ".join(f"`{k}` = ?" for k in filtered.keys())
        conn.execute(
            f"UPDATE inbounds SET {set_clause} WHERE id = ?",
            list(filtered.values()) + [inbound_id],
        )
        action = "updated"
    else:
        col_list = ", ".join(f"`{k}`" for k in filtered.keys())
        placeholders = ", ".join("?" for _ in filtered)
        cur = conn.execute(
            f"INSERT INTO inbounds ({col_list}) VALUES ({placeholders})",
            list(filtered.values()),
        )
        inbound_id = cur.lastrowid
        action = "inserted"

    return inbound_id, action


def upsert_client_traffic(conn, inbound_id, email):
    tables = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    if "client_traffics" not in tables:
        return
    existing = conn.execute("SELECT id FROM client_traffics WHERE email = ?", (email,)).fetchone()
    if existing:
        conn.execute(
            "UPDATE client_traffics SET inbound_id = ?, enable = 1 WHERE id = ?",
            (inbound_id, existing[0]),
        )
        return

    cols_info = conn.execute("PRAGMA table_info(client_traffics)").fetchall()
    valid_cols = {c[1] for c in cols_info}
    row_vals = {
        "inbound_id": inbound_id,
        "enable": 1,
        "email": email,
        "up": 0,
        "down": 0,
        "expiry_time": 0,
        "total": 0,
        "reset": 0,
        "reset_day": 0,
        "reset_weekday": 0,
        "reset_max": 0,
        "reset_count": 0,
        "last_online": 0,
        "last_sub_fetch": 0,
    }
    filtered = {k: v for k, v in row_vals.items() if k in valid_cols}
    col_list = ", ".join(f"`{k}`" for k in filtered.keys())
    placeholders = ", ".join("?" for _ in filtered)
    conn.execute(
        f"INSERT INTO client_traffics ({col_list}) VALUES ({placeholders})",
        list(filtered.values()),
    )


def upsert_v3_client_records(conn, inbound_id, client_dict, flow_override=""):
    """Sync client into 3x-ui v3.x normalized `clients` + `client_inbounds` tables.
    3x-ui v3.12.0+ builds bin/config.json from `clients` JOIN `client_inbounds`
    (not solely from `inbounds.settings.clients`)."""
    tables = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    if "clients" not in tables:
        return

    email = client_dict["email"]
    cols_info = conn.execute("PRAGMA table_info(clients)").fetchall()
    valid_cols = {c[1] for c in cols_info}

    client_auth = client_dict.get("auth") or client_dict.get("password") or rand_str(16)
    created_at = int(client_dict.get("created_at") or now_ms)

    existing = conn.execute("SELECT id FROM clients WHERE email = ?", (email,)).fetchone()
    if existing:
        client_id = existing[0]
        upd_vals = {
            "snapshot_revision": secrets.token_hex(16),
            "sub_id": client_dict.get("subId", ""),
            "uuid": client_dict.get("id", ""),
            "password": client_auth,
            "auth": client_auth,
            "flow": client_dict.get("flow", ""),
            "security": client_dict.get("security", "auto"),
            "enable": 1 if client_dict.get("enable", True) else 0,
            "updated_at": now_ms,
        }
        filtered_upd = {k: v for k, v in upd_vals.items() if k in valid_cols}
        if filtered_upd:
            set_clause = ", ".join(f"`{k}` = ?" for k in filtered_upd.keys())
            conn.execute(
                f"UPDATE clients SET {set_clause} WHERE id = ?",
                list(filtered_upd.values()) + [client_id],
            )
    else:
        row_vals = {
            "snapshot_revision": secrets.token_hex(16),
            "email": email,
            "sub_id": client_dict.get("subId", ""),
            "uuid": client_dict.get("id", ""),
            "password": client_auth,
            "auth": client_auth,
            "flow": client_dict.get("flow", ""),
            "security": client_dict.get("security", "auto"),
            "reverse": "",
            "client_host_rule_ids": "[]",
            "wg_devices": None,
            "wg_device_limit": 0,
            "wg_private_key": "",
            "wg_public_key": "",
            "wg_allowed_ips": "",
            "wg_pre_shared_key": "",
            "wg_keep_alive": 0,
            "wg_keep_alive_range": "",
            "wg_forwarded_ports": "",
            "secret": "",
            "ad_tag": "",
            "limit_ip": int(client_dict.get("limitIp", 0)),
            "limit_hwid": 0,
            "total_gb": int(client_dict.get("totalGB", 0)),
            "expiry_time": int(client_dict.get("expiryTime", 0)),
            "enable": 1 if client_dict.get("enable", True) else 0,
            "tg_id": int(client_dict.get("tgId", 0)),
            "group_name": "",
            "comment": client_dict.get("comment", ""),
            "reset": int(client_dict.get("reset", 0)),
            "reset_day": int(client_dict.get("resetDay", 0)),
            "reset_weekday": int(client_dict.get("resetWeekday", 0)),
            "reset_max": int(client_dict.get("resetMax", 0)),
            "traffic_reset": client_dict.get("trafficReset", "never"),
            "traffic_reset_day": int(client_dict.get("trafficResetDay", 1)),
            "created_at": created_at,
            "updated_at": now_ms,
            "sync_orphaned_at": 0,
            "sync_orphaned_by": 0,
        }
        filtered = {k: v for k, v in row_vals.items() if k in valid_cols}
        col_list = ", ".join(f"`{k}`" for k in filtered.keys())
        placeholders = ", ".join("?" for _ in filtered)
        cur = conn.execute(
            f"INSERT INTO clients ({col_list}) VALUES ({placeholders})",
            list(filtered.values()),
        )
        client_id = cur.lastrowid

    if "client_inbounds" in tables:
        ci_cols = {c[1] for c in conn.execute("PRAGMA table_info(client_inbounds)").fetchall()}
        ci_vals = {
            "client_id": client_id,
            "inbound_id": inbound_id,
            "flow_override": flow_override,
            "created_at": created_at,
        }
        ci_filtered = {k: v for k, v in ci_vals.items() if k in ci_cols}
        existing_link = conn.execute(
            "SELECT 1 FROM client_inbounds WHERE client_id = ? AND inbound_id = ?",
            (client_id, inbound_id),
        ).fetchone()
        if existing_link:
            if "flow_override" in ci_cols:
                conn.execute(
                    "UPDATE client_inbounds SET flow_override = ? WHERE client_id = ? AND inbound_id = ?",
                    (flow_override, client_id, inbound_id),
                )
        else:
            col_list = ", ".join(f"`{k}`" for k in ci_filtered.keys())
            placeholders = ", ".join("?" for _ in ci_filtered)
            conn.execute(
                f"INSERT INTO client_inbounds ({col_list}) VALUES ({placeholders})",
                list(ci_filtered.values()),
            )


def run_xray_config_test(xray_path, inbounds_list):
    test_cfg = {
        "log": {"loglevel": "warning"},
        "inbounds": inbounds_list,
        "outbounds": [{"protocol": "freedom", "tag": "direct"}],
    }
    fd, tmp_cfg = tempfile.mkstemp(prefix="xray-test-", suffix=".json")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(test_cfg, f, indent=2)
        os.chmod(tmp_cfg, 0o600)
        proc = subprocess.run(
            [xray_path, "run", "-test", "-c", tmp_cfg],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        return proc.returncode, proc.stdout
    finally:
        if os.path.exists(tmp_cfg):
            os.remove(tmp_cfg)


def build_outputs(vless_meta, hy2_meta, vless_action, hy2_action, panel_info):
    uri_host = format_uri_host(host)

    # 1. VLESS+Vision+Reality URI
    vless_params = urllib.parse.urlencode(
        [
            ("type", "tcp"),
            ("encryption", "none"),
            ("security", "reality"),
            ("pbk", vless_meta["public_key"]),
            ("fp", vless_meta["fp"]),
            ("sni", vless_meta["sni"]),
            ("sid", vless_meta["short_id"]),
            ("spx", vless_meta["spider_x"]),
            ("flow", vless_meta["flow"]),
        ],
        quote_via=urllib.parse.quote,
    )
    vless_remark_enc = urllib.parse.quote(vless_meta["remark"], safe="")
    vless_uri = f"vless://{vless_meta['uuid']}@{uri_host}:{vless_meta['port']}?{vless_params}#{vless_remark_enc}"

    # 2. subhub-ready Hysteria2 URI (mport + upmbps + downmbps + optional obfs + optional insecure=1)
    hy2_q = [
        ("sni", hy2_meta["sni"]),
        ("alpn", hy2_meta["alpn"]),
        ("mport", hy2_meta["hop_range"]),
        ("upmbps", str(hy2_meta["client_up"])),
        ("downmbps", str(hy2_meta["client_down"])),
    ]
    if hy2_meta["obfs"] == "salamander" and hy2_meta["obfs_password"]:
        hy2_q.append(("obfs", "salamander"))
        hy2_q.append(("obfs-password", hy2_meta["obfs_password"]))
    if hy2_meta["insecure"]:
        hy2_q.append(("insecure", "1"))
    hy2_params = urllib.parse.urlencode(hy2_q, quote_via=urllib.parse.quote)
    hy2_remark_enc = urllib.parse.quote(hy2_meta["remark"], safe="")
    hy2_auth_enc = urllib.parse.quote(hy2_meta["auth"], safe="")
    hy2_uri = f"hysteria2://{hy2_auth_enc}@{uri_host}:{hy2_meta['port']}/?{hy2_params}#{hy2_remark_enc}"

    # 3. Clash Verge / Mihomo YAML block (JSON-quoted scalars for IPv6 & special-char safety)
    skip_verify_str = "true" if hy2_meta["insecure"] else "false"
    yq = lambda s: json.dumps(str(s), ensure_ascii=False)

    hy2_obfs_yaml = ""
    if hy2_meta["obfs"] == "salamander" and hy2_meta["obfs_password"]:
        hy2_obfs_yaml = (
            f"    obfs: salamander\n"
            f"    obfs-password: {yq(hy2_meta['obfs_password'])}\n"
        )

    yaml_block = f"""proxies:
  - name: {yq(vless_meta['remark'])}
    type: vless
    server: {yq(host)}
    port: {vless_meta['port']}
    uuid: {yq(vless_meta['uuid'])}
    network: tcp
    tls: true
    udp: true
    flow: {yq(vless_meta['flow'])}
    servername: {yq(vless_meta['sni'])}
    client-fingerprint: {yq(vless_meta['fp'])}
    reality-opts:
      public-key: {yq(vless_meta['public_key'])}
      short-id: {yq(vless_meta['short_id'])}

  - name: {yq(hy2_meta['remark'])}
    type: hysteria2
    server: {yq(host)}
    port: {hy2_meta['port']}
    ports: {yq(hy2_meta['hop_range'])}
    hop-interval: 30
    password: {yq(hy2_meta['auth'])}
    up: {yq(f"{hy2_meta['client_up']} Mbps")}
    down: {yq(f"{hy2_meta['client_down']} Mbps")}
{hy2_obfs_yaml}    sni: {yq(hy2_meta['sni'])}
    alpn:
      - h3
    skip-cert-verify: {skip_verify_str}"""

    # 4. Machine-readable JSON summary
    summary = {
        "dry_run": dry_run,
        "host": host,
        "db_backup": db_backup or None,
        "summary_file": None if (dry_run or summary_file == "none") else summary_file,
        "panel": panel_info,
        "inbounds": {
            "reality": {
                "action": vless_action,
                "tag": vless_meta["tag"],
                "remark": vless_meta["remark"],
                "protocol": "vless",
                "port": vless_meta["port"],
                "transport": "tcp",
                "flow": vless_meta["flow"],
                "uuid": vless_meta["uuid"],
                "sni": vless_meta["sni"],
                "public_key": vless_meta["public_key"],
                "short_id": vless_meta["short_id"],
                "spider_x": vless_meta["spider_x"],
                "fingerprint": vless_meta["fp"],
                "uri": vless_uri,
            },
            "hysteria2": {
                "action": hy2_action,
                "tag": hy2_meta["tag"],
                "remark": hy2_meta["remark"],
                "protocol": "hysteria",
                "port": hy2_meta["port"],
                "transport": "udp",
                "auth": hy2_meta["auth"],
                "cert_mode": hy2_meta["cert_mode"],
                "insecure": hy2_meta["insecure"],
                "reject_unknown_sni": hy2_meta["reject_unknown_sni"],
                "obfs": hy2_meta["obfs"],
                "obfs_password": hy2_meta["obfs_password"] or None,
                "sni": hy2_meta["sni"],
                "alpn": ["h3"],
                "hop_range": hy2_meta["hop_range"],
                "brutal_up": hy2_meta["brutal_up"],
                "brutal_down": hy2_meta["brutal_down"],
                "client_up_mbps": hy2_meta["client_up"],
                "client_down_mbps": hy2_meta["client_down"],
                "uri": hy2_uri,
            },
        },
        "clash_yaml": yaml_block,
    }
    return summary


if dry_run:
    existing_vless = None
    existing_hy2 = None
    panel_info = None
    if os.path.isfile(db_path) and os.access(db_path, os.R_OK):
        try:
            conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
            conn.row_factory = sqlite3.Row
            panel_info = read_panel_info(conn, env_path)
            existing_vless = conn.execute(
                "SELECT * FROM inbounds WHERE protocol = 'vless' ORDER BY CASE WHEN tag = ? THEN 0 WHEN port = ? THEN 1 WHEN tag = 'in-443-tcp' THEN 2 ELSE 3 END, id LIMIT 1",
                (vless_tag, reality_port),
            ).fetchone()
            existing_hy2 = conn.execute(
                "SELECT * FROM inbounds WHERE protocol = 'hysteria' ORDER BY CASE WHEN tag = ? THEN 0 WHEN port = ? THEN 1 WHEN tag = 'in-443-udp' THEN 2 ELSE 3 END, id LIMIT 1",
                (hy2_tag, hy2_port),
            ).fetchone()
            conn.close()
        except Exception as e:
            print(f"[DRY ] Could not read existing {db_path}: {e}", file=sys.stderr)

    v_set, v_str, v_snf, v_meta = build_vless_payload(existing_vless)
    h_set, h_str, h_snf, h_meta = build_hy2_payload(existing_hy2)

    v_action = "would-update" if existing_vless else "would-insert"
    h_action = "would-update" if existing_hy2 else "would-insert"

    print(f"[DRY ] Inbound A (TCP:{reality_port} VLESS+Reality): {v_action} (tag={v_meta['tag']}, remark={v_meta['remark']}, sni={v_meta['sni']})")
    print(f"[DRY ] Inbound B (UDP:{hy2_port} Hysteria2+Brutal): {h_action} (tag={h_meta['tag']}, remark={h_meta['remark']}, obfs={h_meta['obfs']}, rejectUnknownSni={h_meta['reject_unknown_sni']})")

    if xray_bin and os.path.isfile(hy2_cert) and os.path.isfile(hy2_key):
        rc, out = run_xray_config_test(
            xray_bin,
            [
                row_to_xray_inbound("", reality_port, "vless", v_set, v_str, v_meta["tag"], v_snf),
                row_to_xray_inbound("", hy2_port, "hysteria", h_set, h_str, h_meta["tag"], h_snf),
            ],
        )
        if rc == 0:
            print("[ OK ] Dry-run 'xray run -test' passed against generated dual-inbound JSON.")
        else:
            print(f"[ERR ] Dry-run 'xray run -test' FAILED (exit {rc}):\n{out}", file=sys.stderr)
            sys.exit(1)
    elif xray_bin:
        print(f"[DRY ] Skipping live 'xray run -test' in dry-run because {hy2_cert} does not exist yet.")

    if summary_file != "none":
        print(f"[DRY ] Would write chmod 600 summary file -> {summary_file}")

    summary = build_outputs(v_meta, h_meta, v_action, h_action, panel_info)
    with open(result_json_file, "w", encoding="utf-8") as f:
        json.dump(summary, f, indent=2, ensure_ascii=False)
    sys.exit(0)

# --- Live mode: write to SQLite and validate via xray run -test BEFORE restarting x-ui ---
conn = sqlite3.connect(db_path, timeout=15)
conn.row_factory = sqlite3.Row
try:
    panel_info = read_panel_info(conn, env_path)
    user_row = conn.execute("SELECT id FROM users ORDER BY id LIMIT 1").fetchone()
    user_id = user_row["id"] if user_row else 1

    existing_vless = conn.execute(
        "SELECT * FROM inbounds WHERE protocol = 'vless' ORDER BY CASE WHEN tag = ? THEN 0 WHEN port = ? THEN 1 WHEN tag = 'in-443-tcp' THEN 2 ELSE 3 END, id LIMIT 1",
        (vless_tag, reality_port),
    ).fetchone()
    existing_hy2 = conn.execute(
        "SELECT * FROM inbounds WHERE protocol = 'hysteria' ORDER BY CASE WHEN tag = ? THEN 0 WHEN port = ? THEN 1 WHEN tag = 'in-443-udp' THEN 2 ELSE 3 END, id LIMIT 1",
        (hy2_tag, hy2_port),
    ).fetchone()

    v_set, v_str, v_snf, v_meta = build_vless_payload(existing_vless)
    h_set, h_str, h_snf, h_meta = build_hy2_payload(existing_hy2)

    with conn:
        v_id, v_action = upsert_inbound(
            conn, existing_vless, user_id, 1, reality_port, "vless", vless_tag, v_meta["remark"], v_set, v_str, v_snf
        )
        upsert_client_traffic(conn, v_id, v_meta["email"])
        upsert_v3_client_records(conn, v_id, v_set["clients"][0], flow_override="xtls-rprx-vision")

        h_id, h_action = upsert_inbound(
            conn, existing_hy2, user_id, 2, hy2_port, "hysteria", hy2_tag, h_meta["remark"], h_set, h_str, h_snf
        )
        upsert_client_traffic(conn, h_id, h_meta["email"])
        upsert_v3_client_records(conn, h_id, h_set["clients"][0], flow_override="")

    print(f"[ OK ] SQLite inbounds provisioned: {vless_tag} (TCP:{reality_port}, {v_action}, id={v_id}), {hy2_tag} (UDP:{hy2_port}, {h_action}, id={h_id})")

    # Read back all enabled inbounds directly from DB and validate with xray run -test
    all_inbounds = []
    for row in conn.execute("SELECT * FROM inbounds WHERE enable = 1 ORDER BY id"):
        all_inbounds.append(
            row_to_xray_inbound(
                row["listen"] or "",
                row["port"],
                row["protocol"],
                json.loads(row["settings"] or "{}"),
                json.loads(row["stream_settings"] or "{}"),
                row["tag"],
                json.loads(row["sniffing"] or "{}"),
            )
        )
finally:
    conn.close()

rc, out = run_xray_config_test(xray_bin, all_inbounds)
if rc != 0:
    print(f"[ERR ] 'xray run -test' FAILED (exit {rc}) before restarting x-ui:\n{out}", file=sys.stderr)
    sys.exit(42)

print("[ OK ] 'xray run -test' passed against DB-generated inbound configuration.")
summary = build_outputs(v_meta, h_meta, v_action, h_action, panel_info)
with open(result_json_file, "w", encoding="utf-8") as f:
    json.dump(summary, f, indent=2, ensure_ascii=False)
PY

    if [[ "$py_rc" -ne 0 ]]; then
        if [[ "$DRY_RUN" -eq 0 && -n "${DB_BACKUP:-}" ]]; then
            log_err "Provisioning or Xray validation failed (code ${py_rc}); rolling back ${XUI_DB}!"
            restore_database "$DB_BACKUP"
        fi
        exit 1
    fi

    if [[ "$DRY_RUN" -eq 0 ]]; then
        log_info "Restarting x-ui service to apply new inbounds..."
        systemctl restart x-ui
        local ready=0 i
        for i in 1 2 3 4 5 6 7 8; do
            sleep 1
            if systemctl is-active --quiet x-ui && [[ -f "$XUI_CONFIG_JSON" ]]; then
                ready=1
                break
            fi
        done

        if [[ "$ready" -ne 1 ]]; then
            log_err "x-ui failed to become active after restart! Restoring DB backup and restarting..."
            restore_database "$DB_BACKUP"
            systemctl restart x-ui || true
            exit 1
        fi

        if ! "$XRAY_BIN" run -test -c "$XUI_CONFIG_JSON" >/dev/null 2>&1; then
            log_err "Post-restart ${XUI_CONFIG_JSON} failed 'xray run -test'! Restoring DB backup and restarting..."
            restore_database "$DB_BACKUP"
            systemctl restart x-ui || true
            exit 1
        fi

        if ! python3 - "$XUI_CONFIG_JSON" "$REALITY_PORT" "$HY2_PORT" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1], encoding="utf-8"))
r_port, h_port = int(sys.argv[2]), int(sys.argv[3])
ibs = cfg.get("inbounds", [])
v = next((i for i in ibs if i.get("protocol") == "vless" and int(i.get("port", 0)) == r_port), None)
h = next((i for i in ibs if i.get("protocol") == "hysteria" and int(i.get("port", 0)) == h_port), None)
v_ok = bool(v and any(c.get("flow") == "xtls-rprx-vision" for c in v.get("settings", {}).get("clients", []) if isinstance(c, dict)))
h_ok = bool(h and any(c.get("auth") for c in h.get("settings", {}).get("clients", []) if isinstance(c, dict)))
if not (v_ok and h_ok):
    print(f"Live config.json client check failed: vless(TCP:{r_port})_ok={v_ok}, hy2(UDP:{h_port})_ok={h_ok}", file=sys.stderr)
    sys.exit(1)
PY
        then
            log_err "Post-restart ${XUI_CONFIG_JSON} is missing active VLESS/Hy2 clients! Check 3x-ui clients/client_inbounds sync."
            exit 1
        fi
        log_ok "x-ui restarted cleanly and live ${XUI_CONFIG_JSON} passed 'xray run -test' with active VLESS + Hy2 clients."
    fi

    # Print formatted deliverables and optionally write chmod 600 summary file (live runs only)
    python3 - "$RESULT_JSON_FILE" "$DRY_RUN" "$SUMMARY_FILE" <<'PY'
import datetime
import json
import os
import sys
import tempfile

result_path, dry_run_s, summary_file = sys.argv[1:4]
dry_run = dry_run_s == "1"

with open(result_path, encoding="utf-8") as f:
    data = json.load(f)

host = data["host"]
panel = data.get("panel")
v_info = data["inbounds"]["reality"]
h_info = data["inbounds"]["hysteria2"]
v_uri = v_info["uri"]
h_uri = h_info["uri"]
yaml_block = data["clash_yaml"]

json_out = dict(data)
json_out.pop("clash_yaml", None)

hy2_tags = ["mport", "upmbps", "downmbps"]
if h_info.get("obfs") == "salamander":
    hy2_tags.append("obfs=salamander")
if h_info.get("insecure"):
    hy2_tags.append("insecure=1")

tip_extra = ""
if h_info.get("obfs") == "salamander" and h_info.get("obfs_password"):
    tip_extra = f"；当前已开启 Salamander 混淆，再补 &obfs=salamander&obfs-password={h_info['obfs_password']}"

manual_tip = (
    f"以后在 3x-ui 面板新增用户后直接复制 Hy2 链接，只需在末尾补 "
    f"&upmbps={h_info['client_up_mbps']}&downmbps={h_info['client_down_mbps']}"
    f"（自签模式再补 &insecure=1）{tip_extra}"
)

lines = []
if panel:
    lines.append("========================================================================")
    lines.append(" 0. 3x-ui Panel Access Info")
    lines.append("========================================================================")
    listen_val = panel.get("listen") or ""
    p_port = panel.get("port") or "2053"
    p_path = panel.get("url_path") or "/"
    p_scheme = panel.get("scheme") or "http"
    if listen_val in ("127.0.0.1", "::1", "localhost"):
        lines.append(f"  Mode       : Loopback-only ({listen_val}) -- SSH tunnel (zero public exposure)")
        lines.append(f"  SSH Tunnel : ssh -L {p_port}:127.0.0.1:{p_port} root@{host}")
        lines.append(f"  Local URL  : {p_scheme}://127.0.0.1:{p_port}{p_path}")
    else:
        uri_host = f"[{host}]" if (":" in host and not host.startswith("[")) else host
        lines.append(f"  Mode       : Listen {listen_val or '0.0.0.0'}:{p_port} ({p_scheme.upper()})")
        lines.append(f"  Panel URL  : {p_scheme}://{uri_host}:{p_port}{p_path}")
    if panel.get("username"):
        lines.append(f"  Username   : {panel['username']}")
    if panel.get("init_password"):
        lines.append(f"  Password   : {panel['init_password']}  (初始密码，来自 /etc/x-ui/install-result.env)")
    else:
        lines.append("  Password   : cat /etc/x-ui/install-result.env")
    lines.append("  Reset Cmd  : /usr/local/x-ui/x-ui setting -username <新用户名> -password <新密码> && systemctl restart x-ui")
    lines.append("")

lines.extend(
    [
        "========================================================================",
        f" 1. Ready-to-copy VLESS + Vision + Reality URI (TCP:{v_info['port']})",
        "========================================================================",
        v_uri,
        "",
        "========================================================================",
        f" 2. Ready-to-copy Hysteria2 URI (subhub full-param: {', '.join(hy2_tags)})",
        "========================================================================",
        h_uri,
        "",
        f"  [提示] {manual_tip}",
        "",
        "========================================================================",
        " 3. Clash Verge / Mihomo YAML Block",
        "========================================================================",
        yaml_block,
    ]
)

report_text = "\n".join(lines) + "\n"
print()
print(report_text, end="")
print()
print("========================================================================")
print(" 4. JSON Summary")
print("========================================================================")
print(json.dumps(json_out, indent=2, ensure_ascii=False))

if not dry_run and summary_file and summary_file.lower() != "none":
    ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
    header = (
        f"# 1key-3xui Deployment Summary\n"
        f"# Generated : {ts}\n"
        f"# Host      : {host}\n"
        f"# Reality   : TCP:{v_info['port']} (SNI={v_info['sni']}, fp={v_info['fingerprint']}, flow={v_info['flow']})\n"
        f"# Hysteria2 : UDP:{h_info['port']} (cert={h_info['cert_mode']}, SNI={h_info['sni']}, hop={h_info['hop_range']}, "
        f"brutal={h_info['brutal_up']}/{h_info['brutal_down']}, obfs={h_info['obfs']}, "
        f"rejectUnknownSni={h_info['reject_unknown_sni']})\n\n"
    )
    parent = os.path.dirname(os.path.abspath(summary_file))
    if parent:
        os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".1key-summary-", dir=parent or None)
    try:
        os.chmod(tmp_path, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as sf:
            sf.write(header + report_text)
        os.replace(tmp_path, summary_file)
        os.chmod(summary_file, 0o600)
    except Exception:
        if os.path.exists(tmp_path):
            os.remove(tmp_path)
        raise
    print(f"\n[ OK ] Saved deployment summary (chmod 600) to {summary_file}")
PY

    rm -f "$RESULT_JSON_FILE"
    RESULT_JSON_FILE=""
}

main() {
    parse_args "$@"
    validate_inputs
    require_root_if_live
    check_required_tools

    if [[ "$SHOW_LINKS" -eq 1 ]]; then
        show_live_links
        return 0
    fi

    detect_xray_bin

    log_info "Target host=${HOST}, prefix=${REMARK_PREFIX}, reality=TCP:${REALITY_PORT} (sni=${REALITY_SNI}), hy2=UDP:${HY2_PORT}"
    log_info "Hysteria2: cert-mode=${HY2_CERT_MODE}, sni=${HY2_SNI}, obfs=${HY2_OBFS}, rejectUnknownSni=${REJECT_UNKNOWN_SNI}, hop=${HOP_RANGE}, server-brutal=${BRUTAL_UP}/${BRUTAL_DOWN} mbps, client=${CLIENT_UP}/${CLIENT_DOWN} mbps"

    resolve_and_check_reality_sni
    provision_certificates
    backup_database
    provision_and_validate_db

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry "Dry-run complete. No certs, database rows, summary file, or services were modified."
    else
        log_ok "04-provision-dual-nodes.sh completed successfully."
    fi
}

main "$@"
