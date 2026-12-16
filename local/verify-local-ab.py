#!/usr/bin/env python3
"""
Local A/B benchmark for VLESS-Reality and Hysteria2 nodes using Mihomo.

Spawns an isolated temporary Mihomo instance bound directly to the primary
physical NIC (`interface-name`) so Clash Verge TUN / Meta virtual adapters
never hijack or rewrite benchmark traffic.

Python 3 standard library only (zero third-party dependencies).
"""

from __future__ import annotations

import argparse
import glob
import http.client
import json
import os
import re
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, unquote, urljoin, urlparse

DEFAULT_URL = "https://hnd-jp-ping.vultr.com/vultr.com.100MB.bin"
DEFAULT_UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) "
    "Chrome/131.0.0.0 Safari/537.36"
)
NIC_EXCLUDE_REGEX = r"Meta|Clash|Loopback|vEthernet|WSL|Tailscale|WireGuard"


def yaml_quote(value: object) -> str:
    """Safely double-quote a YAML scalar using JSON string escaping."""
    return json.dumps(str(value), ensure_ascii=False)


def parse_bool(value: str) -> bool:
    return str(value).strip().lower() in ("1", "true", "yes", "on")


def parse_mbps(raw: str) -> int | None:
    if not raw:
        return None
    m = re.match(r"^\s*(\d+(?:\.\d+)?)\s*(?:mbps|m)?\s*$", str(raw), re.IGNORECASE)
    if not m:
        return None
    val = int(round(float(m.group(1))))
    return val if val > 0 else None


def _extract_userinfo_and_host(uri: str) -> tuple[str, str, int | None, dict[str, str], str]:
    parsed = urlparse(uri.strip())
    if not parsed.netloc:
        raise ValueError(f"URI missing host/netloc: {uri}")

    # Split on the LAST '@' so passwords containing unescaped '@' still parse.
    if "@" in parsed.netloc:
        raw_userinfo, raw_hostport = parsed.netloc.rsplit("@", 1)
    else:
        raw_userinfo, raw_hostport = "", parsed.netloc

    # Re-parse host:port safely (handles bracketed IPv6 like [2001:db8::1]:443).
    host_parsed = urlparse(f"//{raw_hostport}")
    host = host_parsed.hostname
    if not host:
        raise ValueError(f"URI missing hostname: {uri}")
    port = host_parsed.port

    qs_raw = parse_qs(parsed.query, keep_blank_values=True)
    params = {k.lower(): v[-1] for k, v in qs_raw.items() if v}
    remark = unquote(parsed.fragment) if parsed.fragment else ""
    return unquote(raw_userinfo), host, port, params, remark


def parse_vless_uri(uri: str) -> dict:
    """Parse a vless:// URI into normalized proxy parameters."""
    text = uri.strip()
    if not text.lower().startswith("vless://"):
        raise ValueError("Reality URI must start with 'vless://'")

    uuid_val, server, port, params, remark = _extract_userinfo_and_host(text)
    if not uuid_val:
        raise ValueError("VLESS URI is missing UUID")

    security = params.get("security", "reality").strip().lower() or "reality"
    pbk = params.get("pbk", "").strip()
    if security == "reality" and not pbk:
        raise ValueError("VLESS Reality URI is missing required 'pbk' parameter")

    return {
        "scheme": "vless",
        "server": server,
        "port": port or 443,
        "uuid": uuid_val,
        "network": params.get("type", "tcp").strip() or "tcp",
        "security": security,
        "sni": params.get("sni", params.get("servername", "")).strip(),
        "pbk": pbk,
        "sid": params.get("sid", "").strip(),
        "fp": params.get("fp", "chrome").strip() or "chrome",
        "flow": params.get("flow", "").strip(),
        "spx": params.get("spx", "").strip(),
        "remark": remark,
    }


