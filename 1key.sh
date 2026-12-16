#!/usr/bin/env bash
# 1key.sh -- 1key-3xui: 一键交互式部署满血高隐蔽 3x-ui 双协议节点
#   - TCP:443  VLESS + Vision + Reality (自动优选最低延迟 TLS 1.3 + H2 SNI)
#   - UDP:443  Hysteria2 + 端口跳跃 (nftables) + Brutal + ACME/自签 + 可选 Salamander 混淆
# 支持独立 curl 一键启动与本地 git clone 启动，支持 --dry-run 与 --non-interactive。

set -euo pipefail

# --- Defaults & Constants ---
DRY_RUN=0
NON_INTERACTIVE=0
REPO_RAW_BASE="https://raw.githubusercontent.com/ExoticSkywing/1key-3xui/main"
INSTALL_DIR="/opt/1key-3xui"
SHORTCUT_PATH="/usr/local/bin/1key-3xui"
SUMMARY_FILE="/root/1key-3xui-summary.txt"

XUI_DIR="/usr/local/x-ui"
XUI_BIN="${XUI_DIR}/x-ui"
XUI_BIN_DIR="${XUI_DIR}/bin"
XUI_DB="/etc/x-ui/x-ui.db"
XUI_ENV_FILE="/etc/x-ui/install-result.env"
NFT_PORTHOP="/etc/nftables.d/hy2-porthop.conf"
NFT_GUARD="/etc/nftables.d/xui-guard.conf"

DEFAULT_XRAY_VERSION="v26.6.27"
DEFAULT_HOP_RANGE="20000-40000"
DEFAULT_BRUTAL_UP="200"
DEFAULT_BRUTAL_DOWN="200"
DEFAULT_CLIENT_UP="50"
DEFAULT_CLIENT_DOWN="150"
DEFAULT_SELF_SNI="www.bing.com"
DRY_RUN_PLACEHOLDER_HOST="198.51.100.10"

REQUIRED_SCRIPTS=(
    "01-sys-tune.sh"
    "02-nftables-setup.sh"
    "03-install-3xui-xray.sh"
    "04-provision-dual-nodes.sh"
    "05-verify-vps.sh"
)

# Runtime state
SCRIPTS_DIR=""
ACTIVE_LAUNCHER_PATH=""
BOOTSTRAP_TMP_DIR=""
PYTHON_SHIM_DIR=""
PYTHON_BIN=""
TTY_EOF=0

DETECTED_IPV4=""
DETECTED_IPV6=""
PANEL_PORT=""
PANEL_LISTEN=""
PANEL_BASE_PATH=""
PANEL_SSL=0
XRAY_INSTALLED=0
XRAY_CUR_VER=""
XRAY_BIN_PATH=""

# Detect whether /dev/tty is genuinely openable (critical for `curl ... | bash`)
TTY_INPUT_AVAILABLE=0
if [[ -r /dev/tty ]] && ( : </dev/tty ) 2>/dev/null; then
    TTY_INPUT_AVAILABLE=1
fi

cleanup_tmp() {
    if [[ -n "${BOOTSTRAP_TMP_DIR:-}" && -d "$BOOTSTRAP_TMP_DIR" ]]; then
        rm -rf "$BOOTSTRAP_TMP_DIR"
    fi
    if [[ -n "${PYTHON_SHIM_DIR:-}" && -d "$PYTHON_SHIM_DIR" ]]; then
        rm -rf "$PYTHON_SHIM_DIR"
    fi
}
trap cleanup_tmp EXIT

# --- Colors & Logging ---
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_GREEN='\033[0;32m'
    C_YELLOW='\033[0;33m'
    C_RED='\033[0;31m'
    C_CYAN='\033[0;36m'
    C_BOLD='\033[1m'
    C_DIM='\033[2m'
    C_RESET='\033[0m'
else
    C_GREEN='' C_YELLOW='' C_RED='' C_CYAN='' C_BOLD='' C_DIM='' C_RESET=''
fi

