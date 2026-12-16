#!/usr/bin/env bash
# 03-install-3xui-xray.sh -- Install 3x-ui, configure panel listenIP (127.0.0.1 or 0.0.0.0), and pin/keep Xray-core
# Idempotent, supports amd64 (64) & arm64 (arm64-v8a), --dry-run capable.

set -euo pipefail

DRY_RUN=0
LISTEN_ALL=0
LISTEN_LOCALHOST=0
SKIP_XUI_INSTALL=0
XRAY_VERSION="v26.6.27"
XRAY_KEEP=0

XUI_DIR="/usr/local/x-ui"
XUI_BIN="${XUI_DIR}/x-ui"
XUI_BIN_DIR="${XUI_DIR}/bin"
XUI_DB="/etc/x-ui/x-ui.db"
XUI_INSTALL_ENV="/etc/x-ui/install-result.env"
XUI_INSTALL_URL="https://raw.githubusercontent.com/MHSanaei/3x-ui/main/install.sh"
XUI_TMP_INSTALLER=""
XRAY_WORKDIR=""

cleanup_tmp() {
    if [[ -n "${XUI_TMP_INSTALLER:-}" && -f "$XUI_TMP_INSTALLER" ]]; then
        rm -f "$XUI_TMP_INSTALLER"
    fi
    if [[ -n "${XRAY_WORKDIR:-}" && -d "$XRAY_WORKDIR" ]]; then
        rm -rf "$XRAY_WORKDIR"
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
Usage: 03-install-3xui-xray.sh [OPTIONS]

Install 3x-ui panel, configure panel listenIP (127.0.0.1 SSH-tunnel or 0.0.0.0), and pin/keep Xray-core.

Options:
  --xray-version <VER|keep>  Xray-core release tag to pin, or 'keep' to keep 3x-ui's bundled Xray (default: v26.6.27)
                             NOTE: Xray >= 26.7.11 / 26.11.9 breaks Mihomo/Clash Verge Reality
                             clients (1.8.2) & forces X25519MLKEM768; keep v26.6.27 unless tested.
  --listen-localhost         Run `x-ui setting -listenIP 127.0.0.1` (recommended SSH-tunnel default, zero public exposure)
  --listen-all               Run `x-ui setting -listenIP 0.0.0.0` (for reverse proxies / allowlist / public HTTPS)
                             IMPORTANT: Pair with 02-nftables-setup.sh --panel-port or enable panel SSL!
  --skip-xui-install         Skip installing 3x-ui (only apply listenIP / pin Xray-core)
  --dry-run                  Preview detected arch, URLs, and actions without modifying the system
  -h, --help                 Show this help message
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
            --xray-version)
                require_value "$@"
                XRAY_VERSION="$2"
                shift 2
                ;;
            --listen-localhost)
                LISTEN_LOCALHOST=1
                shift
                ;;
            --listen-all)
                LISTEN_ALL=1
                shift
                ;;
            --skip-xui-install)
                SKIP_XUI_INSTALL=1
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

    if [[ "$LISTEN_ALL" -eq 1 && "$LISTEN_LOCALHOST" -eq 1 ]]; then
        log_err "--listen-localhost and --listen-all are mutually exclusive."
        exit 1
    fi

    local xray_ver_lc
    xray_ver_lc="$(printf '%s' "$XRAY_VERSION" | tr '[:upper:]' '[:lower:]')"
    if [[ "$xray_ver_lc" == "keep" ]]; then
        XRAY_KEEP=1
        XRAY_VER_NUM="keep"
        XRAY_VER_TAG="keep"
        return 0
    fi

    # Normalize version tag: ensure leading 'v' for GitHub release URL
    XRAY_VERSION="${XRAY_VERSION#v}"
    if [[ ! "$XRAY_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z._-]+)?$ ]]; then
        log_err "Invalid --xray-version: '${XRAY_VERSION}' (expected semver like v26.6.27 or 'keep')."
        exit 1
    fi
    XRAY_VER_NUM="$XRAY_VERSION"
    XRAY_VER_TAG="v${XRAY_VERSION}"
}

require_root_if_live() {
    if [[ "$DRY_RUN" -eq 0 && "$EUID" -ne 0 ]]; then
        log_err "This script must be run as root (or pass --dry-run to preview)."
        exit 1
    fi
}

detect_arch() {
    local raw
    raw="$(uname -m)"
    case "$raw" in
        x86_64|amd64)
            XUI_ARCH="amd64"
            XRAY_ZIP_ARCH="64"
            ;;
        aarch64|arm64)
            XUI_ARCH="arm64"
            XRAY_ZIP_ARCH="arm64-v8a"
            ;;
        *)
            log_err "Unsupported CPU architecture: '${raw}' (supported: x86_64/amd64, aarch64/arm64)."
            exit 1
            ;;
    esac
    XRAY_BIN="${XUI_BIN_DIR}/xray-linux-${XUI_ARCH}"
    XRAY_ZIP_NAME="Xray-linux-${XRAY_ZIP_ARCH}.zip"
    if [[ "$XRAY_KEEP" -eq 0 ]]; then
        XRAY_ZIP_URL="https://github.com/XTLS/Xray-core/releases/download/${XRAY_VER_TAG}/${XRAY_ZIP_NAME}"
        XRAY_DGST_URL="${XRAY_ZIP_URL}.dgst"
    else
        XRAY_ZIP_URL=""
        XRAY_DGST_URL=""
    fi
}