def parse_hy2_uri(uri: str) -> dict:
    """Parse a hysteria2:// or hy2:// URI into normalized proxy parameters."""
    text = uri.strip()
    lower = text.lower()
    if not (lower.startswith("hysteria2://") or lower.startswith("hy2://")):
        raise ValueError("Hysteria2 URI must start with 'hysteria2://' or 'hy2://'")

    password, server, port, params, remark = _extract_userinfo_and_host(text)
    if not password:
        raise ValueError("Hysteria2 URI is missing auth password")

    alpn_raw = params.get("alpn", "").strip()
    alpn = [item.strip() for item in alpn_raw.split(",") if item.strip()] if alpn_raw else ["h3"]

    insecure_raw = params.get("insecure", params.get("skip-cert-verify", "0"))
    insecure = parse_bool(insecure_raw)

    mport = params.get("mport", params.get("ports", "")).strip()
    hop_raw = params.get("hop-interval", params.get("hop_interval", "30")).strip()
    try:
        hop_interval = int(hop_raw) if hop_raw else 30
    except ValueError:
        hop_interval = 30
    if hop_interval <= 0:
        hop_interval = 30

    upmbps = parse_mbps(params.get("upmbps", params.get("up", "")))
    downmbps = parse_mbps(params.get("downmbps", params.get("down", "")))

    return {
        "scheme": "hysteria2",
        "server": server,
        "port": port or 443,
        "password": password,
        "sni": params.get("sni", "").strip(),
        "alpn": alpn,
        "insecure": insecure,
        "mport": mport,
        "hop_interval": hop_interval,
        "upmbps": upmbps,
        "downmbps": downmbps,
        "obfs": params.get("obfs", "").strip(),
        "obfs_password": params.get("obfs-password", "").strip(),
        "remark": remark,
    }


def build_vless_proxy_yaml(cfg: dict, proxy_name: str = "TEST") -> str:
    """Render a Mihomo proxy YAML item for VLESS + Reality."""
    lines = [
        f"  - name: {yaml_quote(proxy_name)}",
        "    type: vless",
        f"    server: {yaml_quote(cfg['server'])}",
        f"    port: {int(cfg['port'])}",
        f"    uuid: {yaml_quote(cfg['uuid'])}",
        f"    network: {yaml_quote(cfg.get('network') or 'tcp')}",
        "    tls: true",
        "    udp: true",
    ]
    if cfg.get("flow"):
        lines.append(f"    flow: {yaml_quote(cfg['flow'])}")
    if cfg.get("sni"):
        lines.append(f"    servername: {yaml_quote(cfg['sni'])}")
    if cfg.get("fp"):
        lines.append(f"    client-fingerprint: {yaml_quote(cfg['fp'])}")
    if cfg.get("security") == "reality" or cfg.get("pbk"):
        lines.append("    reality-opts:")
        lines.append(f"      public-key: {yaml_quote(cfg['pbk'])}")
        if cfg.get("sid", "") != "":
            lines.append(f"      short-id: {yaml_quote(cfg['sid'])}")
    return "\n".join(lines)


def build_hy2_proxy_yaml(
    cfg: dict,
    proxy_name: str = "TEST",
    disable_hop: bool = False,
    force_no_insecure: bool = False,
) -> str:
    """Render a Mihomo proxy YAML item for Hysteria2."""
    lines = [
        f"  - name: {yaml_quote(proxy_name)}",
        "    type: hysteria2",
        f"    server: {yaml_quote(cfg['server'])}",
        f"    port: {int(cfg['port'])}",
    ]
    mport = "" if disable_hop else (cfg.get("mport") or "").strip()
    if mport:
        lines.append(f"    ports: {yaml_quote(mport)}")
        lines.append(f"    hop-interval: {int(cfg.get('hop_interval') or 30)}")
    lines.append(f"    password: {yaml_quote(cfg['password'])}")
    if cfg.get("upmbps"):
        lines.append(f"    up: {yaml_quote(str(cfg['upmbps']) + ' Mbps')}")
    if cfg.get("downmbps"):
        lines.append(f"    down: {yaml_quote(str(cfg['downmbps']) + ' Mbps')}")
    if cfg.get("sni"):
        lines.append(f"    sni: {yaml_quote(cfg['sni'])}")
    alpn = cfg.get("alpn") or ["h3"]
    lines.append("    alpn:")
    for item in alpn:
        lines.append(f"      - {yaml_quote(item)}")
    if cfg.get("obfs"):
        lines.append(f"    obfs: {yaml_quote(cfg['obfs'])}")
        if cfg.get("obfs_password"):
            lines.append(f"    obfs-password: {yaml_quote(cfg['obfs_password'])}")
    skip_verify = False if force_no_insecure else bool(cfg.get("insecure", False))
    lines.append(f"    skip-cert-verify: {'true' if skip_verify else 'false'}")
    return "\n".join(lines)