log_info() { printf '%b[INFO]%b %s\n' "$C_CYAN" "$C_RESET" "$*"; }
log_ok()   { printf '%b[ OK ]%b %s\n' "$C_GREEN" "$C_RESET" "$*"; }
log_warn() { printf '%b[WARN]%b %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
log_err()  { printf '%b[ERR ]%b %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
log_dry()  { printf '%b[DRY ]%b %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
log_step() {
    printf '\n%b========================================================================%b\n' "$C_CYAN" "$C_RESET"
    printf '%b  %s%b\n' "$C_BOLD" "$*" "$C_RESET"
    printf '%b========================================================================%b\n' "$C_CYAN" "$C_RESET"
}
hr_line() {
    printf '%b------------------------------------------------------------------------%b\n' "$C_DIM" "$C_RESET"
}

# --- Usage & Argument Parsing ---
usage() {
    cat <<'EOF'
用法: 1key.sh [选项]

1key-3xui —— 新 VPS 登录 SSH 后的一键交互式部署入口（VLESS+Vision+Reality + Hysteria2 端口跳跃/Brutal）。

选项:
  --dry-run                只读预览模式：向下游脚本透传 --dry-run，不修改系统文件、防火墙或数据库
  --non-interactive        非交互模式：跳过交互菜单，使用全部推荐默认参数直接执行一键部署流程
  --repo-raw-base <URL>    指定脚本拉取基础 URL（默认: https://raw.githubusercontent.com/ExoticSkywing/1key-3xui/main）
  --install-dir <DIR>      独立拉取模式下的本地安装目录（默认: /opt/1key-3xui）
  -h, --help               显示本帮助信息并退出

环境变量:
  GH_TOKEN                 若 GitHub 仓库为私有，可传入含 Contents 只读权限的 PAT 自动鉴权拉取

快速示例:
  # 公开仓库一键启动
  bash <(curl -fsSL https://raw.githubusercontent.com/ExoticSkywing/1key-3xui/main/1key.sh)

  # 私有仓库一键启动
  GH_TOKEN="<GH_TOKEN>" bash <(curl -fsSL -H "Authorization: token $GH_TOKEN" \
    https://raw.githubusercontent.com/ExoticSkywing/1key-3xui/main/1key.sh)

  # 全自动只读预览测试
  bash 1key.sh --non-interactive --dry-run
EOF
}

require_value() {
    local flag="$1"
    if [[ $# -lt 2 || -z "$2" ]]; then
        log_err "参数 ${flag} 需要提供一个值。"
        exit 1
    fi
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            --non-interactive)
                NON_INTERACTIVE=1
                shift
                ;;
            --repo-raw-base)
                require_value "$@"
                REPO_RAW_BASE="${2%/}"
                shift 2
                ;;
            --install-dir)
                require_value "$@"
                INSTALL_DIR="$2"
                if [[ "$INSTALL_DIR" != "/" ]]; then
                    INSTALL_DIR="${INSTALL_DIR%/}"
                fi
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_err "未知选项: $1"
                usage >&2
                exit 1
                ;;
        esac
    done
}

# --- Generic & TTY Helpers ---
trim_str() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

tty_read() {
    # Usage: tty_read "<prompt>" <varname> [default]
    local prompt="$1"
    local varname="$2"
    local default_val="${3:-}"
    local input=""
    TTY_EOF=0

    if [[ "$NON_INTERACTIVE" -eq 1 ]]; then
        printf -v "$varname" '%s' "$default_val"
        return 0
    fi

    if [[ "$TTY_INPUT_AVAILABLE" -eq 1 ]]; then
        if ! read -r -p "$prompt" input </dev/tty; then
            TTY_EOF=1
            input=""
        fi
    else
        if ! read -r -p "$prompt" input; then
            TTY_EOF=1
            input=""
        fi
    fi

    input="${input//$'\r'/}"
    input="$(trim_str "$input")"
    if [[ -z "$input" ]]; then
        input="$default_val"
    fi
    printf -v "$varname" '%s' "$input"
}

tty_pause() {
    if [[ "$NON_INTERACTIVE" -eq 1 ]]; then
        return 0
    fi
    local _dummy=""
    printf '\n'
    tty_read "按回车键返回主菜单..." _dummy ""
}

run_script_with_tty() {
    local script_path="$1"
    shift
    if [[ "$NON_INTERACTIVE" -eq 0 && "$TTY_INPUT_AVAILABLE" -eq 1 ]]; then
        bash "$script_path" "$@" </dev/tty
    else
        bash "$script_path" "$@"
    fi
}

find_python3() {
    if [[ -n "$PYTHON_BIN" ]]; then
        return 0
    fi
    local cand
    for cand in python3 python; do
        if command -v "$cand" >/dev/null 2>&1; then
            if "$cand" -c 'import sys; sys.exit(0 if sys.version_info[0] >= 3 else 1)' >/dev/null 2>&1; then
                PYTHON_BIN="$cand"
                return 0
            fi
        fi
    done
    return 1
}

ensure_working_python3_for_dry_run() {
    # In read-only --dry-run mode on environments where `python3` is a non-functional stub
    # (e.g. Windows Store alias) while `python` is Python 3, expose a temporary shim for child scripts.
    if [[ "$DRY_RUN" -ne 1 ]]; then
        return 0
    fi
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import sys; sys.exit(0 if sys.version_info[0] >= 3 else 1)' >/dev/null 2>&1; then
        return 0
    fi
    if find_python3 && [[ "$PYTHON_BIN" != "python3" ]]; then
        local real_py
        real_py="$(command -v "$PYTHON_BIN" 2>/dev/null || true)"
        if [[ -n "$real_py" ]]; then
            PYTHON_SHIM_DIR="$(mktemp -d)"
            local escaped_py="${real_py//\'/\'\\\'\'}"
            cat > "${PYTHON_SHIM_DIR}/python3" <<EOF
#!/usr/bin/env bash
exec '${escaped_py}' "\$@"
EOF
            chmod 755 "${PYTHON_SHIM_DIR}/python3"
            export PATH="${PYTHON_SHIM_DIR}:${PATH}"
        fi
    fi
}

# --- Validation Helpers ---
is_valid_port() {
    local val="$1"
    [[ "$val" =~ ^[0-9]+$ ]] && (( val >= 1 && val <= 65535 ))
}

is_valid_positive_int() {
    local val="$1"
    [[ "$val" =~ ^[0-9]+$ ]] && (( val >= 1 && val <= 100000 ))
}

is_valid_hop_range() {
    local val="$1"
    local target_port="${2:-443}"
    if [[ ! "$val" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        return 1
    fi
    local start_p="${BASH_REMATCH[1]}"
    local end_p="${BASH_REMATCH[2]}"
    if (( start_p < 1 || end_p > 65535 || start_p >= end_p )); then
        return 1
    fi
    if (( start_p <= target_port && end_p >= target_port )); then
        return 1
    fi
    return 0
}

detect_port_conflict() {
    # Print occupying process name if <tcp|udp> <port> is bound by a non-xray process; empty if free or xray.
    local proto="$1"
    local port="$2"
    command -v ss >/dev/null 2>&1 || return 0
    local ss_flag="-tlnp"
    [[ "$proto" == "udp" ]] && ss_flag="-ulnp"
    local lines=""
    lines="$(ss -H "$ss_flag" "sport = :${port}" 2>/dev/null || true)"
    [[ -n "$lines" ]] || return 0
    if grep -qi 'xray' <<<"$lines"; then
        return 0
    fi
    local proc=""
    proc="$(grep -oE 'users:\(\("[^"]+"' <<<"$lines" | head -n 1 | sed -E 's/^users:\(\("//; s/"$//' || true)"
    if [[ -n "$proc" ]]; then
        printf '%s' "$proc"
    else
        printf 'other-process'
    fi
}

pick_free_port() {
    local proto="$1"
    shift
    local p
    for p in "$@"; do
        if [[ -z "$(detect_port_conflict "$proto" "$p")" ]]; then
            printf '%s' "$p"
            return 0
        fi
    done
    printf '%s' "$1"
}

normalize_domain_input() {
    local raw="$1"
    raw="$(trim_str "$raw")"
    raw="${raw#https://}"
    raw="${raw#http://}"
    raw="${raw%%/*}"
    raw="${raw%%:*}"
    raw="${raw%.}"
    printf '%s' "${raw,,}"
}

is_valid_domain() {
    local d="$1"
    [[ ${#d} -le 253 ]] || return 1
    [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]
}

is_valid_ipv4() {
    local ip="$1"
    if [[ ! "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        return 1
    fi
    local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
    (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 ))
}

is_valid_ipv6() {
    local ip="$1"
    [[ "$ip" == *:* ]] || return 1
    [[ "$ip" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    [[ "$ip" != *:::* ]] || return 1
    return 0
}

is_valid_ip_or_cidr() {
    local item="$1"
    local addr="$item"
    local prefix=""
    if [[ "$item" == */* ]]; then
        addr="${item%/*}"
        prefix="${item#*/}"
        [[ "$prefix" =~ ^[0-9]+$ ]] || return 1
    fi
    if is_valid_ipv4 "$addr"; then
        if [[ -n "$prefix" ]]; then
            (( 10#$prefix >= 0 && 10#$prefix <= 32 )) || return 1
        fi
        return 0
    fi
    if is_valid_ipv6 "$addr"; then
        if [[ -n "$prefix" ]]; then
            (( 10#$prefix >= 0 && 10#$prefix <= 128 )) || return 1
        fi
        return 0
    fi
    return 1
}

sanitize_remark_prefix() {
    local raw="$1"
    local clean
    clean="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+//; s/-+$//; s/-{2,}/-/g')"
    clean="${clean:0:24}"
    clean="${clean%-}"
    printf '%s' "$clean"
}

default_remark_prefix() {
    local host_raw=""
    host_raw="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo 'vps')"
    local clean
    clean="$(sanitize_remark_prefix "$host_raw")"
    case "$clean" in
        ""|localhost|debian|ubuntu|linux|vps|instance*)
            printf 'vps'
            ;;
        *)
            printf '%s' "$clean"
            ;;
    esac
}

normalize_xray_version() {
    local raw="$1"
    raw="$(trim_str "$raw")"
    if [[ "${raw,,}" == "keep" ]]; then
        printf 'keep'
        return 0
    fi
    raw="${raw#v}"
    if [[ ! "$raw" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z._-]+)?$ ]]; then
        return 1
    fi
    printf 'v%s' "$raw"
    return 0
}

# --- Root & Environment Checks ---
require_root_if_live() {
    if [[ "$DRY_RUN" -eq 0 && "${EUID:-$(id -u)}" -ne 0 ]]; then
        log_err "实机模式必须使用 root 权限运行（例如: sudo bash 1key.sh）。"
        log_info "如需只读预览，请追加 --dry-run 参数。"
        exit 1
    fi
}

# --- Auto-Bootstrap & Shortcut Installation ---
resolve_script_dir() {
    local src="${BASH_SOURCE[0]:-}"
    if [[ -z "$src" || "$src" == /dev/fd/* || "$src" == /proc/self/fd/* || "$src" == "bash" || "$src" == "-" ]]; then
        printf ''
        return 0
    fi
    if command -v readlink >/dev/null 2>&1; then
        local resolved=""
        resolved="$(readlink -f "$src" 2>/dev/null || true)"
        if [[ -n "$resolved" && -f "$resolved" ]]; then
            dirname "$resolved"
            return 0
        fi
    fi
    if [[ -f "$src" ]]; then
        (cd -P "$(dirname "$src")" >/dev/null 2>&1 && pwd) || true
        return 0
    fi
    printf ''
}

has_all_scripts() {
    local dir="$1"
    local s
    for s in "${REQUIRED_SCRIPTS[@]}"; do
        if [[ ! -s "${dir}/${s}" ]]; then
            return 1
        fi
    done
    return 0
}

download_repo_file() {
    local rel_path="$1"
    local dest_path="$2"
    local url="${REPO_RAW_BASE}/${rel_path}"
    local tmp_file
    tmp_file="$(mktemp)"

    local curl_args=(
        -sS -L
        --connect-timeout 15
        --max-time 30
        -w '%{http_code}'
        -o "$tmp_file"
    )
    if [[ -n "${GH_TOKEN:-}" ]]; then
        curl_args+=(-H "Authorization: token ${GH_TOKEN}")
    fi

    local http_code=""
    http_code="$(curl "${curl_args[@]}" "$url" 2>/dev/null || echo '000')"

    if [[ "$http_code" == "200" && -s "$tmp_file" ]]; then
        sed -i 's/\r$//' "$tmp_file" 2>/dev/null || true
        mv -f "$tmp_file" "$dest_path"
        chmod 755 "$dest_path"
        return 0
    fi

    rm -f "$tmp_file"
    if [[ "$http_code" == "404" || "$http_code" == "401" || "$http_code" == "403" ]]; then
        log_err "拉取失败（HTTP ${http_code}）：${url}"
        cat >&2 <<'EOF'
------------------------------------------------------------------------
  可能原因：GitHub 仓库当前为 Private（私有），或分支/文件路径不可访问。
  解决方法（任选其一）：
    1) 设置 GitHub Personal Access Token（具备仓库 Contents 只读权限）：
       GH_TOKEN="<GH_TOKEN>" bash <(curl -fsSL -H "Authorization: token $GH_TOKEN" \
         https://raw.githubusercontent.com/ExoticSkywing/1key-3xui/main/1key.sh)
    2) 先使用 git clone 拉取到本地再运行：
       git clone git@github.com:ExoticSkywing/1key-3xui.git /opt/1key-3xui
       bash /opt/1key-3xui/1key.sh
    3) 若使用自定义镜像或分支，可通过 --repo-raw-base <URL> 指定地址。
------------------------------------------------------------------------
EOF
    else
        log_err "拉取失败（HTTP ${http_code}）：${url}（请检查网络连接或 GitHub 访问状态）"
    fi
    return 1
}

bootstrap_scripts() {
    local script_dir
    script_dir="$(resolve_script_dir)"

    # 1. Local clone / already side-by-side with ./scripts/
    if [[ -n "$script_dir" ]] && has_all_scripts "${script_dir}/scripts"; then
        SCRIPTS_DIR="${script_dir}/scripts"
        if [[ -f "${script_dir}/1key.sh" ]]; then
            ACTIVE_LAUNCHER_PATH="${script_dir}/1key.sh"
        fi
        return 0
    fi

    # 2. Dry-run fallback: use existing INSTALL_DIR read-only if present, else temp dir
    if [[ "$DRY_RUN" -eq 1 ]]; then
        if has_all_scripts "${INSTALL_DIR}/scripts"; then
            SCRIPTS_DIR="${INSTALL_DIR}/scripts"
            log_dry "使用现有只读脚本目录：${SCRIPTS_DIR}"
            return 0
        fi
        if ! command -v curl >/dev/null 2>&1; then
            log_err "缺少 curl，无法在独立模式下自动拉取下游脚本。"
            exit 1
        fi
        BOOTSTRAP_TMP_DIR="$(mktemp -d)"
        mkdir -p "${BOOTSTRAP_TMP_DIR}/scripts"
        log_dry "预览模式：正在临时拉取脚本至 ${BOOTSTRAP_TMP_DIR}（退出自动清理，不写入 ${INSTALL_DIR}）..."
        local s
        for s in "${REQUIRED_SCRIPTS[@]}"; do
            download_repo_file "scripts/${s}" "${BOOTSTRAP_TMP_DIR}/scripts/${s}"
        done
        SCRIPTS_DIR="${BOOTSTRAP_TMP_DIR}/scripts"
        return 0
    fi

    # 3. Live standalone mode (`curl ... | bash` / `bash <(curl ...)`) -> install/refresh into INSTALL_DIR
    if ! command -v curl >/dev/null 2>&1; then
        if has_all_scripts "${INSTALL_DIR}/scripts"; then
            log_warn "未检测到 curl，回退使用本地已存在的 ${INSTALL_DIR}/scripts。"
            SCRIPTS_DIR="${INSTALL_DIR}/scripts"
            ACTIVE_LAUNCHER_PATH="${INSTALL_DIR}/1key.sh"
            return 0
        fi
        log_err "缺少 curl，无法自动拉取配套脚本，请先执行: apt-get update && apt-get install -y curl"
        exit 1
    fi

    log_info "正在拉取 1key-3xui 配套脚本至 ${INSTALL_DIR}..."
    mkdir -p "${INSTALL_DIR}/scripts"

    local download_ok=1
    if ! download_repo_file "1key.sh" "${INSTALL_DIR}/1key.sh"; then
        download_ok=0
    fi
    if [[ "$download_ok" -eq 1 ]]; then
        local s
        for s in "${REQUIRED_SCRIPTS[@]}"; do
            if ! download_repo_file "scripts/${s}" "${INSTALL_DIR}/scripts/${s}"; then
                download_ok=0
                break
            fi
        done
    fi

    if [[ "$download_ok" -ne 1 ]]; then
        if has_all_scripts "${INSTALL_DIR}/scripts" && [[ -s "${INSTALL_DIR}/1key.sh" ]]; then
            log_warn "远程刷新失败，将回退使用 ${INSTALL_DIR} 中的已有脚本。"
        else
            exit 1
        fi
    else
        log_ok "脚本同步完成：${INSTALL_DIR}"
    fi

    SCRIPTS_DIR="${INSTALL_DIR}/scripts"
    ACTIVE_LAUNCHER_PATH="${INSTALL_DIR}/1key.sh"
}

install_shortcut_if_live() {
    if [[ "$DRY_RUN" -eq 1 ]]; then
        return 0
    fi
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        return 0
    fi
    local target="${ACTIVE_LAUNCHER_PATH:-${INSTALL_DIR}/1key.sh}"
    if [[ ! -f "$target" ]]; then
        return 0
    fi
    mkdir -p "$(dirname "$SHORTCUT_PATH")"
    local escaped_target="${target//\'/\'\\\'\'}"
    cat > "$SHORTCUT_PATH" <<EOF
#!/usr/bin/env bash
exec bash '${escaped_target}' "\$@"
EOF
    chmod 755 "$SHORTCUT_PATH"
}

# --- System & 3x-ui Status Inspection ---
detect_public_ips() {
    if [[ -n "$DETECTED_IPV4" || -n "$DETECTED_IPV6" ]]; then
        return 0
    fi
    if ! command -v curl >/dev/null 2>&1; then
        return 0
    fi

    local ip4="" trace4=""
    ip4="$(curl -4 -fsS --connect-timeout 2 --max-time 3 https://api.ipify.org 2>/dev/null || true)"
    ip4="$(trim_str "$ip4")"
    if ! is_valid_ipv4 "$ip4"; then
        trace4="$(curl -4 -fsS --connect-timeout 2 --max-time 3 https://1.1.1.1/cdn-cgi/trace 2>/dev/null || true)"
        ip4="$(awk -F= '/^ip=/{print $2; exit}' <<<"$trace4")"
        ip4="$(trim_str "$ip4")"
    fi
    if ! is_valid_ipv4 "$ip4"; then
        ip4="$(curl -4 -fsS --connect-timeout 2 --max-time 3 https://ifconfig.me/ip 2>/dev/null || true)"
        ip4="$(trim_str "$ip4")"
    fi
    if is_valid_ipv4 "$ip4"; then
        DETECTED_IPV4="$ip4"
    fi

    local ip6="" trace6=""
    ip6="$(curl -6 -fsS --connect-timeout 2 --max-time 3 https://api64.ipify.org 2>/dev/null || true)"
    ip6="$(trim_str "$ip6")"
    if ! is_valid_ipv6 "$ip6"; then
        trace6="$(curl -6 -fsS --connect-timeout 2 --max-time 3 'https://[2606:4700:4700::1111]/cdn-cgi/trace' 2>/dev/null || true)"
        ip6="$(awk -F= '/^ip=/{print $2; exit}' <<<"$trace6")"
        ip6="$(trim_str "$ip6")"
    fi
    if is_valid_ipv6 "$ip6"; then
        DETECTED_IPV6="$ip6"
    fi
}

detect_xray_info() {
    XRAY_INSTALLED=0
    XRAY_CUR_VER=""
    XRAY_BIN_PATH=""

    local arch_raw xui_arch=""
    arch_raw="$(uname -m 2>/dev/null || echo '')"
    case "$arch_raw" in
        x86_64|amd64) xui_arch="amd64" ;;
        aarch64|arm64) xui_arch="arm64" ;;
    esac

    if [[ -n "$xui_arch" && -x "${XUI_BIN_DIR}/xray-linux-${xui_arch}" ]]; then
        XRAY_BIN_PATH="${XUI_BIN_DIR}/xray-linux-${xui_arch}"
    else
        local cand
        for cand in "${XUI_BIN_DIR}"/xray-linux-*; do
            if [[ -x "$cand" ]]; then
                XRAY_BIN_PATH="$cand"
                break
            fi
        done
    fi

    if [[ -n "$XRAY_BIN_PATH" && -x "$XRAY_BIN_PATH" ]]; then
        XRAY_INSTALLED=1
        XRAY_CUR_VER="$("$XRAY_BIN_PATH" version 2>/dev/null | awk 'NR==1 { print $2 }' || true)"
    fi
}

parse_env_file_value() {
    local file="$1"
    shift
    local key val
    for key in "$@"; do
        val="$(awk -F'=' -v k="$key" '
            /^[[:space:]]*#/ { next }
            {
                lhs=$1
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", lhs)
                sub(/^export[[:space:]]+/, "", lhs)
                if (tolower(lhs) == tolower(k)) {
                    rhs=substr($0, index($0, "=") + 1)
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", rhs)
                    gsub(/^["'\'']|["'\'']$/, "", rhs)
                    print rhs
                    exit
                }
            }
        ' "$file" 2>/dev/null || true)"
        if [[ -n "$val" ]]; then
            printf '%s' "$val"
            return 0
        fi
    done
    return 1
}

detect_panel_info() {
    PANEL_PORT=""
    PANEL_LISTEN=""
    PANEL_BASE_PATH=""
    PANEL_SSL=0

    # 1. Live SQLite settings table (authoritative current values)
    if [[ -r "$XUI_DB" ]]; then
        if find_python3; then
            local py_out=""
            py_out="$("$PYTHON_BIN" - "$XUI_DB" 2>/dev/null <<'PY' || true
import sqlite3, sys
db_path = sys.argv[1]
try:
    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    cur = conn.execute("SELECT key, value FROM settings WHERE key IN ('webPort', 'webListen', 'webBasePath', 'webCertFile', 'webKeyFile')")
    data = {k: (str(v).strip() if v is not None else "") for k, v in cur.fetchall()}
    conn.close()
    print(f"PORT={data.get('webPort', '')}")
    print(f"LISTEN={data.get('webListen', '')}")
    print(f"BASE={data.get('webBasePath', '')}")
    print(f"SSL={1 if (data.get('webCertFile') and data.get('webKeyFile')) else 0}")
except Exception:
    pass
PY
)"
            local line
            while IFS= read -r line; do
                case "$line" in
                    PORT=*)   PANEL_PORT="${line#PORT=}" ;;
                    LISTEN=*) PANEL_LISTEN="${line#LISTEN=}" ;;
                    BASE=*)   PANEL_BASE_PATH="${line#BASE=}" ;;
                    SSL=1)    PANEL_SSL=1 ;;
                esac
            done <<<"$py_out"
        elif command -v sqlite3 >/dev/null 2>&1; then
            PANEL_PORT="$(sqlite3 -readonly "$XUI_DB" "SELECT value FROM settings WHERE key='webPort' LIMIT 1;" 2>/dev/null || true)"
            PANEL_LISTEN="$(sqlite3 -readonly "$XUI_DB" "SELECT value FROM settings WHERE key='webListen' LIMIT 1;" 2>/dev/null || true)"
            PANEL_BASE_PATH="$(sqlite3 -readonly "$XUI_DB" "SELECT value FROM settings WHERE key='webBasePath' LIMIT 1;" 2>/dev/null || true)"
            local web_cert="" web_key=""
            web_cert="$(trim_str "$(sqlite3 -readonly "$XUI_DB" "SELECT value FROM settings WHERE key='webCertFile' LIMIT 1;" 2>/dev/null || true)")"
            web_key="$(trim_str "$(sqlite3 -readonly "$XUI_DB" "SELECT value FROM settings WHERE key='webKeyFile' LIMIT 1;" 2>/dev/null || true)")"
            if [[ -n "$web_cert" && -n "$web_key" ]]; then
                PANEL_SSL=1
            fi
        fi
    fi

    # 2. Fallback to /etc/x-ui/install-result.env
    if [[ -r "$XUI_ENV_FILE" ]]; then
        if [[ -z "$PANEL_PORT" ]]; then
            PANEL_PORT="$(parse_env_file_value "$XUI_ENV_FILE" XUI_PANEL_PORT webPort panel_port port || true)"
        fi
        if [[ -z "$PANEL_LISTEN" ]]; then
            PANEL_LISTEN="$(parse_env_file_value "$XUI_ENV_FILE" XUI_WEB_LISTEN webListen listen_ip listenIP || true)"
        fi
        if [[ -z "$PANEL_BASE_PATH" ]]; then
            PANEL_BASE_PATH="$(parse_env_file_value "$XUI_ENV_FILE" XUI_WEB_BASE_PATH webBasePath base_path web_base_path || true)"
        fi
    fi

    PANEL_PORT="$(trim_str "$PANEL_PORT")"
    PANEL_LISTEN="$(trim_str "$PANEL_LISTEN")"
    PANEL_BASE_PATH="$(trim_str "$PANEL_BASE_PATH")"

    if [[ -n "$PANEL_PORT" ]] && ! is_valid_port "$PANEL_PORT"; then
        PANEL_PORT=""
    fi
}

detect_current_hop_range() {
    local found=""
    if [[ -r "$NFT_PORTHOP" ]]; then
        found="$(grep -Eo 'dport[[:space:]]+[0-9]+-[0-9]+' "$NFT_PORTHOP" 2>/dev/null | head -n 1 | awk '{print $2}' || true)"
    fi
    if [[ -n "$found" ]] && is_valid_hop_range "$found"; then
        printf '%s' "$found"
        return 0
    fi
    printf '%s' "$DEFAULT_HOP_RANGE"
}

detect_existing_node_params() {
    # Sets EXISTING_* globals by inspecting live /etc/x-ui/x-ui.db (read-only)
    EXISTING_FOUND=0
    EXISTING_PREFIX=""
    EXISTING_REALITY_PORT="443"
    EXISTING_HY2_PORT="443"
    EXISTING_REALITY_SNI=""
    EXISTING_HY2_CERT_MODE=""
    EXISTING_HY2_SNI=""
    EXISTING_HY2_OBFS="none"
    EXISTING_HOP_RANGE="$(detect_current_hop_range)"
    EXISTING_BRUTAL_UP="$DEFAULT_BRUTAL_UP"
    EXISTING_BRUTAL_DOWN="$DEFAULT_BRUTAL_DOWN"

    if [[ ! -r "$XUI_DB" ]] || ! find_python3; then
        return 0
    fi

    local py_out=""
    py_out="$("$PYTHON_BIN" - "$XUI_DB" 2>/dev/null <<'PY' || true
import json, os, re, sqlite3, subprocess, sys

def detect_cert_mode(cert_file, sni):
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
                return "selfsigned" if subj == iss else "acme"
        except Exception:
            pass
    if "live/" in cert_file or "acme" in cert_file or "letsencrypt" in cert_file:
        return "acme"
    if sni == "www.bing.com":
        return "selfsigned"
    if cert_file:
        return "selfsigned"
    return ""

db_path = sys.argv[1]
try:
    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    conn.row_factory = sqlite3.Row
    v_row = conn.execute(
        "SELECT port, remark, stream_settings FROM inbounds WHERE protocol = 'vless' ORDER BY CASE WHEN tag = 'in-443-tcp' THEN 0 WHEN port = 443 THEN 1 ELSE 2 END, enable DESC, id LIMIT 1"
    ).fetchone()
    h_row = conn.execute(
        "SELECT port, remark, stream_settings FROM inbounds WHERE protocol = 'hysteria' ORDER BY CASE WHEN tag = 'in-443-udp' THEN 0 WHEN port = 443 THEN 1 ELSE 2 END, enable DESC, id LIMIT 1"
    ).fetchone()
    conn.close()
except Exception:
    sys.exit(0)

if not v_row and not h_row:
    sys.exit(0)

print("FOUND=1")
prefix = ""
if v_row and v_row["remark"]:
    prefix = re.sub(r"-(reality|vless)$", "", v_row["remark"], flags=re.I)
elif h_row and h_row["remark"]:
    prefix = re.sub(r"-(hy2|hysteria2?)$", "", h_row["remark"], flags=re.I)
if prefix:
    print(f"PREFIX={prefix}")

if v_row and v_row["port"]:
    print(f"REALITY_PORT={int(v_row['port'])}")
if h_row and h_row["port"]:
    print(f"HY2_PORT={int(h_row['port'])}")

if v_row and v_row["stream_settings"]:
    try:
        vs = json.loads(v_row["stream_settings"])
        rs = vs.get("realitySettings", {})
        snis = rs.get("serverNames") or []
        sni = snis[0] if snis else (rs.get("target") or "").split(":")[0]
        if sni:
            print(f"REALITY_SNI={sni}")
    except Exception:
        pass

if h_row and h_row["stream_settings"]:
    try:
        hs = json.loads(h_row["stream_settings"])
        ts = hs.get("tlsSettings", {})
        sni = ts.get("serverName") or ""
        if sni:
            print(f"HY2_SNI={sni}")
        certs = ts.get("certificates") or []
        cert_file = certs[0].get("certificateFile", "") if certs else ""
        cert_mode = detect_cert_mode(cert_file, sni)
        if cert_mode:
            print(f"HY2_CERT_MODE={cert_mode}")
        fm = hs.get("finalmask", {})
        udp_masks = fm.get("udp") or []
        for m in udp_masks:
            if isinstance(m, dict) and m.get("type") == "salamander":
                print("HY2_OBFS=salamander")
                break
        qp = fm.get("quicParams", {})
        uh = qp.get("udpHop", {})
        if isinstance(uh, dict) and uh.get("ports"):
            print(f"HOP_RANGE={uh['ports']}")
        br = qp.get("brutalUp", "")
        bd = qp.get("brutalDown", "")
        m_up = re.search(r"(\d+)", str(br))
        m_dn = re.search(r"(\d+)", str(bd))
        if m_up:
            print(f"BRUTAL_UP={m_up.group(1)}")
        if m_dn:
            print(f"BRUTAL_DOWN={m_dn.group(1)}")
    except Exception:
        pass
PY
)"

    local line
    while IFS= read -r line; do
        case "$line" in
            FOUND=1)         EXISTING_FOUND=1 ;;
            PREFIX=*)        EXISTING_PREFIX="${line#PREFIX=}" ;;
            REALITY_PORT=*)  EXISTING_REALITY_PORT="${line#REALITY_PORT=}" ;;
            HY2_PORT=*)      EXISTING_HY2_PORT="${line#HY2_PORT=}" ;;
            REALITY_SNI=*)   EXISTING_REALITY_SNI="${line#REALITY_SNI=}" ;;
            HY2_CERT_MODE=*) EXISTING_HY2_CERT_MODE="${line#HY2_CERT_MODE=}" ;;
            HY2_SNI=*)       EXISTING_HY2_SNI="${line#HY2_SNI=}" ;;
            HY2_OBFS=*)      EXISTING_HY2_OBFS="${line#HY2_OBFS=}" ;;
            HOP_RANGE=*)     EXISTING_HOP_RANGE="${line#HOP_RANGE=}" ;;
            BRUTAL_UP=*)     EXISTING_BRUTAL_UP="${line#BRUTAL_UP=}" ;;
            BRUTAL_DOWN=*)   EXISTING_BRUTAL_DOWN="${line#BRUTAL_DOWN=}" ;;
        esac
    done <<<"$py_out"
}

print_ssh_tunnel_hint() {
    detect_panel_info
    local port="${PANEL_PORT:-<面板端口>}"
    local base="${PANEL_BASE_PATH#/}"
    local ip_hint="${DETECTED_IPV4:-${DETECTED_IPV6:-<VPS_IP>}}"
    local scheme="http"
    if [[ "$PANEL_SSL" -eq 1 ]]; then
        scheme="https"
    fi
    local url_path=""
    if [[ -n "$base" ]]; then
        url_path="/${base%/}/"
    else
        url_path="/"
    fi
    printf '  %bSSH 隧道命令%b : ssh -L %s:127.0.0.1:%s root@%s\n' "$C_CYAN" "$C_RESET" "$port" "$port" "$ip_hint"
    printf '  %b本地访问地址%b : %s://127.0.0.1:%s%s\n' "$C_CYAN" "$C_RESET" "$scheme" "$port" "$url_path"
}

print_banner() {
    detect_xray_info
    detect_panel_info

    local os_pretty="unknown"
    if [[ -r /etc/os-release ]]; then
        os_pretty="$(awk -F= '/^PRETTY_NAME=/{gsub(/^"|"$/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null || echo 'unknown')"
    else
        os_pretty="$(uname -srm 2>/dev/null || echo 'unknown')"
    fi

    local ram_mib="N/A" swap_mib="N/A"
    if [[ -r /proc/meminfo ]]; then
        ram_mib="$(awk '/^MemTotal:/ { printf "%d MiB", int($2 / 1024) }' /proc/meminfo 2>/dev/null || echo 'N/A')"
        swap_mib="$(awk '/^SwapTotal:/ { printf "%d MiB", int($2 / 1024) }' /proc/meminfo 2>/dev/null || echo 'N/A')"
    fi

    local ip4_disp="${DETECTED_IPV4:-未检测到}"
    local ip6_disp="${DETECTED_IPV6:-无}"

    local xui_status="未安装"
    if [[ -x "$XUI_BIN" ]]; then
        local xui_ver svc_state listen_disp
        xui_ver="$("$XUI_BIN" -v 2>/dev/null | head -n 1 || echo 'installed')"
        svc_state="$(systemctl is-active x-ui 2>/dev/null || echo 'unknown')"
        if [[ "$svc_state" == "active" ]]; then
            svc_state="运行中"
        fi
        listen_disp="${PANEL_LISTEN:-0.0.0.0}"
        xui_status="已安装 (${xui_ver}, ${svc_state}, 监听=${listen_disp}${PANEL_PORT:+, 端口=${PANEL_PORT}})"
    fi

    local xray_status="未安装"
    if [[ "$XRAY_INSTALLED" -eq 1 ]]; then
        if [[ "$XRAY_CUR_VER" == "${DEFAULT_XRAY_VERSION#v}" ]]; then
            xray_status="v${XRAY_CUR_VER} (已锁定推荐兼容版)"
        else
            xray_status="v${XRAY_CUR_VER:-unknown}"
        fi
    fi

    printf '\n'
    printf '%b========================================================================%b\n' "$C_CYAN" "$C_RESET"
    printf '%b  1key-3xui  |  3x-ui 满血高隐蔽双协议一键部署 & 运维面板%b\n' "$C_BOLD" "$C_RESET"
    printf '%b  TCP:443 VLESS+Vision+Reality  +  UDP:443 Hysteria2 (PortHop+Brutal)%b\n' "$C_DIM" "$C_RESET"
    if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '%b  [DRY-RUN 只读预览模式：不会修改任何系统配置、防火墙或数据库]%b\n' "$C_YELLOW" "$C_RESET"
    fi
    printf '%b========================================================================%b\n' "$C_CYAN" "$C_RESET"
    printf '  系统环境 : %s\n' "$os_pretty"
    printf '  内存配置 : RAM %s | Swap %s\n' "$ram_mib" "$swap_mib"
    printf '  公网地址 : IPv4=%s | IPv6=%s\n' "$ip4_disp" "$ip6_disp"
    printf '  3x-ui    : %s\n' "$xui_status"
    printf '  Xray-core: %s\n' "$xray_status"
    printf '  脚本目录 : %s\n' "$SCRIPTS_DIR"
    hr_line
}

# --- Shared Interactive Prompt Helpers ---
prompt_allow_ips() {
    # Populates global array PROMPTED_ALLOW_IPS
    PROMPTED_ALLOW_IPS=()
    while true; do
        local raw_ips=""
        tty_read "请输入允许访问面板的 IP 或 CIDR（多个用逗号或空格分隔，如 198.51.100.10,2001:db8::1）: " raw_ips ""
        if [[ "$TTY_EOF" -eq 1 && -z "$raw_ips" ]]; then
            log_warn "输入流结束，已取消白名单输入。"
            return 1
        fi
        if [[ -z "$raw_ips" ]]; then
            log_warn "至少需要输入 1 个允许访问的 IP 或 CIDR。"
            continue
        fi
        local normalized="${raw_ips//,/ }"
        local token valid=1 parsed=()
        for token in $normalized; do
            if is_valid_ip_or_cidr "$token"; then
                parsed+=("$token")
            else
                log_warn "无效的 IP/CIDR：'${token}'，请重新输入。"
                valid=0
                break
            fi
        done
        if [[ "$valid" -eq 1 && "${#parsed[@]}" -gt 0 ]]; then
            PROMPTED_ALLOW_IPS=("${parsed[@]}")
            return 0
        fi
    done
}

prompt_acme_domain() {
    # Populates global PROMPTED_ACME_DOMAIN
    PROMPTED_ACME_DOMAIN=""
    while true; do
        local raw_dom="" dom=""
        tty_read "请输入已解析到本机的子域名（如 hy2.example.com）: " raw_dom ""
        if [[ "$TTY_EOF" -eq 1 && -z "$raw_dom" ]]; then
            log_warn "输入流结束，已取消域名输入。"
            return 1
        fi
        dom="$(normalize_domain_input "$raw_dom")"
        if [[ -z "$dom" ]] || ! is_valid_domain "$dom"; then
            log_warn "域名格式无效，请输入有效的完整域名（如 hy2.example.com）。"
            continue
        fi

        # Non-blocking DNS A-record check when getent is available
        if command -v getent >/dev/null 2>&1 && [[ -n "$DETECTED_IPV4" ]]; then
            local resolved_ips=""
            resolved_ips="$(getent ahostsv4 "$dom" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ' || true)"
            if [[ -z "$resolved_ips" ]]; then
                log_warn "DNS 预检：当前未能解析 ${dom} 的 A 记录（本机 IPv4=${DETECTED_IPV4}）。"
                local cont=""
                tty_read "是否仍继续使用 ${dom}？[y/N]: " cont "n"
                if [[ "${cont,,}" != "y" && "${cont,,}" != "yes" ]]; then
                    continue
                fi
            elif [[ " ${resolved_ips} " != *" ${DETECTED_IPV4} "* ]]; then
                log_warn "DNS 预检：${dom} 当前解析为 [${resolved_ips% }]，与本机 IPv4 (${DETECTED_IPV4}) 不一致！"
                local cont=""
                tty_read "仍要继续使用 ${dom} 申请 ACME 证书吗？[y/N]: " cont "n"
                if [[ "${cont,,}" != "y" && "${cont,,}" != "yes" ]]; then
                    continue
                fi
            else
                log_ok "DNS 预检通过：${dom} -> ${DETECTED_IPV4}"
            fi
        fi

        PROMPTED_ACME_DOMAIN="$dom"
        return 0
    done
}

resolve_panel_port_for_guard() {
    # Populates global RESOLVED_PANEL_PORT
    detect_panel_info
    if [[ -n "$PANEL_PORT" ]]; then
        RESOLVED_PANEL_PORT="$PANEL_PORT"
        return 0
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
        RESOLVED_PANEL_PORT="2053"
        log_dry "未检测到已安装面板端口，预览使用默认示例端口 2053。"
        return 0
    fi
    if [[ "$NON_INTERACTIVE" -eq 1 ]]; then
        RESOLVED_PANEL_PORT="2053"
        log_warn "非交互模式下未能自动读取面板端口，回退使用默认端口 2053。"
        return 0
    fi
    while true; do
        local p=""
        tty_read "未能自动读取 3x-ui 面板端口，请手动输入面板 TCP 端口 [默认: 2053]: " p "2053"
        if is_valid_port "$p"; then
            RESOLVED_PANEL_PORT="$p"
            return 0
        fi
        log_warn "端口无效（需为 1-65535 整数）。"
    done
}

# --- Menu Option 1: Full One-Key Deployment ---
action_full_deploy() {
    local dry_args=()
    if [[ "$DRY_RUN" -eq 1 ]]; then
        dry_args+=(--dry-run)
    fi

    log_step "一键全新部署向导（所有选项直接回车即可采用最佳默认配置）"

    # Prompt 1: Panel access mode
    local panel_mode="1"
    local allow_ips=()
    if [[ "$NON_INTERACTIVE" -eq 0 ]]; then
        printf '\n%b[1/6] 选择 3x-ui 面板访问方式：%b\n' "$C_BOLD" "$C_RESET"
        printf '  1) [推荐 · 最简最安全] 仅本机 127.0.0.1 + SSH 隧道访问（零反代、公网零暴露、脚本结束直接给 ssh -L 命令）\n'
        printf '  2) 仅放行指定 IP（如外部 1Panel/Nginx 反代机或固定办公 IP，nftables 锁死白名单）\n'
        printf '  3) 面板公网直连（公网放行面板端口，强烈建议在 3x-ui 内启用 SSL）\n'
        while true; do
            tty_read "请选择 [默认: 1]: " panel_mode "1"
            case "$panel_mode" in
                1|2|3) break ;;
                *) log_warn "请输入 1、2 或 3。" ;;
            esac
        done
        if [[ "$panel_mode" == "2" ]]; then
            if ! prompt_allow_ips; then
                return 0
            fi
            allow_ips=("${PROMPTED_ALLOW_IPS[@]}")
        elif [[ "$panel_mode" == "3" ]]; then
            log_warn "提示：选择面板公网直连时，强烈建议在 3x-ui 安装向导或面板设置中启用 SSL 与高强度密码。"
        fi
    fi

    # Prompt 2: Xray-core version
    local xray_choice="1"
    local xray_version="$DEFAULT_XRAY_VERSION"
    if [[ "$NON_INTERACTIVE" -eq 0 ]]; then
        printf '\n%b[2/6] 选择 Xray-core 版本：%b\n' "$C_BOLD" "$C_RESET"
        printf '  1) [推荐] 锁定 %s（Clash Verge / Mihomo 100%% 兼容，避开 >=26.7.11 Reality 断连坑）\n' "$DEFAULT_XRAY_VERSION"
        printf '  2) 保留 3x-ui 默认最新版（--xray-version keep）\n'
        printf '  3) 手动指定版本号（如 %s）\n' "$DEFAULT_XRAY_VERSION"
        while true; do
            tty_read "请选择 [默认: 1]: " xray_choice "1"
            case "$xray_choice" in
                1)
                    xray_version="$DEFAULT_XRAY_VERSION"
                    break
                    ;;
                2)
                    xray_version="keep"
                    break
                    ;;
                3)
                    local custom_ver="" norm_ver=""
                    while true; do
                        tty_read "请输入目标 Xray-core 版本号 [默认: ${DEFAULT_XRAY_VERSION}]: " custom_ver "$DEFAULT_XRAY_VERSION"
                        if norm_ver="$(normalize_xray_version "$custom_ver")"; then
                            xray_version="$norm_ver"
                            break
                        fi
                        log_warn "版本号格式无效，请输入类似 v26.6.27 的语义化版本。"
                    done
                    break
                    ;;
                *) log_warn "请输入 1、2 或 3。" ;;
            esac
        done
    fi

    # Prompt 3: Remark prefix
    local def_prefix
    def_prefix="$(default_remark_prefix)"
    local remark_prefix="$def_prefix"
    if [[ "$NON_INTERACTIVE" -eq 0 ]]; then
        printf '\n%b[3/6] 设置节点备注前缀（将生成 <前缀>-reality 与 <前缀>-hy2）：%b\n' "$C_BOLD" "$C_RESET"
        while true; do
            local raw_prefix="" clean_prefix=""
            tty_read "请输入节点备注前缀（如 jp-tokyo / us-la）[默认: ${def_prefix}]: " raw_prefix "$def_prefix"
            clean_prefix="$(sanitize_remark_prefix "$raw_prefix")"
            if [[ -n "$clean_prefix" ]]; then
                remark_prefix="$clean_prefix"
                break
            fi
            log_warn "备注前缀只能包含字母、数字、点、下划线或连字符，请重新输入。"
        done
    fi

    # Auto-detect port 443 conflicts (e.g. 1Panel OpenResty/Nginx web servers)
    local reality_port="443"
    local hy2_port="443"
    local tcp443_owner="" udp443_owner=""
    tcp443_owner="$(detect_port_conflict tcp 443)"
    udp443_owner="$(detect_port_conflict udp 443)"

    if [[ -n "$tcp443_owner" ]]; then
        local def_rport
        def_rport="$(pick_free_port tcp 8443 2443 4443 9443 10443)"
        log_warn "检测到 TCP :443 已被 '${tcp443_owner}' 占用（如 1Panel/Nginx/Caddy 建站服务）。"
        log_info "为避免与现有网站冲突，Reality 将改用独立端口（默认建议 ${def_rport}）。"
        if [[ "$NON_INTERACTIVE" -eq 1 ]]; then
            reality_port="$def_rport"
        else
            while true; do
                local raw_rp="" owner_rp=""
                tty_read "请输入 Reality (TCP) 监听端口 [默认: ${def_rport}]: " raw_rp "$def_rport"
                if ! is_valid_port "$raw_rp"; then
                    log_warn "端口无效，请输入 1-65535 的整数。"
                    continue
                fi
                owner_rp="$(detect_port_conflict tcp "$raw_rp")"
                if [[ -n "$owner_rp" ]]; then
                    log_warn "TCP :${raw_rp} 已被 '${owner_rp}' 占用，请换一个空闲端口。"
                    continue
                fi
                reality_port="$raw_rp"
                break
            done
        fi
    fi

    if [[ -n "$udp443_owner" ]]; then
        local def_hport
        def_hport="$(pick_free_port udp 8443 2443 4443 9443 10443)"
        log_warn "检测到 UDP :443 已被 '${udp443_owner}' 占用（如 OpenResty/Caddy HTTP/3 QUIC）。"
        log_info "为避免冲突，Hysteria2 主端口将改用独立端口（默认建议 ${def_hport}，端口跳跃将自动转发到该端口）。"
        if [[ "$NON_INTERACTIVE" -eq 1 ]]; then
            hy2_port="$def_hport"
        else
            while true; do
                local raw_hp="" owner_hp=""
                tty_read "请输入 Hysteria2 (UDP) 监听端口 [默认: ${def_hport}]: " raw_hp "$def_hport"
                if ! is_valid_port "$raw_hp"; then
                    log_warn "端口无效，请输入 1-65535 的整数。"
                    continue
                fi
                owner_hp="$(detect_port_conflict udp "$raw_hp")"
                if [[ -n "$owner_hp" ]]; then
                    log_warn "UDP :${raw_hp} 已被 '${owner_hp}' 占用，请换一个空闲端口。"
                    continue
                fi
                hy2_port="$raw_hp"
                break
            done
        fi
    fi

    # Prompt 4: Reality SNI
    local sni_choice="1"
    local reality_sni="auto"
    if [[ "$NON_INTERACTIVE" -eq 0 ]]; then
        printf '\n%b[4/6] 选择 Reality 伪装 SNI（TCP:%s）：%b\n' "$C_BOLD" "$reality_port" "$C_RESET"
        printf '  1) [推荐 · 隐蔽性最高] 自动测速优选当前机房最低延迟 TLS 1.3 + H2 大站（--reality-sni auto）\n'
        printf '  2) 手动指定 SNI（如 www.icloud.com / www.microsoft.com）\n'
        while true; do
            tty_read "请选择 [默认: 1]: " sni_choice "1"
            case "$sni_choice" in
                1)
                    reality_sni="auto"
                    break
                    ;;
                2)
                    local raw_sni="" clean_sni=""
                    while true; do
                        tty_read "请输入 Reality 伪装域名 [默认: www.icloud.com]: " raw_sni "www.icloud.com"
                        clean_sni="$(normalize_domain_input "$raw_sni")"
                        if is_valid_domain "$clean_sni"; then
                            reality_sni="$clean_sni"
                            break
                        fi
                        log_warn "域名格式无效，请输入如 www.icloud.com。"
                    done
                    break
                    ;;
                *) log_warn "请输入 1 或 2。" ;;
            esac
        done
    fi

    # Prompt 5: Hysteria2 certificate mode
    local cert_choice="1"
    local hy2_cert_mode="selfsigned"
    local hy2_domain=""
    local hy2_sni="$DEFAULT_SELF_SNI"
    local reject_unknown_sni=0
    if [[ "$NON_INTERACTIVE" -eq 0 ]]; then
        printf '\n%b[5/6] 选择 Hysteria2 证书模式（UDP:%s）：%b\n' "$C_BOLD" "$hy2_port" "$C_RESET"
        printf '  1) 极速自签证书（零域名即开即用，默认伪装 %s；客户端/subhub 需带 insecure=1）\n' "$DEFAULT_SELF_SNI"
        printf '  2) [隐蔽性最高 · 免 insecure=1] 自有子域名 Let'\''s Encrypt 自动续期证书（需提前把子域名 A 记录指向本机 IP 且 80 端口空闲；默认同时开启 --reject-unknown-sni）\n'
        while true; do
            tty_read "请选择 [默认: 1]: " cert_choice "1"
            case "$cert_choice" in
                1)
                    hy2_cert_mode="selfsigned"
                    hy2_domain=""
                    hy2_sni="$DEFAULT_SELF_SNI"
                    reject_unknown_sni=0
                    break
                    ;;
                2)
                    hy2_cert_mode="acme"
                    if ! prompt_acme_domain; then
                        return 0
                    fi
                    hy2_domain="$PROMPTED_ACME_DOMAIN"
                    hy2_sni="$hy2_domain"
                    reject_unknown_sni=1
                    break
                    ;;
                *) log_warn "请输入 1 或 2。" ;;
            esac
        done
    fi

    # Prompt 6: Hysteria2 QoS & obfuscation parameters
    local hop_range="$DEFAULT_HOP_RANGE"
    local brutal_up="$DEFAULT_BRUTAL_UP"
    local brutal_down="$DEFAULT_BRUTAL_DOWN"
    local client_up="$DEFAULT_CLIENT_UP"
    local client_down="$DEFAULT_CLIENT_DOWN"
    local hy2_obfs="none"
    if [[ "$NON_INTERACTIVE" -eq 0 ]]; then
        printf '\n%b[6/6] Hysteria2 抗 QoS 与深度伪装参数：%b\n' "$C_BOLD" "$C_RESET"
        printf '  默认：端口跳跃 %s | 服务端 Brutal %s/%s Mbps | 客户端建议 %s/%s Mbps | Salamander 混淆 关闭（最大客户端兼容）\n' \
            "$hop_range" "$brutal_up" "$brutal_down" "$client_up" "$client_down"
        local custom_opt=""
        tty_read "直接回车使用全部推荐默认参数，或输入 c 自定义 [默认: 回车]: " custom_opt ""
        if [[ "${custom_opt,,}" == "c" ]]; then
            while true; do
                local v=""
                tty_read "  UDP 端口跳跃范围（格式 START-END，不可包含 ${hy2_port}）[默认: ${hop_range}]: " v "$hop_range"
                if is_valid_hop_range "$v" "$hy2_port"; then
                    hop_range="$v"
                    break
                fi
                log_warn "端口跳跃范围无效（需满足 1 <= START < END <= 65535 且不含 ${hy2_port}）。"
            done

            local obfs_ans=""
            tty_read "  是否开启 Salamander 混淆（对抗 UDP 特征识别，需客户端支持）[y/N]: " obfs_ans "n"
            if [[ "${obfs_ans,,}" == "y" || "${obfs_ans,,}" == "yes" ]]; then
                hy2_obfs="salamander"
            else
                hy2_obfs="none"
            fi

            while true; do
                local v=""
                tty_read "  服务端 Brutal 上行上限 Mbps [默认: ${brutal_up}]: " v "$brutal_up"
                if is_valid_positive_int "$v"; then brutal_up="$v"; break; fi
                log_warn "请输入正整数（1-100000）。"
            done
            while true; do
                local v=""
                tty_read "  服务端 Brutal 下行上限 Mbps [默认: ${brutal_down}]: " v "$brutal_down"
                if is_valid_positive_int "$v"; then brutal_down="$v"; break; fi
                log_warn "请输入正整数（1-100000）。"
            done
            while true; do
                local v=""
                tty_read "  客户端建议上行 Mbps（写入链接/YAML）[默认: ${client_up}]: " v "$client_up"
                if is_valid_positive_int "$v"; then client_up="$v"; break; fi
                log_warn "请输入正整数（1-100000）。"
            done
            while true; do
                local v=""
                tty_read "  客户端建议下行 Mbps（写入链接/YAML）[默认: ${client_down}]: " v "$client_down"
                if is_valid_positive_int "$v"; then client_down="$v"; break; fi
                log_warn "请输入正整数（1-100000）。"
            done
        fi
    fi

    # Determine --host for 04-provision-dual-nodes.sh
    local node_host=""
    if [[ "$hy2_cert_mode" == "acme" && -n "$hy2_domain" ]]; then
        node_host="$hy2_domain"
    elif [[ -n "$DETECTED_IPV4" ]]; then
        node_host="$DETECTED_IPV4"
    elif [[ -n "$DETECTED_IPV6" ]]; then
        node_host="$DETECTED_IPV6"
    elif [[ "$DRY_RUN" -eq 1 || "$NON_INTERACTIVE" -eq 1 ]]; then
        node_host="$DRY_RUN_PLACEHOLDER_HOST"
        log_dry "未检测到公网 IP，使用文档示例地址 ${node_host} 生成预览。"
    else
        while true; do
            tty_read "未能自动探测公网 IP，请手动输入 VPS 公网 IP 或域名: " node_host ""
            if [[ "$TTY_EOF" -eq 1 && -z "$node_host" ]]; then
                log_warn "输入流结束，已取消部署。"
                return 0
            fi
            if [[ -n "$node_host" ]]; then
                break
            fi
            log_warn "节点连接地址不能为空。"
        done
    fi

    # 5-line Confirmation Summary
    local panel_desc=""
    case "$panel_mode" in
        1) panel_desc="仅本机 127.0.0.1 + SSH 隧道（零公网暴露）" ;;
        2) panel_desc="指定 IP 白名单（${allow_ips[*]}）" ;;
        3) panel_desc="面板公网直连（0.0.0.0，无 IP 白名单限制）" ;;
    esac
    local xray_desc=""
    if [[ "$xray_version" == "keep" ]]; then
        xray_desc="保留 3x-ui 默认最新版 (keep)"
    else
        xray_desc="锁定 ${xray_version}"
    fi
    local sni_desc="$reality_sni"
    if [[ "$reality_sni" == "auto" ]]; then
        sni_desc="auto（自动测速优选最低延迟 TLS 1.3 + H2）"
    fi
    local cert_desc=""
    if [[ "$hy2_cert_mode" == "acme" ]]; then
        cert_desc="Let's Encrypt 自动续期 (${hy2_domain}, rejectUnknownSni=ON)"
    else
        cert_desc="极速自签证书 (SNI=${hy2_sni}, 客户端带 insecure=1)"
    fi

    printf '\n%b====================== 部署配置确认摘要 ======================%b\n' "$C_BOLD" "$C_RESET"
    printf '  1) 面板访问   : %s\n' "$panel_desc"
    printf '  2) Xray 版本  : %s\n' "$xray_desc"
    printf '  3) 节点与端口 : 前缀=%s | Host=%s | Reality=TCP:%s (%s) | Hy2=UDP:%s\n' "$remark_prefix" "$node_host" "$reality_port" "$sni_desc" "$hy2_port"
    printf '  4) Hy2 证书   : %s\n' "$cert_desc"
    printf '  5) Hy2 调优   : 跳跃=%s | Brutal=%s/%s (客户端 %s/%s) Mbps | 混淆=%s\n' \
        "$hop_range" "$brutal_up" "$brutal_down" "$client_up" "$client_down" "$hy2_obfs"
    printf '%b==============================================================%b\n' "$C_BOLD" "$C_RESET"

    if [[ "$NON_INTERACTIVE" -eq 0 ]]; then
        local confirm=""
        tty_read "确认按以上配置开始执行？[Y/n]: " confirm "Y"
        if [[ "${confirm,,}" != "y" && "${confirm,,}" != "yes" ]]; then
            log_info "已取消本次部署。"
            return 0
        fi
    fi

    # --- Step 1/5: Kernel & Network Tuning ---
    log_step "[1/5] 系统内核与网络调优（BBR + FQ + QUIC 缓冲区 + Swap）"
    if ! bash "${SCRIPTS_DIR}/01-sys-tune.sh" ${dry_args[@]+"${dry_args[@]}"}; then
        log_err "步骤 1（01-sys-tune.sh）执行失败，已中止后续部署。"
        return 1
    fi

    # --- Step 2/5: Install 3x-ui + Configure ListenIP + Pin Xray ---
    log_step "[2/5] 安装 3x-ui 面板并配置监听地址与 Xray-core 版本"
    local step2_args=(--xray-version "$xray_version")
    if [[ "$panel_mode" == "1" ]]; then
        step2_args+=(--listen-localhost)
    else
        step2_args+=(--listen-all)
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
        step2_args+=(--dry-run)
    fi
    if ! run_script_with_tty "${SCRIPTS_DIR}/03-install-3xui-xray.sh" "${step2_args[@]}"; then
        log_err "步骤 2（03-install-3xui-xray.sh）执行失败，已中止后续部署。"
        return 1
    fi

    # --- Step 3/5: nftables Port Hopping & Panel Guard ---
    log_step "[3/5] 配置 nftables 双栈端口跳跃与面板访问策略"
    detect_panel_info
    local step3_args=(--hop-range "$hop_range" --hy2-port "$hy2_port")
    local detected_panel_port="$PANEL_PORT"
    if [[ "$panel_mode" == "2" ]]; then
        resolve_panel_port_for_guard
        detected_panel_port="$RESOLVED_PANEL_PORT"
        step3_args+=(--panel-port "$detected_panel_port")
        local ip_item
        for ip_item in "${allow_ips[@]}"; do
            step3_args+=(--allow-ip "$ip_item")
        done
    else
        step3_args+=(--remove-panel-guard)
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
        step3_args+=(--dry-run)
    fi
    if ! bash "${SCRIPTS_DIR}/02-nftables-setup.sh" "${step3_args[@]}"; then
        log_err "步骤 3（02-nftables-setup.sh）执行失败，已中止后续部署。"
        return 1
    fi

    # --- Step 4/5: Provision Dual-Protocol 443 Nodes ---
    log_step "[4/5] 写入双协议节点（Reality + Hysteria2）并生成分享链接"
    local step4_args=(
        --host "$node_host"
        --remark-prefix "$remark_prefix"
        --reality-port "$reality_port"
        --hy2-port "$hy2_port"
        --reality-sni "$reality_sni"
        --hy2-cert-mode "$hy2_cert_mode"
        --hy2-sni "$hy2_sni"
        --hy2-obfs "$hy2_obfs"
        --hop-range "$hop_range"
        --brutal-up "$brutal_up"
        --brutal-down "$brutal_down"
        --client-up "$client_up"
        --client-down "$client_down"
        --summary-file "$SUMMARY_FILE"
    )
    if [[ "$hy2_cert_mode" == "acme" ]]; then
        step4_args+=(--hy2-domain "$hy2_domain")
    fi
    if [[ "$reject_unknown_sni" -eq 1 ]]; then
        step4_args+=(--reject-unknown-sni)
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
        step4_args+=(--dry-run)
    fi
    if ! bash "${SCRIPTS_DIR}/04-provision-dual-nodes.sh" "${step4_args[@]}"; then
        log_err "步骤 4（04-provision-dual-nodes.sh）执行失败，已中止后续部署。"
        return 1
    fi

    # --- Step 5/5: Quick Sanity Verification ---
    log_step "[5/5] 服务端快速体检（跳过外网测速）"
    local step5_args=(--skip-speedtest)
    if [[ -n "$detected_panel_port" ]]; then
        step5_args+=(--panel-port "$detected_panel_port")
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dry "预览模式跳过实机体检（实机执行命令: bash ${SCRIPTS_DIR}/05-verify-vps.sh ${step5_args[*]}）。"
    else
        if ! bash "${SCRIPTS_DIR}/05-verify-vps.sh" "${step5_args[@]}"; then
            log_warn "快速体检存在部分告警或失败项，请结合上方 [FAIL]/[WARN] 日志核查。"
        fi
    fi

    # --- Post-Deploy Summary Reminder ---
    printf '\n%b========================================================================%b\n' "$C_GREEN" "$C_RESET"
    if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '%b  [DRY-RUN] 一键部署全流程预览完成，未对系统做任何修改！%b\n' "$C_YELLOW" "$C_RESET"
    else
        printf '%b  一键全新部署全部完成！%b\n' "$C_GREEN" "$C_RESET"
        if [[ "$panel_mode" == "1" ]]; then
            printf '\n  需要进入 3x-ui 面板时，在本地电脑终端运行：\n'
            print_ssh_tunnel_hint
        fi
        printf '  查看面板初始账号密码：cat /etc/x-ui/install-result.env\n'
        printf '\n  完整节点链接、SSH 隧道与 Clash 配置已保存至：%s (chmod 600)\n' "$SUMMARY_FILE"
        printf '  后续在 SSH 中随时输入 %b1key-3xui%b 即可重新打开本管理菜单。\n' "$C_BOLD" "$C_RESET"
    fi
    printf '%b========================================================================%b\n' "$C_GREEN" "$C_RESET"
    return 0
}

# --- Menu Option 2: Show Deployed Links & SSH Tunnel Command ---
action_show_links() {
    log_step "查看已部署的节点链接 & 面板 SSH 隧道登录命令"
    if [[ ! -r "$XUI_DB" ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dry "当前主机未检测到 ${XUI_DB}（实机部署后将调用: 04-provision-dual-nodes.sh --show-links）。"
        else
            log_warn "未检测到 ${XUI_DB}，请先运行菜单项 1 完成部署。"
        fi
        return 0
    fi

    if ! bash "${SCRIPTS_DIR}/04-provision-dual-nodes.sh" --show-links; then
        log_err "读取节点链接失败。"
        return 1
    fi

    if [[ -f "$SUMMARY_FILE" ]]; then
        log_info "本地汇总文件位置：${SUMMARY_FILE}（可用 cat ${SUMMARY_FILE} 查看）"
    fi
    return 0
}

# --- Menu Option 3: Full VPS Verification ---
action_verify_vps() {
    log_step "运行服务端全套体检（BBR / qdisc / nftables / Xray / 带宽）"
    local args=()
    detect_panel_info
    if [[ -n "$PANEL_PORT" ]]; then
        args+=(--panel-port "$PANEL_PORT")
    fi

    local run_speed="Y"
    tty_read "是否同时执行外网带宽测速（Vultr Tokyo + Cloudflare，约 15 秒）？[Y/n]: " run_speed "Y"
    if [[ "${run_speed,,}" == "n" || "${run_speed,,}" == "no" ]]; then
        args+=(--skip-speedtest)
    fi

    if ! bash "${SCRIPTS_DIR}/05-verify-vps.sh" ${args[@]+"${args[@]}"}; then
        log_warn "体检完成，但存在部分 [FAIL] 项，请查看上方详情。"
    fi
    return 0
}

# --- Menu Option 4: Switch / Upgrade Hysteria2 Certificate ---
action_switch_hy2_cert() {
    log_step "升级 / 切换 Hysteria2 证书（自签 ↔ Let's Encrypt 域名证书）"

    if [[ "$DRY_RUN" -eq 0 && ! -r "$XUI_DB" ]]; then
        log_warn "未检测到 ${XUI_DB}，请先执行菜单项 1 完成初始化部署。"
        return 0
    fi

    detect_existing_node_params
    if [[ "$EXISTING_FOUND" -eq 1 ]]; then
        log_info "当前节点配置：前缀=${EXISTING_PREFIX:-vps} | Reality SNI=${EXISTING_REALITY_SNI:-auto} | Hy2 证书=${EXISTING_HY2_CERT_MODE:-unknown} (SNI=${EXISTING_HY2_SNI:-unknown}) | 跳跃=${EXISTING_HOP_RANGE} | 混淆=${EXISTING_HY2_OBFS}"
    fi

    printf '\n请选择目标 Hysteria2 证书模式：\n'
    printf '  1) [推荐 · 免 insecure=1] 升级/切换为 Let'\''s Encrypt 自动续期域名证书（需子域名 A 记录指向本机且 80 端口空闲）\n'
    printf '  2) 切换/重建为极速自签证书（零域名，默认伪装 %s，客户端需带 insecure=1）\n' "$DEFAULT_SELF_SNI"
    local mode_choice=""
    while true; do
        tty_read "请选择 [默认: 1]: " mode_choice "1"
        case "$mode_choice" in
            1|2) break ;;
            *) log_warn "请输入 1 或 2。" ;;
        esac
    done

    local hy2_cert_mode="acme"
    local hy2_domain=""
    local hy2_sni=""
    local reject_unknown_sni=0
    local node_host=""

    if [[ "$mode_choice" == "1" ]]; then
        hy2_cert_mode="acme"
        if ! prompt_acme_domain; then
            return 0
        fi
        hy2_domain="$PROMPTED_ACME_DOMAIN"
        hy2_sni="$hy2_domain"
        node_host="$hy2_domain"
        local rej_ans=""
        tty_read "是否开启 --reject-unknown-sni（推荐，拒绝未知 SNI 主动探测）？[Y/n]: " rej_ans "Y"
        if [[ "${rej_ans,,}" != "n" && "${rej_ans,,}" != "no" ]]; then
            reject_unknown_sni=1
        fi
    else
        hy2_cert_mode="selfsigned"
        local def_sni="${DEFAULT_SELF_SNI}"
        while true; do
            local raw_sni="" clean_sni=""
            tty_read "请输入自签证书伪装 SNI [默认: ${def_sni}]: " raw_sni "$def_sni"
            clean_sni="$(normalize_domain_input "$raw_sni")"
            if is_valid_domain "$clean_sni"; then
                hy2_sni="$clean_sni"
                break
            fi
            log_warn "SNI 域名格式无效，请重新输入。"
        done
        if [[ -n "$DETECTED_IPV4" ]]; then
            node_host="$DETECTED_IPV4"
        elif [[ -n "$DETECTED_IPV6" ]]; then
            node_host="$DETECTED_IPV6"
        elif [[ "$DRY_RUN" -eq 1 ]]; then
            node_host="$DRY_RUN_PLACEHOLDER_HOST"
        else
            while true; do
                tty_read "未能自动探测公网 IP，请输入节点连接 IP 或域名: " node_host ""
                if [[ "$TTY_EOF" -eq 1 && -z "$node_host" ]]; then
                    log_warn "输入流结束，已取消操作。"
                    return 0
                fi
                [[ -n "$node_host" ]] && break
            done
        fi
    fi

    local prefix="${EXISTING_PREFIX:-$(default_remark_prefix)}"
    local reality_port="${EXISTING_REALITY_PORT:-443}"
    local hy2_port="${EXISTING_HY2_PORT:-443}"
    local reality_sni="${EXISTING_REALITY_SNI:-auto}"
    local hop_range="${EXISTING_HOP_RANGE:-$DEFAULT_HOP_RANGE}"
    local hy2_obfs="${EXISTING_HY2_OBFS:-none}"
    local brutal_up="${EXISTING_BRUTAL_UP:-$DEFAULT_BRUTAL_UP}"
    local brutal_down="${EXISTING_BRUTAL_DOWN:-$DEFAULT_BRUTAL_DOWN}"

    local args=(
        --host "$node_host"
        --remark-prefix "$prefix"
        --reality-port "$reality_port"
        --hy2-port "$hy2_port"
        --reality-sni "$reality_sni"
        --hy2-cert-mode "$hy2_cert_mode"
        --hy2-sni "$hy2_sni"
        --hy2-obfs "$hy2_obfs"
        --hop-range "$hop_range"
        --brutal-up "$brutal_up"
        --brutal-down "$brutal_down"
        --client-up "$DEFAULT_CLIENT_UP"
        --client-down "$DEFAULT_CLIENT_DOWN"
        --summary-file "$SUMMARY_FILE"
    )
    if [[ "$hy2_cert_mode" == "acme" ]]; then
        args+=(--hy2-domain "$hy2_domain")
    fi
    if [[ "$reject_unknown_sni" -eq 1 ]]; then
        args+=(--reject-unknown-sni)
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
        args+=(--dry-run)
    fi

    log_info "正在幂等更新 Hysteria2 证书与节点配置（已保留原有 Reality SNI、前缀、端口跳跃与混淆设置）..."
    if ! bash "${SCRIPTS_DIR}/04-provision-dual-nodes.sh" "${args[@]}"; then
        log_err "Hysteria2 证书切换失败。"
        return 1
    fi
    log_ok "Hysteria2 证书配置已更新。"
    return 0
}

# --- Menu Option 5: Switch / Pin Xray-core Version ---
action_switch_xray_version() {
    log_step "切换 / 锁定 Xray-core 版本（默认 ${DEFAULT_XRAY_VERSION}）"
    detect_xray_info
    log_info "当前 Xray-core 版本：${XRAY_CUR_VER:+v${XRAY_CUR_VER}}${XRAY_CUR_VER:-未安装}"

    printf '\n请选择目标操作：\n'
    printf '  1) [推荐] 锁定 %s（Clash Verge / Mihomo 100%% 兼容）\n' "$DEFAULT_XRAY_VERSION"
    printf '  2) 手动指定版本号（如 %s）\n' "$DEFAULT_XRAY_VERSION"
    printf '  3) 保留当前版本不替换（--xray-version keep）\n'
    local choice="" target_ver="$DEFAULT_XRAY_VERSION"
    while true; do
        tty_read "请选择 [默认: 1]: " choice "1"
        case "$choice" in
            1)
                target_ver="$DEFAULT_XRAY_VERSION"
                break
                ;;
            2)
                local raw_ver="" norm_ver=""
                while true; do
                    tty_read "请输入目标 Xray-core 版本号（或 keep）[默认: ${DEFAULT_XRAY_VERSION}]: " raw_ver "$DEFAULT_XRAY_VERSION"
                    if norm_ver="$(normalize_xray_version "$raw_ver")"; then
                        target_ver="$norm_ver"
                        break
                    fi
                    log_warn "版本号格式无效，请输入类似 v26.6.27 的语义化版本或 keep。"
                done
                break
                ;;
            3)
                target_ver="keep"
                break
                ;;
            *) log_warn "请输入 1、2 或 3。" ;;
        esac
    done

    local args=(--skip-xui-install --xray-version "$target_ver")
    if [[ "$DRY_RUN" -eq 1 ]]; then
        args+=(--dry-run)
    fi
    if ! bash "${SCRIPTS_DIR}/03-install-3xui-xray.sh" "${args[@]}"; then
        log_err "Xray-core 版本切换失败。"
        return 1
    fi
    log_ok "Xray-core 版本操作完成。"
    return 0
}

# --- Menu Option 6: Adjust 3x-ui Panel Access Mode ---
action_adjust_panel_access() {
    log_step "调整 3x-ui 面板访问方式（SSH 隧道 / 指定 IP 白名单 / 面板公网直连）"
    detect_panel_info
    local cur_hop
    cur_hop="$(detect_current_hop_range)"
    local guard_state="未启用"
    if [[ -f "$NFT_GUARD" ]]; then
        guard_state="已启用 (${NFT_GUARD})"
    fi
    log_info "当前状态：listenIP=${PANEL_LISTEN:-0.0.0.0} | 面板端口=${PANEL_PORT:-未检测到} | nftables 白名单=${guard_state} | 端口跳跃=${cur_hop}"

    printf '\n请选择新的面板访问方式：\n'
    printf '  1) [推荐 · 最简最安全] 仅本机 127.0.0.1 + SSH 隧道访问（自动移除 nftables 面板白名单规则）\n'
    printf '  2) 仅放行指定 IP（监听 0.0.0.0 + nftables 白名单锁死面板端口）\n'
    printf '  3) 面板公网直连（监听 0.0.0.0 + 移除 nftables 面板限制，强烈建议已启用 SSL）\n'
    local choice=""
    while true; do
        tty_read "请选择 [默认: 1]: " choice "1"
        case "$choice" in
            1|2|3) break ;;
            *) log_warn "请输入 1、2 或 3。" ;;
        esac
    done

    local allow_ips=()
    local panel_port=""
    if [[ "$choice" == "2" ]]; then
        if ! prompt_allow_ips; then
            return 0
        fi
        allow_ips=("${PROMPTED_ALLOW_IPS[@]}")
        resolve_panel_port_for_guard
        panel_port="$RESOLVED_PANEL_PORT"
    elif [[ "$choice" == "3" ]]; then
        local ack=""
        tty_read "公网直连将放行面板端口至全网，确认已在面板设置强密码或 SSL？[y/N]: " ack "n"
        if [[ "${ack,,}" != "y" && "${ack,,}" != "yes" ]]; then
            log_info "已取消更改。"
            return 0
        fi
    fi

    detect_existing_node_params
    local step_xui_args=(--skip-xui-install --xray-version keep)
    local step_nft_args=(--hop-range "$cur_hop" --hy2-port "${EXISTING_HY2_PORT:-443}")

    case "$choice" in
        1)
            step_xui_args+=(--listen-localhost)
            step_nft_args+=(--remove-panel-guard)
            ;;
        2)
            step_xui_args+=(--listen-all)
            step_nft_args+=(--panel-port "$panel_port")
            local ip_item
            for ip_item in "${allow_ips[@]}"; do
                step_nft_args+=(--allow-ip "$ip_item")
            done
            ;;
        3)
            step_xui_args+=(--listen-all)
            step_nft_args+=(--remove-panel-guard)
            ;;
    esac

    if [[ "$DRY_RUN" -eq 1 ]]; then
        step_xui_args+=(--dry-run)
        step_nft_args+=(--dry-run)
    fi

    if ! bash "${SCRIPTS_DIR}/03-install-3xui-xray.sh" "${step_xui_args[@]}"; then
        log_err "更新 3x-ui 监听配置失败。"
        return 1
    fi
    if ! bash "${SCRIPTS_DIR}/02-nftables-setup.sh" "${step_nft_args[@]}"; then
        log_err "更新 nftables 面板访问规则失败。"
        return 1
    fi

    log_ok "3x-ui 面板访问方式已更新。"
    if [[ "$choice" == "1" && "$DRY_RUN" -eq 0 ]]; then
        printf '\n后续可通过以下 SSH 隧道打开面板：\n'
        print_ssh_tunnel_hint
    fi
    return 0
}

# --- Main Interactive Menu Loop ---
main_menu_loop() {
    while true; do
        print_banner
        printf '  1) 一键全新部署（系统调优 → 3x-ui + Xray 锁版 → 端口跳跃 → Reality + Hy2 双协议 → 体检输出链接）【推荐】\n'
        printf '  2) 查看已部署的节点链接 & 面板 SSH 隧道登录命令\n'
        printf '  3) 运行服务端全套体检（BBR/qdisc/nftables/Xray/带宽）\n'
        printf '  4) 升级/切换 Hysteria2 证书（自签 ↔ Let'\''s Encrypt 域名证书）\n'
        printf '  5) 切换/锁定 Xray-core 版本（默认 %s）\n' "$DEFAULT_XRAY_VERSION"
        printf '  6) 调整 3x-ui 面板访问方式（SSH 隧道 / 指定 IP 白名单 / 面板公网直连）\n'
        printf '  0) 退出\n'
        hr_line

        local menu_choice=""
        tty_read "请输入功能编号 [0-6]: " menu_choice ""

        case "$menu_choice" in
            1)
                action_full_deploy || true
                tty_pause
                ;;
            2)
                action_show_links || true
                tty_pause
                ;;
            3)
                action_verify_vps || true
                tty_pause
                ;;
            4)
                action_switch_hy2_cert || true
                tty_pause
                ;;
            5)
                action_switch_xray_version || true
                tty_pause
                ;;
            6)
                action_adjust_panel_access || true
                tty_pause
                ;;
            0|q|Q)
                log_info "已退出 1key-3xui。"
                break
                ;;
            "")
                # EOF on stdin -> exit cleanly instead of busy looping
                if [[ "$TTY_EOF" -eq 1 || "$TTY_INPUT_AVAILABLE" -eq 0 ]]; then
                    log_info "输入流已结束，退出菜单。"
                    break
                fi
                ;;
            *)
                log_warn "无效选项：'${menu_choice}'，请输入 0-6 之间的数字。"
                ;;
        esac
    done
}

# --- Entrypoint ---
main() {
    parse_args "$@"
    require_root_if_live
    ensure_working_python3_for_dry_run
    bootstrap_scripts
    install_shortcut_if_live
    detect_public_ips

    if [[ "$NON_INTERACTIVE" -eq 1 ]]; then
        print_banner
        action_full_deploy
        return $?
    fi

    main_menu_loop
}

main "$@"