ensure_dependencies() {
    local required=()
    if [[ "$SKIP_XUI_INSTALL" -eq 0 || "$XRAY_KEEP" -eq 0 ]]; then
        required+=("curl")
    fi
    if [[ "$XRAY_KEEP" -eq 0 ]]; then
        required+=("unzip" "sha256sum")
    fi

    local missing=()
    local cmd
    for cmd in "${required[@]+"${required[@]}"}"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done

    if [[ "${#missing[@]}" -eq 0 ]]; then
        return 0
    fi

    local pkgs=()
    for cmd in "${missing[@]}"; do
        case "$cmd" in
            curl) pkgs+=("curl" "ca-certificates") ;;
            unzip) pkgs+=("unzip") ;;
            sha256sum) pkgs+=("coreutils") ;;
        esac
    done

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry "Missing tools (${missing[*]}); would install packages: ${pkgs[*]}"
        return 0
    fi

    log_info "Installing missing dependencies: ${pkgs[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq "${pkgs[@]}"
    log_ok "Dependencies installed."
}

print_install_notes() {
    cat <<'EOF'
------------------------------------------------------------------------
  3x-ui Installation & Security Notes
------------------------------------------------------------------------
  1. Default SSH-tunnel mode (--listen-localhost -> 127.0.0.1) or behind
     an external reverse proxy: SKIP panel SSL setup in the installer.
  2. If accessing via a reverse-proxy relay IP (--listen-all), opt out of
     host-wide Fail2ban IP limiting so one typo never bans your relay IP.
  3. Record the generated panel port, webBasePath, username, and password.
------------------------------------------------------------------------
EOF
}

install_3xui() {
    if [[ "$SKIP_XUI_INSTALL" -eq 1 ]]; then
        log_info "Skipping 3x-ui installation (--skip-xui-install)."
        return 0
    fi

    print_install_notes

    if [[ -x "$XUI_BIN" ]]; then
        local existing_ver
        existing_ver="$("$XUI_BIN" -v 2>/dev/null | head -n 1 || echo 'unknown')"
        log_ok "3x-ui is already installed at ${XUI_BIN} (version: ${existing_ver}); skipping installer."
        return 0
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry "Would install 3x-ui via: bash <(curl -Ls ${XUI_INSTALL_URL})"
        return 0
    fi

    log_info "Running official MHSanaei/3x-ui installer..."
    XUI_TMP_INSTALLER="$(mktemp)"
    curl -fsSL "$XUI_INSTALL_URL" -o "$XUI_TMP_INSTALLER"
    if [[ ! -t 0 && -r /dev/tty ]]; then
        bash "$XUI_TMP_INSTALLER" </dev/tty
    else
        bash "$XUI_TMP_INSTALLER"
    fi
    rm -f "$XUI_TMP_INSTALLER"
    XUI_TMP_INSTALLER=""

    if [[ ! -x "$XUI_BIN" ]]; then
        log_err "3x-ui installer finished, but ${XUI_BIN} was not found."
        exit 1
    fi
    log_ok "3x-ui installed successfully."
}