def build_mihomo_config(port: int, nic: str | None, proxy_block: str, proxy_name: str = "TEST") -> str:
    """Build a minimal isolated global-mode Mihomo config bound to a physical NIC."""
    lines = [
        f"mixed-port: {int(port)}",
        "allow-lan: false",
        "mode: global",
        "log-level: warning",
        "ipv6: true",
    ]
    if nic:
        lines.append(f"interface-name: {yaml_quote(nic)}")
    lines.extend([
        "proxies:",
        proxy_block,
        "proxy-groups:",
        "  - name: GLOBAL",
        "    type: select",
        "    proxies:",
        f"      - {yaml_quote(proxy_name)}",
        "",
    ])
    return "\n".join(lines)


def find_mihomo(override_path: str | None = None) -> str:
    """Locate verge-mihomo.exe or mihomo.exe on Windows (or PATH)."""
    if override_path:
        expanded = os.path.expandvars(os.path.expanduser(override_path))
        if os.path.isfile(expanded):
            return expanded
        raise FileNotFoundError(f"Specified --mihomo binary not found: {override_path}")

    for name in ("verge-mihomo.exe", "mihomo.exe", "verge-mihomo", "mihomo"):
        found = shutil.which(name)
        if found:
            return found

    candidates = [
        r"C:\Program Files\Clash Verge\verge-mihomo.exe",
        r"C:\Program Files\Clash Verge Rev\verge-mihomo.exe",
        os.path.expandvars(r"%LOCALAPPDATA%\Programs\Clash Verge\verge-mihomo.exe"),
        os.path.expandvars(r"%LOCALAPPDATA%\Programs\Clash Verge Rev\verge-mihomo.exe"),
        os.path.expandvars(r"%LOCALAPPDATA%\Clash Verge\verge-mihomo.exe"),
        os.path.expandvars(r"%APPDATA%\Clash Verge\verge-mihomo.exe"),
    ]
    for path in candidates:
        if path and os.path.isfile(path):
            return path

    search_roots = [
        r"C:\Program Files",
        os.path.expandvars("%LOCALAPPDATA%"),
    ]
    for root in search_roots:
        if not root or not os.path.isdir(root):
            continue
        for hit in glob.glob(os.path.join(root, "**", "*mihomo*.exe"), recursive=True):
            if os.path.isfile(hit):
                return hit

    raise FileNotFoundError(
        "Could not locate verge-mihomo.exe or mihomo.exe. Pass --mihomo <PATH> explicitly."
    )


def get_physical_nic_and_v6() -> tuple[str, list[str]]:
    """Detect primary physical Windows NIC (excluding TUN/virtual adapters) and global IPv6."""
    if os.name != "nt":
        return "", []

    ps_script = rf"""
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $r = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
         Where-Object {{ $_.InterfaceAlias -notmatch '{NIC_EXCLUDE_REGEX}' }} |
         Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1
    $nic = ''
    $v6 = @()
    if ($null -ne $r) {{
        $nic = [string]$r.InterfaceAlias
        $v6 = @(Get-NetIPAddress -InterfaceAlias $nic -AddressFamily IPv6 -ErrorAction SilentlyContinue |
                Where-Object {{ $_.IPAddress -notmatch '^fe80:|^fd|^fc|^::1$' -and $_.AddressState -eq 'Preferred' }} |
                Select-Object -ExpandProperty IPAddress)
    }}
    @{{ nic = $nic; v6 = $v6 }} | ConvertTo-Json -Compress
    """
    out = subprocess.check_output(
        ["powershell", "-NoProfile", "-Command", ps_script],
        encoding="utf-8",
        errors="replace",
    ).strip()
    if not out:
        return "", []
    data = json.loads(out)
    v6_raw = data.get("v6") or []
    if isinstance(v6_raw, str):
        v6_list = [v6_raw] if v6_raw else []
    else:
        v6_list = [str(x) for x in v6_raw if x]
    return str(data.get("nic") or ""), v6_list


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def wait_port(port: int, timeout: float = 8.0) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.3):
                return True
        except OSError:
            time.sleep(0.1)
    return False


