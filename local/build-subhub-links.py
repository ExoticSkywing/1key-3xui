#!/usr/bin/env python3
"""
Convert raw 3x-ui exported Hysteria2 / VLESS-Reality URIs into subhub-ready
full-parameter URIs and optional Clash Verge / Mihomo YAML proxy blocks.

Solves the 3x-ui v3.12.0 export limitation where `upmbps`, `downmbps`, and
`insecure=1` are never emitted in exported Hysteria2 links.

Python 3 standard library only (zero third-party dependencies).
"""

from __future__ import annotations

import argparse
import ipaddress
import json
import re
import sys
from urllib.parse import parse_qsl, quote, unquote, urlencode, urlparse

MPORT_PATTERN = re.compile(r"^\d+(?:-\d+)?(?:,\d+(?:-\d+)?)*$")


def yaml_quote(value: object) -> str:
    """Safely double-quote a YAML scalar using JSON string escaping."""
    return json.dumps(str(value), ensure_ascii=False)


def format_hostport(host: str, port: int) -> str:
    """Format host:port, bracketing raw IPv6 literals."""
    clean_host = host.strip("[]")
    if ":" in clean_host:
        return f"[{clean_host}]:{int(port)}"
    return f"{clean_host}:{int(port)}"


def is_ip_address(host: str) -> bool:
    try:
        ipaddress.ip_address(host.strip("[]"))
        return True
    except ValueError:
        return False


def validate_mport(mport: str) -> str:
    """Validate and normalize --mport range, or return empty string when 'none'."""
    cleaned = mport.strip()
    if not cleaned or cleaned.lower() == "none":
        return ""
    if not MPORT_PATTERN.match(cleaned):
        raise ValueError(
            f"Invalid --mport value '{mport}'. Expected e.g. '20000-40000', '20000-40000,50000', or 'none'."
        )
    for part in cleaned.split(","):
        if "-" in part:
            lo_s, hi_s = part.split("-", 1)
            lo, hi = int(lo_s), int(hi_s)
            if not (1 <= lo <= hi <= 65535):
                raise ValueError(f"Invalid port range '{part}' in --mport (must satisfy 1 <= start <= end <= 65535).")
        else:
            p = int(part)
            if not (1 <= p <= 65535):
                raise ValueError(f"Invalid port '{part}' in --mport (must be 1..65535).")
    return cleaned


def _split_uri(uri: str) -> tuple[str, str, str, int | None, list[tuple[str, str]], str]:
    text = uri.strip()
    parsed = urlparse(text)
    if not parsed.scheme or not parsed.netloc:
        raise ValueError(f"Invalid URI: {uri}")

    if "@" in parsed.netloc:
        raw_userinfo, raw_hostport = parsed.netloc.rsplit("@", 1)
    else:
        raw_userinfo, raw_hostport = "", parsed.netloc

    host_parsed = urlparse(f"//{raw_hostport}")
    host = host_parsed.hostname
    if not host:
        raise ValueError(f"URI missing hostname: {uri}")
    port = host_parsed.port
    query_pairs = parse_qsl(parsed.query, keep_blank_values=True)
    remark = unquote(parsed.fragment) if parsed.fragment else ""
    return parsed.scheme.lower(), unquote(raw_userinfo), host, port, query_pairs, remark