configure_listen_ip() {
    if [[ "$LISTEN_LOCALHOST" -eq 1 ]]; then
        log_info "Configuring 3x-ui panel to listen ONLY on 127.0.0.1 (SSH-tunnel mode, zero public exposure)."
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry "Would run: ${XUI_BIN} setting -listenIP 127.0.0.1"
            return 0
        fi
        if [[ ! -x "$XUI_BIN" ]]; then
            log_err "${XUI_BIN} not found; cannot set -listenIP 127.0.0.1."
            exit 1
        fi
        "$XUI_BIN" setting -listenIP 127.0.0.1
        log_ok "Updated 3x-ui panel listenIP to 127.0.0.1."
        NEED_RESTART=1
        return 0
    fi

    if [[ "$LISTEN_ALL" -eq 1 ]]; then
        log_warn "Configuring 3x-ui panel to listen on 0.0.0.0."
        log_warn "SECURITY REMINDER: Pair with 'scripts/02-nftables-setup.sh --panel-port <PORT> --allow-ip <IP>' or enable panel SSL!"

        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry "Would run: ${XUI_BIN} setting -listenIP 0.0.0.0"
            return 0
        fi

        if [[ ! -x "$XUI_BIN" ]]; then
            log_err "${XUI_BIN} not found; cannot set -listenIP 0.0.0.0."
            exit 1
        fi

        "$XUI_BIN" setting -listenIP 0.0.0.0
        log_ok "Updated 3x-ui panel listenIP to 0.0.0.0."
        NEED_RESTART=1
        return 0
    fi
}

get_installed_xray_version() {
    if [[ -x "$XRAY_BIN" ]]; then
        "$XRAY_BIN" version 2>/dev/null | awk 'NR==1 { print $2 }'
    else
        echo ""
    fi
}