def test_204(port: int, timeout: float = 6.0) -> tuple[bool, int, str]:
    """Probe http://www.gstatic.com/generate_204 through the local Mihomo HTTP proxy."""
    t0 = time.time()
    conn = None
    try:
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
        conn.request(
            "GET",
            "http://www.gstatic.com/generate_204",
            headers={
                "Host": "www.gstatic.com",
                "User-Agent": DEFAULT_UA,
                "Connection": "close",
            },
        )
        resp = conn.getresponse()
        resp.read()
        dt_ms = int((time.time() - t0) * 1000)
        line = f"HTTP/{resp.version / 10:.1f} {resp.status} {resp.reason}"
        return resp.status == 204, dt_ms, line
    except Exception as exc:
        dt_ms = int((time.time() - t0) * 1000)
        return False, dt_ms, f"{type(exc).__name__}: {exc}"
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass


def download_streams(port: int, url: str, streams: int = 1, duration: int = 12) -> dict:
    """Run N concurrent download streams through the local proxy and sample 1s buckets."""
    stop_at = time.time() + duration
    lock = threading.Lock()
    sec_bytes: dict[int, int] = {}
    total_bytes = [0]
    codes: list[int] = []
    errors: list[str] = []
    t_start = time.time()

    def open_and_request(target_url: str, timeout: float):
        current_url = target_url
        for _ in range(4):
            u = urlparse(current_url)
            scheme = u.scheme.lower()
            host = u.hostname
            if not host:
                raise ValueError(f"Invalid test URL: {current_url}")
            req_path = (u.path or "/") + (f"?{u.query}" if u.query else "")
            if scheme == "https":
                conn = http.client.HTTPSConnection(
                    "127.0.0.1",
                    port,
                    timeout=timeout,
                    context=ssl.create_default_context(),
                )
                conn.set_tunnel(host, u.port or 443)
                req_target = req_path
            elif scheme == "http":
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
                req_target = current_url
            else:
                raise ValueError(f"Unsupported URL scheme: {scheme}")

            host_header = host if not u.port else f"{host}:{u.port}"
            conn.request(
                "GET",
                req_target,
                headers={
                    "Host": host_header,
                    "User-Agent": DEFAULT_UA,
                    "Accept": "*/*",
                    "Connection": "close",
                },
            )
            resp = conn.getresponse()
            if resp.status in (301, 302, 303, 307, 308):
                loc = resp.getheader("Location")
                resp.read()
                conn.close()
                if not loc:
                    return conn, resp
                current_url = urljoin(current_url, loc)
                continue
            return conn, resp
        raise RuntimeError("Too many HTTP redirects")

    def worker(idx: int) -> None:
        while time.time() < stop_at:
            conn = None
            try:
                rem = max(1.0, stop_at - time.time())
                conn, resp = open_and_request(url, timeout=min(8.0, rem + 2.0))
                with lock:
                    codes.append(resp.status)
                if resp.status != 200:
                    return
                while time.time() < stop_at:
                    chunk = resp.read(65536)
                    if not chunk:
                        break
                    now = time.time()
                    bucket = int(now - t_start)
                    n = len(chunk)
                    with lock:
                        total_bytes[0] += n
                        sec_bytes[bucket] = sec_bytes.get(bucket, 0) + n
            except Exception as exc:
                with lock:
                    errors.append(f"w{idx}:{type(exc).__name__}:{str(exc)[:80]}")
                if time.time() >= stop_at:
                    break
                time.sleep(0.2)
            finally:
                if conn is not None:
                    try:
                        conn.close()
                    except Exception:
                        pass

    threads = [threading.Thread(target=worker, args=(i,), daemon=True) for i in range(streams)]
    for th in threads:
        th.start()
    for th in threads:
        th.join(timeout=duration + 4)

    elapsed = max(0.01, min(time.time() - t_start, duration + 0.5))
    mib = total_bytes[0] / (1024 * 1024)
    avg_mbps = (total_bytes[0] * 8) / (elapsed * 1_000_000)
    timeline = [round((sec_bytes.get(s, 0) * 8) / 1_000_000, 1) for s in range(duration)]
    steady_slice = timeline[2:] if len(timeline) > 3 else timeline
    steady_mbps = round(sum(steady_slice) / len(steady_slice), 1) if steady_slice else 0.0
    zero_stalls = sum(1 for val in timeline if val == 0.0)

    return {
        "mib": round(mib, 2),
        "elapsed": round(elapsed, 2),
        "avg_mbps": round(avg_mbps, 2),
        "steady_mbps": steady_mbps,
        "zero_stalls": zero_stalls,
        "timeline_mbps": timeline,
        "codes": codes,
        "errors": errors[:3],
    }