def parse_hy2_uri(uri: str) -> dict:
    """Parse a raw 3x-ui (or standard) hysteria2:// or hy2:// URI."""
    scheme, password, host, port, query_pairs, remark = _split_uri(uri)
    if scheme not in ("hysteria2", "hy2"):
        raise ValueError("Hysteria2 URI must start with 'hysteria2://' or 'hy2://'")
    if not password:
        raise ValueError("Hysteria2 URI is missing auth password")

    params_ci: dict[str, str] = {}
    extra_params: list[tuple[str, str]] = []
    known_keys = {
        "sni",
        "alpn",
        "mport",
        "ports",
        "upmbps",
        "downmbps",
        "up",
        "down",
        "insecure",
        "skip-cert-verify",
        "obfs",
        "obfs-password",
    }
    for k, v in query_pairs:
        kl = k.lower()
        params_ci[kl] = v
        if kl not in known_keys:
            extra_params.append((k, v))

    alpn_raw = params_ci.get("alpn", "").strip()
    alpn = [x.strip() for x in alpn_raw.split(",") if x.strip()] if alpn_raw else ["h3"]

    input_insecure = params_ci.get("insecure", params_ci.get("skip-cert-verify", "")).strip().lower() in (
        "1",
        "true",
        "yes",
    )

    return {
        "server": host,
        "port": port or 443,
        "password": password,
        "sni": params_ci.get("sni", "").strip(),
        "alpn": alpn,
        "obfs": params_ci.get("obfs", "").strip(),
        "obfs_password": params_ci.get("obfs-password", "").strip(),
        "input_mport": params_ci.get("mport", params_ci.get("ports", "")).strip(),
        "input_insecure": input_insecure,
        "extra_params": extra_params,
        "remark": remark,
    }


def parse_vless_uri(uri: str) -> dict:
    """Parse a vless:// Reality URI."""
    scheme, uuid_val, host, port, query_pairs, remark = _split_uri(uri)
    if scheme != "vless":
        raise ValueError("Reality URI must start with 'vless://'")
    if not uuid_val:
        raise ValueError("VLESS URI is missing UUID")

    params_ci = {k.lower(): v for k, v in query_pairs}
    security = params_ci.get("security", "reality").strip().lower() or "reality"
    pbk = params_ci.get("pbk", "").strip()
    if security == "reality" and not pbk:
        raise ValueError("VLESS Reality URI is missing required 'pbk' parameter")

    return {
        "server": host,
        "port": port or 443,
        "uuid": uuid_val,
        "network": params_ci.get("type", "tcp").strip() or "tcp",
        "encryption": params_ci.get("encryption", "none").strip() or "none",
        "security": security,
        "pbk": pbk,
        "fp": params_ci.get("fp", "chrome").strip() or "chrome",
        "sni": params_ci.get("sni", params_ci.get("servername", "")).strip(),
        "sid": params_ci.get("sid", "").strip(),
        "spx": params_ci.get("spx", "").strip(),
        "flow": params_ci.get("flow", "").strip(),
        "query_pairs": query_pairs,
        "remark": remark,
    }


def build_subhub_hy2_uri(
    cfg: dict,
    mport: str,
    up_mbps: int,
    down_mbps: int,
    insecure: bool,
    remark: str,
) -> str:
    """Build a canonical subhub-ready hysteria2:// URI."""
    query: list[tuple[str, str]] = []
    if cfg.get("sni"):
        query.append(("sni", cfg["sni"]))
    alpn = cfg.get("alpn") or ["h3"]
    query.append(("alpn", ",".join(alpn)))
    if mport:
        query.append(("mport", mport))
    if up_mbps > 0:
        query.append(("upmbps", str(int(up_mbps))))
    if down_mbps > 0:
        query.append(("downmbps", str(int(down_mbps))))
    if insecure:
        query.append(("insecure", "1"))
    if cfg.get("obfs"):
        query.append(("obfs", cfg["obfs"]))
        if cfg.get("obfs_password"):
            query.append(("obfs-password", cfg["obfs_password"]))
    for k, v in cfg.get("extra_params", []):
        query.append((k, v))

    auth = quote(cfg["password"], safe=":")
    hostport = format_hostport(cfg["server"], cfg["port"])
    qs = urlencode(query, safe="-,")
    frag = f"#{quote(remark, safe='-_.~')}" if remark else ""
    return f"hysteria2://{auth}@{hostport}/?{qs}{frag}"