pin_xray_version() {
    if [[ "$XRAY_KEEP" -eq 1 ]]; then
        local cur_ver
        cur_ver="$(get_installed_xray_version)"
        log_ok "Keeping 3x-ui bundled Xray-core (--xray-version keep; current: ${cur_ver:-bundled after install})."
        return 0
    fi

    log_info "Target Xray-core version: ${XRAY_VER_TAG} (${XRAY_ZIP_NAME})"
    if [[ "$XRAY_VER_TAG" == "v26.6.27" ]]; then
        log_info "Pinning v26.6.27 avoids Xray >= 26.7.11 / 26.11.9 Reality breakage on Mihomo/Clash Verge (1.8.2) & X25519MLKEM768."
    fi

    local old_ver
    old_ver="$(get_installed_xray_version)"
    log_info "Current Xray binary (${XRAY_BIN}): ${old_ver:-not installed}"

    if [[ "$old_ver" == "$XRAY_VER_NUM" ]]; then
        log_ok "Xray-core is already pinned to ${XRAY_VER_TAG}; skipping download."
        return 0
    fi

    local bak_suffix="${old_ver:-unknown}"
    local bak_path="${XRAY_BIN}.bak-${bak_suffix}"
    if [[ -e "$bak_path" ]]; then
        bak_path="${bak_path}-$(date +%Y%m%d-%H%M%S)"
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry "Would download: ${XRAY_ZIP_URL}"
        log_dry "Would verify SHA-256 via: ${XRAY_DGST_URL}"
        if [[ -x "$XRAY_BIN" ]]; then
            log_dry "Would back up existing binary -> ${bak_path}"
        fi
        log_dry "Would install extracted 'xray' -> ${XRAY_BIN}, verify version, and restart x-ui."
        return 0
    fi

    if [[ ! -d "$XUI_BIN_DIR" ]]; then
        log_err "3x-ui bin directory ${XUI_BIN_DIR} does not exist. Install 3x-ui first (do not pass --skip-xui-install)."
        exit 1
    fi

    XRAY_WORKDIR="$(mktemp -d)"

    log_info "Downloading ${XRAY_ZIP_URL}..."
    curl -fsSL --retry 3 --connect-timeout 15 "$XRAY_ZIP_URL" -o "${XRAY_WORKDIR}/${XRAY_ZIP_NAME}"

    if curl -fsSL --retry 2 --connect-timeout 10 "$XRAY_DGST_URL" -o "${XRAY_WORKDIR}/${XRAY_ZIP_NAME}.dgst" 2>/dev/null; then
        local expected_sha actual_sha
        expected_sha="$(awk -F'=' '/^SHA2?(-?256)[[:space:]]*=/ { gsub(/[[:space:]]/, "", $2); print tolower($2); exit }' "${XRAY_WORKDIR}/${XRAY_ZIP_NAME}.dgst")"
        if [[ -n "$expected_sha" ]]; then
            actual_sha="$(sha256sum "${XRAY_WORKDIR}/${XRAY_ZIP_NAME}" | awk '{ print tolower($1) }')"
            if [[ "$actual_sha" != "$expected_sha" ]]; then
                log_err "SHA-256 mismatch for ${XRAY_ZIP_NAME}!"
                log_err "  Expected: ${expected_sha}"
                log_err "  Actual:   ${actual_sha}"
                exit 1
            fi
            log_ok "SHA-256 checksum verified (${actual_sha:0:16}...)."
        else
            log_warn "Could not parse SHA256 from .dgst file; proceeding after archive extraction check."
        fi
    else
        log_warn "Could not fetch .dgst checksum file; proceeding after binary version verification."
    fi

    unzip -qo "${XRAY_WORKDIR}/${XRAY_ZIP_NAME}" xray -d "$XRAY_WORKDIR"
    chmod 755 "${XRAY_WORKDIR}/xray"

    local staged_ver
    staged_ver="$("${XRAY_WORKDIR}/xray" version 2>/dev/null | awk 'NR==1 { print $2 }')"
    if [[ "$staged_ver" != "$XRAY_VER_NUM" ]]; then
        log_err "Extracted xray binary reports version '${staged_ver}', expected '${XRAY_VER_NUM}'."
        exit 1
    fi
    log_ok "Verified staged binary version: ${staged_ver}"

    if [[ -f "$XRAY_BIN" ]]; then
        cp -a "$XRAY_BIN" "$bak_path"
        log_ok "Backed up previous Xray binary -> ${bak_path}"
    fi

    # Atomic replace (avoids ETXTBSY if xray is currently running)
    local staged_target="${XRAY_BIN}.new.$$"
    install -m 755 "${XRAY_WORKDIR}/xray" "$staged_target"
    if [[ -f "$XRAY_BIN" ]]; then
        chown --reference="$XRAY_BIN" "$staged_target" 2>/dev/null || true
    fi
    mv -f "$staged_target" "$XRAY_BIN"

    rm -rf "$XRAY_WORKDIR"
    XRAY_WORKDIR=""

    local live_ver
    live_ver="$(get_installed_xray_version)"
    if [[ "$live_ver" != "$XRAY_VER_NUM" ]]; then
        log_err "Post-install verification failed: ${XRAY_BIN} reports '${live_ver}'."
        exit 1
    fi
    log_ok "Installed Xray-core ${live_ver} at ${XRAY_BIN}."
    "$XRAY_BIN" version | head -n 2 | sed 's/^/    /'
    NEED_RESTART=1
}

restart_xui_if_needed() {
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry "Would restart x-ui service via: systemctl restart x-ui"
        return 0
    fi

    if [[ "${NEED_RESTART:-0}" -eq 0 ]]; then
        if systemctl is-active --quiet x-ui 2>/dev/null; then
            log_ok "x-ui is already active and no restart was needed."
            return 0
        fi
    fi

    log_info "Restarting x-ui service..."
    systemctl restart x-ui
    sleep 2
    if ! systemctl is-active --quiet x-ui; then
        log_err "x-ui service failed to start! Check: journalctl -u x-ui -n 50 --no-pager"
        exit 1
    fi
    log_ok "x-ui service is active and running."
}

detect_public_ip() {
    local ip=""
    if command -v curl >/dev/null 2>&1; then
        ip="$(curl -4 -fsS --max-time 4 https://api.ipify.org 2>/dev/null || true)"
    fi
    if [[ -z "$ip" ]] && command -v ip >/dev/null 2>&1; then
        ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
    fi
    printf '%s' "${ip:-<VPS_IP>}"
}