def build_test_matrix(
    reality_cfg: dict | None,
    hy2_cfg: dict | None,
    streams: int,
    only_multi: bool,
    test_fixed_udp: bool,
    test_no_insecure: bool,
) -> list[dict]:
    """Construct the ordered list of benchmark cases."""
    if only_multi or streams <= 1:
        stream_plan = [max(1, streams)]
    else:
        stream_plan = [1, streams]

    cases: list[dict] = []

    if reality_cfg is not None:
        blk = build_vless_proxy_yaml(reality_cfg)
        for st in stream_plan:
            cases.append({
                "name": f"Reality_TCP_{st}x",
                "streams": st,
                "proxy_block": blk,
                "kind": "reality",
            })

    if hy2_cfg is not None:
        hop_tag = "Hop" if hy2_cfg.get("mport") else "FixedUDP"
        cc_tag = f"Brutal{hy2_cfg['downmbps']}" if hy2_cfg.get("downmbps") else "BBR"
        base_blk = build_hy2_proxy_yaml(hy2_cfg)
        for st in stream_plan:
            cases.append({
                "name": f"Hy2_{hop_tag}_{cc_tag}_{st}x",
                "streams": st,
                "proxy_block": base_blk,
                "kind": "hy2",
            })

        if test_fixed_udp:
            if hy2_cfg.get("mport"):
                fixed_blk = build_hy2_proxy_yaml(hy2_cfg, disable_hop=True)
                fixed_streams = streams if only_multi else 1
                cases.append({
                    "name": f"Hy2_FixedUDP_NoHop_{cc_tag}_{fixed_streams}x",
                    "streams": fixed_streams,
                    "proxy_block": fixed_blk,
                    "kind": "hy2-fixed-udp",
                })

        if test_no_insecure:
            strict_blk = build_hy2_proxy_yaml(hy2_cfg, force_no_insecure=True)
            strict_streams = streams if only_multi else 1
            cases.append({
                "name": f"Hy2_StrictCA_{hop_tag}_{cc_tag}_{strict_streams}x",
                "streams": strict_streams,
                "proxy_block": strict_blk,
                "kind": "hy2-strict-ca",
            })

    return cases