def build_subhub_vless_uri(cfg: dict, remark: str) -> str:
    """Build a clean normalized vless:// URI with updated remark."""
    canonical_order = [
        ("type", cfg["network"]),
        ("encryption", cfg["encryption"]),
        ("security", cfg["security"]),
        ("pbk", cfg["pbk"]),
        ("fp", cfg["fp"]),
        ("sni", cfg["sni"]),
        ("sid", cfg["sid"]),
        ("spx", cfg["spx"]),
        ("flow", cfg["flow"]),
    ]
    handled = {k for k, _ in canonical_order} | {"servername"}
    query: list[tuple[str, str]] = [(k, v) for k, v in canonical_order if v != ""]
    for k, v in cfg.get("query_pairs", []):
        if k.lower() not in handled:
            query.append((k, v))

    user = quote(cfg["uuid"], safe="")
    hostport = format_hostport(cfg["server"], cfg["port"])
    qs = urlencode(query, safe="-_.,")
    frag = f"#{quote(remark, safe='-_.~')}" if remark else ""
    return f"vless://{user}@{hostport}?{qs}{frag}"


def build_hy2_yaml_item(
    cfg: dict,
    name: str,
    mport: str,
    hop_interval: int,
    up_mbps: int,
    down_mbps: int,
    insecure: bool,
) -> str:
    """Render a Mihomo / Clash Verge YAML proxy item for Hysteria2."""
    lines = [
        f"  - name: {yaml_quote(name)}",
        "    type: hysteria2",
        f"    server: {yaml_quote(cfg['server'])}",
        f"    port: {int(cfg['port'])}",
    ]
    if mport:
        lines.append(f"    ports: {yaml_quote(mport)}")
        lines.append(f"    hop-interval: {int(hop_interval)}")
    lines.append(f"    password: {yaml_quote(cfg['password'])}")
    if up_mbps > 0:
        lines.append(f"    up: {yaml_quote(str(int(up_mbps)) + ' Mbps')}")
    if down_mbps > 0:
        lines.append(f"    down: {yaml_quote(str(int(down_mbps)) + ' Mbps')}")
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
    lines.append(f"    skip-cert-verify: {'true' if insecure else 'false'}")
    return "\n".join(lines)