print_panel_access_helper() {
    if [[ "$DRY_RUN" -eq 1 ]]; then
        if [[ "$LISTEN_LOCALHOST" -eq 1 ]]; then
            log_dry "After live install/config, would print SSH tunnel helper: ssh -L <PORT>:127.0.0.1:<PORT> root@<VPS_IP> -> http://127.0.0.1:<PORT>/<BASE_PATH>"
        fi
        return 0
    fi

    local info_line=""
    if command -v python3 >/dev/null 2>&1; then
        info_line="$(python3 - "$XUI_DB" "$XUI_INSTALL_ENV" <<'PY'
import os, sqlite3, sys

db_path, env_path = sys.argv[1], sys.argv[2]
web_port = ""
web_base = ""
web_listen = ""
web_cert = ""
web_key = ""

if os.path.isfile(db_path) and os.access(db_path, os.R_OK):
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
        for k, v in conn.execute(
            "SELECT key, value FROM settings WHERE key IN ('webPort','webBasePath','webListen','webCertFile','webKeyFile')"
        ):
            val = "" if v is None else str(v).strip()
            if k == "webPort":
                web_port = val
            elif k == "webBasePath":
                web_base = val
            elif k == "webListen":
                web_listen = val
            elif k == "webCertFile":
                web_cert = val
            elif k == "webKeyFile":
                web_key = val
        conn.close()
    except Exception:
        pass

if os.path.isfile(env_path) and os.access(env_path, os.R_OK):
    try:
        with open(env_path, encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                k = k.strip()
                v = v.strip().strip('"').strip("'")
                if k == "XUI_PANEL_PORT" and not web_port:
                    web_port = v
                elif k == "XUI_WEB_BASE_PATH" and not web_base:
                    web_base = v
    except Exception:
        pass

scheme = "https" if (web_cert and web_key) else "http"
base_clean = web_base.strip("/")
print(f"{web_port or '2053'}|{base_clean}|{web_listen}|{scheme}")
PY
)"
    elif [[ -r "$XUI_INSTALL_ENV" ]]; then
        local env_port env_base
        env_port="$(awk -F= '/^XUI_PANEL_PORT=/{gsub(/["'\''[:space:]]/,"",$2); print $2; exit}' "$XUI_INSTALL_ENV")"
        env_base="$(awk -F= '/^XUI_WEB_BASE_PATH=/{gsub(/["'\''[:space:]]/,"",$2); gsub(/^\/+|\/+$/,"",$2); print $2; exit}' "$XUI_INSTALL_ENV")"
        local fallback_listen=""
        if [[ "$LISTEN_LOCALHOST" -eq 1 ]]; then
            fallback_listen="127.0.0.1"
        elif [[ "$LISTEN_ALL" -eq 1 ]]; then
            fallback_listen="0.0.0.0"
        fi
        info_line="${env_port:-2053}|${env_base}|${fallback_listen}|http"
    fi

    if [[ -z "$info_line" ]]; then
        return 0
    fi

    local panel_port base_clean web_listen scheme
    IFS='|' read -r panel_port base_clean web_listen scheme <<<"$info_line"
    local url_path="/"
    if [[ -n "$base_clean" ]]; then
        url_path="/${base_clean}"
    fi

    if [[ "$web_listen" == "127.0.0.1" || "$web_listen" == "::1" || "$web_listen" == "localhost" ]]; then
        local vps_ip
        vps_ip="$(detect_public_ip)"
        cat <<EOF
------------------------------------------------------------------------
  3x-ui Panel SSH Tunnel Access (bound to ${web_listen}, zero public exposure)
------------------------------------------------------------------------
  SSH Tunnel:  ssh -L ${panel_port}:127.0.0.1:${panel_port} root@${vps_ip}
  Local URL:   ${scheme}://127.0.0.1:${panel_port}${url_path}
------------------------------------------------------------------------
EOF
    else
        log_info "3x-ui panel detected: listen=${web_listen:-0.0.0.0}, port=${panel_port}, basePath=${url_path}, scheme=${scheme}"
    fi
}

main() {
    NEED_RESTART=0
    parse_args "$@"
    require_root_if_live
    detect_arch

    log_info "Detected architecture: $(uname -m) -> x-ui arch='${XUI_ARCH}', Xray release='${XRAY_ZIP_ARCH}'"

    ensure_dependencies
    install_3xui
    configure_listen_ip
    pin_xray_version
    restart_xui_if_needed
    print_panel_access_helper

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry "Dry-run complete. No system changes were made."
    else
        log_ok "03-install-3xui-xray.sh completed successfully."
    fi
}

main "$@"