def run_case(
    mihomo: str,
    nic: str,
    case: dict,
    url: str,
    duration: int,
) -> dict:
    """Run one isolated Mihomo benchmark case and return structured metrics."""
    port = pick_free_port()
    tmp_dir = tempfile.mkdtemp(prefix="mh_ab_")
    cfg_path = os.path.join(tmp_dir, "config.yaml")
    log_path = os.path.join(tmp_dir, "mihomo.log")

    with open(cfg_path, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(build_mihomo_config(port, nic, case["proxy_block"]))

    log_f = open(log_path, "w", encoding="utf-8")
    proc = subprocess.Popen(
        [mihomo, "-d", tmp_dir, "-f", cfg_path],
        stdout=log_f,
        stderr=subprocess.STDOUT,
    )
    try:
        if not wait_port(port):
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
            log_f.close()
            tail = _read_log_tail(log_path)
            return {
                "name": case["name"],
                "streams": case["streams"],
                "ok": False,
                "status": "MIHOMO_START_FAIL",
                "ms_204": None,
                "detail": tail or f"Mihomo did not listen on 127.0.0.1:{port}",
            }

        ok_204, ms_204, line_204 = test_204(port)
        if not ok_204:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
            log_f.close()
            tail = _read_log_tail(log_path)
            return {
                "name": case["name"],
                "streams": case["streams"],
                "ok": False,
                "status": "204_FAIL",
                "ms_204": ms_204,
                "detail": f"{line_204}" + (f" | {tail}" if tail else ""),
            }

        dl = download_streams(port, url=url, streams=case["streams"], duration=duration)
        return {
            "name": case["name"],
            "streams": case["streams"],
            "ok": True,
            "status": "OK",
            "ms_204": ms_204,
            "mib": dl["mib"],
            "avg_mbps": dl["avg_mbps"],
            "steady_mbps": dl["steady_mbps"],
            "zero_stalls": dl["zero_stalls"],
            "timeline_mbps": dl["timeline_mbps"],
            "codes": dl["codes"],
            "errors": dl["errors"],
        }
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
        if not log_f.closed:
            log_f.close()
        shutil.rmtree(tmp_dir, ignore_errors=True)


def _read_log_tail(log_path: str, max_lines: int = 3) -> str:
    try:
        with open(log_path, encoding="utf-8", errors="ignore") as fh:
            lines = [ln.strip() for ln in fh.read().splitlines() if ln.strip()]
            return " ; ".join(lines[-max_lines:])
    except OSError:
        return ""


def format_markdown_table(results: list[dict]) -> str:
    """Format benchmark results into a clean GitHub-flavored Markdown table."""
    header = (
        "| Case | Streams | 204 ms | MiB | Avg Mbps | Steady Mbps | "
        "Zero-sec stalls | 1s Mbps timeline |"
    )
    sep = "| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |"
    rows = [header, sep]

    for r in results:
        if not r.get("ok"):
            ms_str = f"FAIL ({r['ms_204']} ms)" if r.get("ms_204") is not None else "FAIL"
            detail = str(r.get("detail") or r.get("status") or "error").replace("|", "/")
            if len(detail) > 90:
                detail = detail[:87] + "..."
            rows.append(
                f"| {r['name']} | {r['streams']}x | {ms_str} | - | - | - | - | `{detail}` |"
            )
        else:
            tl = "[" + ", ".join(f"{v:.1f}" for v in r["timeline_mbps"]) + "]"
            rows.append(
                f"| {r['name']} | {r['streams']}x | {r['ms_204']} | "
                f"{r['mib']:.2f} | {r['avg_mbps']:.2f} | {r['steady_mbps']:.1f} | "
                f"{r['zero_stalls']} | `{tl}` |"
            )
    return "\n".join(rows)


def run_self_test() -> int:
    """Run offline unit tests for URI parsers, YAML builders, matrix, and table."""
    dummy_vless = (
        "vless://00000000-0000-4000-8000-000000000001@198.51.100.10:443"
        "?type=tcp&security=reality&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        "&fp=chrome&sni=www.example.com&sid=01234567&spx=%2Ftest&flow=xtls-rprx-vision"
        "#Dummy-Reality"
    )
    v = parse_vless_uri(dummy_vless)
    assert v["server"] == "198.51.100.10"
    assert v["port"] == 443
    assert v["uuid"] == "00000000-0000-4000-8000-000000000001"
    assert v["sni"] == "www.example.com"
    assert v["pbk"] == "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    assert v["sid"] == "01234567"
    assert v["fp"] == "chrome"
    assert v["flow"] == "xtls-rprx-vision"
    assert v["remark"] == "Dummy-Reality"

    v_yaml = build_vless_proxy_yaml(v)
    assert 'short-id: "01234567"' in v_yaml
    assert 'flow: "xtls-rprx-vision"' in v_yaml
    assert 'servername: "www.example.com"' in v_yaml

    dummy_hy2 = (
        "hysteria2://dummy-pass%40123@[2001:db8::10]:443"
        "?sni=cdn.example.com&alpn=h3&insecure=1&mport=20000-40000"
        "&upmbps=50&downmbps=150&hop-interval=25#Dummy-Hy2"
    )
    h = parse_hy2_uri(dummy_hy2)
    assert h["server"] == "2001:db8::10"
    assert h["port"] == 443
    assert h["password"] == "dummy-pass@123"
    assert h["sni"] == "cdn.example.com"
    assert h["alpn"] == ["h3"]
    assert h["insecure"] is True
    assert h["mport"] == "20000-40000"
    assert h["hop_interval"] == 25
    assert h["upmbps"] == 50
    assert h["downmbps"] == 150

    h_yaml = build_hy2_proxy_yaml(h)
    assert 'server: "2001:db8::10"' in h_yaml
    assert 'ports: "20000-40000"' in h_yaml
    assert "hop-interval: 25" in h_yaml
    assert 'up: "50 Mbps"' in h_yaml
    assert 'down: "150 Mbps"' in h_yaml
    assert "skip-cert-verify: true" in h_yaml

    h_fixed_yaml = build_hy2_proxy_yaml(h, disable_hop=True)
    assert "ports:" not in h_fixed_yaml
    assert "hop-interval:" not in h_fixed_yaml

    h_strict_yaml = build_hy2_proxy_yaml(h, force_no_insecure=True)
    assert "skip-cert-verify: false" in h_strict_yaml

    # Test hy2:// alias without up/down/insecure (BBR + strict CA)
    h_min = parse_hy2_uri("hy2://user:pass@198.51.100.20:8443?sni=example.org")
    assert h_min["password"] == "user:pass"
    assert h_min["port"] == 8443
    assert h_min["insecure"] is False
    assert h_min["upmbps"] is None
    assert h_min["downmbps"] is None
    h_min_yaml = build_hy2_proxy_yaml(h_min)
    assert "up:" not in h_min_yaml
    assert "down:" not in h_min_yaml
    assert "skip-cert-verify: false" in h_min_yaml

    # Test full Mihomo config with Unicode NIC name
    full_cfg = build_mihomo_config(18999, "以太网", h_yaml)
    assert "mixed-port: 18999" in full_cfg
    assert 'interface-name: "以太网"' in full_cfg
    assert "mode: global" in full_cfg

    # Test matrix construction
    matrix = build_test_matrix(
        reality_cfg=v,
        hy2_cfg=h,
        streams=4,
        only_multi=False,
        test_fixed_udp=True,
        test_no_insecure=True,
    )
    names = [c["name"] for c in matrix]
    assert len(names) == 6, f"Expected 6 cases, got {names}"
    assert names[0] == "Reality_TCP_1x"
    assert names[1] == "Reality_TCP_4x"
    assert any("FixedUDP_NoHop" in n for n in names)
    assert any("StrictCA" in n for n in names)

    matrix_multi = build_test_matrix(
        reality_cfg=v,
        hy2_cfg=None,
        streams=4,
        only_multi=True,
        test_fixed_udp=False,
        test_no_insecure=False,
    )
    assert len(matrix_multi) == 1 and matrix_multi[0]["streams"] == 4

    # Test Markdown table formatting
    table = format_markdown_table([
        {
            "name": "Reality_TCP_4x",
            "streams": 4,
            "ok": True,
            "ms_204": 142,
            "mib": 48.5,
            "avg_mbps": 33.9,
            "steady_mbps": 38.2,
            "zero_stalls": 0,
            "timeline_mbps": [5.1, 22.0, 38.0, 38.4],
        },
        {
            "name": "Hy2_StrictCA_Hop_Brutal150_1x",
            "streams": 1,
            "ok": False,
            "ms_204": 85,
            "detail": "x509: certificate signed by unknown authority",
        },
    ])
    assert "| Case | Streams | 204 ms | MiB | Avg Mbps | Steady Mbps | Zero-sec stalls | 1s Mbps timeline |" in table
    assert "Reality_TCP_4x" in table
    assert "FAIL (85 ms)" in table

    print("[SELF-TEST] verify-local-ab.py: ALL PASSED (parsers, YAML, matrix, Markdown table)")
    return 0


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "Run isolated local A/B latency & throughput benchmarks for VLESS-Reality "
            "and Hysteria2 via Mihomo bound to the primary physical NIC (TUN-bypass)."
        )
    )
    parser.add_argument(
        "--reality-uri",
        help="Optional vless:// Reality URI to benchmark.",
    )
    parser.add_argument(
        "--hy2-uri",
        help="Optional hysteria2:// (or hy2://) URI to benchmark.",
    )
    parser.add_argument(
        "--streams",
        type=int,
        default=4,
        help="Concurrent download streams for multi-stream test (default: 4; also runs 1x unless --only-multi).",
    )
    parser.add_argument(
        "--only-multi",
        action="store_true",
        help="Skip the 1-stream baseline and run only --streams concurrent streams.",
    )
    parser.add_argument(
        "--duration",
        type=int,
        default=12,
        help="Download test duration in seconds per case (default: 12).",
    )
    parser.add_argument(
        "--url",
        default=DEFAULT_URL,
        help=f"Download test URL (default: {DEFAULT_URL}).",
    )
    parser.add_argument(
        "--nic",
        help="Primary physical NIC name (auto-detected on Windows excluding Meta/Clash/WSL/VPN TUN adapters).",
    )
    parser.add_argument(
        "--mihomo",
        help="Path to verge-mihomo.exe / mihomo.exe (auto-located if omitted).",
    )
    parser.add_argument(
        "--test-fixed-udp",
        action="store_true",
        help="Also test Hysteria2 WITHOUT port hopping (mport stripped) to detect ISP fixed-port UDP QoS.",
    )
    parser.add_argument(
        "--test-no-insecure",
        action="store_true",
        help="Also test Hysteria2 with skip-cert-verify: false to verify real CA certificate trust.",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run built-in offline unit tests with dummy URIs and exit 0.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    if args.self_test:
        return run_self_test()

    if not args.reality_uri and not args.hy2_uri:
        parser.error("Provide at least one of --reality-uri or --hy2-uri (or use --self-test).")

    if args.streams < 1:
        parser.error("--streams must be >= 1")
    if args.duration < 3:
        parser.error("--duration must be >= 3")

    try:
        reality_cfg = parse_vless_uri(args.reality_uri) if args.reality_uri else None
        hy2_cfg = parse_hy2_uri(args.hy2_uri) if args.hy2_uri else None
    except ValueError as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 2

    try:
        mihomo = find_mihomo(args.mihomo)
    except FileNotFoundError as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 2

    if args.nic:
        nic = args.nic
        v6_addrs: list[str] = []
    else:
        nic, v6_addrs = get_physical_nic_and_v6()

    print(f"MIHOMO   : {mihomo}", flush=True)
    print(f"NIC      : {nic or '(unbound - system default route)'}", flush=True)
    if v6_addrs:
        print(f"LOCAL V6 : {', '.join(v6_addrs)}", flush=True)
    print(f"TEST URL : {args.url}", flush=True)
    print(f"DURATION : {args.duration}s | STREAMS: {args.streams} (only_multi={args.only_multi})", flush=True)
    if not nic:
        print(
            "[WARN] Physical NIC not detected. If Clash Verge TUN is active, pass --nic <AdapterName> "
            "to prevent TUN hijacking.",
            file=sys.stderr,
            flush=True,
        )

    if args.test_fixed_udp and hy2_cfg and not hy2_cfg.get("mport"):
        print(
            "[INFO] --test-fixed-udp noted, but --hy2-uri already has no 'mport' (base case is already fixed UDP).",
            flush=True,
        )

    cases = build_test_matrix(
        reality_cfg=reality_cfg,
        hy2_cfg=hy2_cfg,
        streams=args.streams,
        only_multi=args.only_multi,
        test_fixed_udp=args.test_fixed_udp,
        test_no_insecure=args.test_no_insecure,
    )

    print(f"\nRunning {len(cases)} benchmark case(s)...\n", flush=True)
    results: list[dict] = []
    for idx, case in enumerate(cases, start=1):
        print(f"[{idx}/{len(cases)}] Running {case['name']} ({case['streams']}x, {args.duration}s)...", flush=True)
        res = run_case(mihomo, nic, case, url=args.url, duration=args.duration)
        results.append(res)
        if res["ok"]:
            print(
                f"    -> 204={res['ms_204']}ms | {res['mib']} MiB | avg={res['avg_mbps']} Mbps | "
                f"steady={res['steady_mbps']} Mbps | stalls={res['zero_stalls']} | "
                f"1s={res['timeline_mbps']}",
                flush=True,
            )
        else:
            print(
                f"    -> {res['status']} (204={res['ms_204']}ms): {res['detail']}",
                flush=True,
            )

    print("\n### Benchmark Comparison\n")
    print(format_markdown_table(results))
    print()

    any_failed = any(not r["ok"] for r in results)
    return 1 if any_failed else 0


if __name__ == "__main__":
    sys.exit(main())