def build_vless_yaml_item(cfg: dict, name: str) -> str:
    """Render a Mihomo / Clash Verge YAML proxy item for VLESS + Reality."""
    lines = [
        f"  - name: {yaml_quote(name)}",
        "    type: vless",
        f"    server: {yaml_quote(cfg['server'])}",
        f"    port: {int(cfg['port'])}",
        f"    uuid: {yaml_quote(cfg['uuid'])}",
        f"    network: {yaml_quote(cfg['network'])}",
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


def resolve_remarks(
    override: str | None,
    hy2_cfg: dict | None,
    reality_cfg: dict | None,
) -> tuple[str | None, str | None]:
    """Resolve final proxy remarks; append protocol suffixes when overriding both."""
    both = hy2_cfg is not None and reality_cfg is not None
    hy2_name = None
    reality_name = None

    if reality_cfg is not None:
        if override:
            reality_name = f"{override}-Reality" if both else override
        else:
            reality_name = reality_cfg.get("remark") or "Reality"

    if hy2_cfg is not None:
        if override:
            hy2_name = f"{override}-Hy2" if both else override
        else:
            hy2_name = hy2_cfg.get("remark") or "Hysteria2"

    return reality_name, hy2_name


def run_self_test() -> int:
    """Run built-in unit tests with dummy URIs (zero network, zero real secrets)."""
    # 1. Raw 3x-ui Hysteria2 export (missing upmbps/downmbps/insecure/mport) -> ACME mode
    raw_hy2 = "hysteria2://dummySecret123@198.51.100.10:443?sni=hy2.example.com&alpn=h3#Raw-Hy2"
    hy2_cfg = parse_hy2_uri(raw_hy2)
    mport = validate_mport("20000-40000")
    out_uri = build_subhub_hy2_uri(hy2_cfg, mport=mport, up_mbps=50, down_mbps=150, insecure=False, remark="JP-Hy2")
    assert out_uri.startswith("hysteria2://dummySecret123@198.51.100.10:443/?")
    assert "mport=20000-40000" in out_uri
    assert "upmbps=50" in out_uri
    assert "downmbps=150" in out_uri
    assert "insecure=" not in out_uri
    assert out_uri.endswith("#JP-Hy2")

    hy2_yaml = build_hy2_yaml_item(
        hy2_cfg, name="JP-Hy2", mport=mport, hop_interval=30, up_mbps=50, down_mbps=150, insecure=False
    )
    assert 'ports: "20000-40000"' in hy2_yaml
    assert "hop-interval: 30" in hy2_yaml
    assert 'up: "50 Mbps"' in hy2_yaml
    assert 'down: "150 Mbps"' in hy2_yaml
    assert "skip-cert-verify: false" in hy2_yaml

    # 2. Self-signed mode (--insecure) + IPv6 + special characters in password + --mport none
    raw_hy2_v6 = "hysteria2://p%40ss:word%231@[2001:db8::10]:443?sni=www.example.org&mport=30000-35000#V6"
    v6_cfg = parse_hy2_uri(raw_hy2_v6)
    assert v6_cfg["server"] == "2001:db8::10"
    assert v6_cfg["password"] == "p@ss:word#1"
    no_mport = validate_mport("none")
    assert no_mport == ""
    out_v6 = build_subhub_hy2_uri(v6_cfg, mport=no_mport, up_mbps=40, down_mbps=120, insecure=True, remark="V6-Hy2")
    assert "hysteria2://p%40ss:word%231@[2001:db8::10]:443/?" in out_v6
    assert "mport=" not in out_v6
    assert "insecure=1" in out_v6
    assert "upmbps=40" in out_v6
    assert "downmbps=120" in out_v6

    v6_yaml = build_hy2_yaml_item(
        v6_cfg, name="V6-Hy2", mport=no_mport, hop_interval=30, up_mbps=40, down_mbps=120, insecure=True
    )
    assert 'server: "2001:db8::10"' in v6_yaml
    assert "ports:" not in v6_yaml
    assert "hop-interval:" not in v6_yaml
    assert "skip-cert-verify: true" in v6_yaml

    # 3. Reality URI + YAML + dual remark resolution
    raw_vless = (
        "vless://00000000-0000-4000-8000-000000000001@198.51.100.10:443"
        "?type=tcp&security=reality&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        "&fp=chrome&sni=www.example.com&sid=01234567&spx=%2Fabc&flow=xtls-rprx-vision#Orig"
    )
    vless_cfg = parse_vless_uri(raw_vless)
    r_name, h_name = resolve_remarks("Tokyo", hy2_cfg, vless_cfg)
    assert r_name == "Tokyo-Reality" and h_name == "Tokyo-Hy2"

    out_vless = build_subhub_vless_uri(vless_cfg, remark=r_name)
    assert out_vless.startswith("vless://00000000-0000-4000-8000-000000000001@198.51.100.10:443?")
    assert "flow=xtls-rprx-vision" in out_vless
    assert out_vless.endswith("#Tokyo-Reality")

    vless_yaml = build_vless_yaml_item(vless_cfg, name=r_name)
    assert 'name: "Tokyo-Reality"' in vless_yaml
    assert 'short-id: "01234567"' in vless_yaml
    assert 'public-key: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"' in vless_yaml

    # 4. Invalid mport rejected
    try:
        validate_mport("40000-20000")
        raise AssertionError("Expected ValueError for reversed mport range")
    except ValueError:
        pass

    print("[SELF-TEST] build-subhub-links.py: ALL PASSED (Hy2 ACME/self-signed, IPv6, mport none, Reality, YAML)")
    return 0


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "Convert raw 3x-ui exported Hysteria2 / VLESS-Reality URIs into subhub-ready "
            "full-parameter URIs and optional Clash Verge / Mihomo YAML blocks."
        )
    )
    parser.add_argument(
        "--hy2-uri",
        help="Raw 3x-ui exported hysteria2:// (or hy2://) URI.",
    )
    parser.add_argument(
        "--reality-uri",
        help="Optional vless:// Reality URI.",
    )
    parser.add_argument(
        "--mport",
        default="20000-40000",
        help="UDP port-hopping range for Hysteria2 (default: 20000-40000; set 'none' to omit).",
    )
    parser.add_argument(
        "--hop-interval",
        type=int,
        default=30,
        help="Mihomo YAML hop-interval in seconds when mport is active (default: 30).",
    )
    parser.add_argument(
        "--up",
        type=int,
        default=50,
        help="Hysteria2 client Brutal upload bandwidth in Mbps (default: 50; set 0 to omit).",
    )
    parser.add_argument(
        "--down",
        type=int,
        default=150,
        help="Hysteria2 client Brutal download bandwidth in Mbps (default: 150; set 0 to omit).",
    )
    parser.add_argument(
        "--insecure",
        action="store_true",
        help="Add insecure=1 (URI) and skip-cert-verify: true (YAML) for self-signed cert mode.",
    )
    parser.add_argument(
        "--remark",
        help="Optional remark/name override (appends -Reality / -Hy2 automatically if both URIs are provided).",
    )
    parser.add_argument(
        "--yaml",
        action="store_true",
        help="Also output a Mihomo / Clash Verge proxies YAML block.",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run built-in unit tests with dummy URIs and exit 0.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    if args.self_test:
        return run_self_test()

    if not args.hy2_uri and not args.reality_uri:
        parser.error("Provide at least one of --hy2-uri or --reality-uri (or use --self-test).")

    if args.hop_interval < 5:
        parser.error("--hop-interval must be >= 5 seconds")
    if args.up < 0 or args.down < 0:
        parser.error("--up and --down must be >= 0")

    try:
        mport = validate_mport(args.mport)
        hy2_cfg = parse_hy2_uri(args.hy2_uri) if args.hy2_uri else None
        reality_cfg = parse_vless_uri(args.reality_uri) if args.reality_uri else None
    except ValueError as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 2

    if hy2_cfg is not None:
        if args.down > 180:
            print(
                f"[WARN] --down={args.down} Mbps is aggressive on congested international routes "
                "(120-150 Mbps is recommended to avoid ISP UDP throttling).",
                file=sys.stderr,
            )
        if not hy2_cfg.get("sni") and is_ip_address(hy2_cfg["server"]):
            print(
                "[WARN] Hysteria2 URI uses a raw IP without 'sni'. Ensure your server cert/SNI matches.",
                file=sys.stderr,
            )
        if hy2_cfg.get("input_insecure") and not args.insecure:
            print(
                "[INFO] Input Hysteria2 URI had insecure=1; omitted because --insecure was not passed "
                "(pass --insecure if still using a self-signed certificate).",
                file=sys.stderr,
            )

    reality_name, hy2_name = resolve_remarks(args.remark, hy2_cfg, reality_cfg)

    print("=== subhub-ready URIs ===")
    if reality_cfg is not None and reality_name is not None:
        print(build_subhub_vless_uri(reality_cfg, remark=reality_name))
    if hy2_cfg is not None and hy2_name is not None:
        print(
            build_subhub_hy2_uri(
                hy2_cfg,
                mport=mport,
                up_mbps=args.up,
                down_mbps=args.down,
                insecure=args.insecure,
                remark=hy2_name,
            )
        )

    if args.yaml:
        print("\n=== Clash Verge / Mihomo YAML ===")
        print("proxies:")
        if reality_cfg is not None and reality_name is not None:
            print(build_vless_yaml_item(reality_cfg, name=reality_name))
        if hy2_cfg is not None and hy2_name is not None:
            print(
                build_hy2_yaml_item(
                    hy2_cfg,
                    name=hy2_name,
                    mport=mport,
                    hop_interval=args.hop_interval,
                    up_mbps=args.up,
                    down_mbps=args.down,
                    insecure=args.insecure,
                )
            )

    return 0


if __name__ == "__main__":
    sys.exit(main())
