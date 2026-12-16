# 1key-3xui

> **买来新 VPS 登录 SSH 后，一条命令交互式部署满血高隐蔽 3x-ui 双协议（VLESS+Vision+Reality + Hysteria2 Brutal 端口跳跃）**

本仓库沉淀自全新 Debian / Ubuntu VPS 与普通 163 跨境拥塞线路的深度实测：无须本地预装任何工具、无须折腾跨机 1Panel/Nginx 反代，**手动 SSH 登进新 VPS 后运行一条命令**即可一路回车完成内核调优、3x-ui 面板安装与隐蔽访问、Xray 锁版、双栈 UDP 端口跳跃、443 双协议（TCP Reality + UDP Hysteria2）满血上线与只读体检，并绕开全部 11 个实战深坑（详见 [PITFALLS.md](./PITFALLS.md)）。

---

## 极速一键启动

SSH 登录全新的 Debian 12+ / Ubuntu 22.04+ VPS（root 权限）后直接执行：

- **公开仓库（推荐）**：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/ExoticSkywing/1key-3xui/main/1key.sh)
```

- **私有仓库（如仓库设为 Private）**：

```bash
GH_TOKEN="<GH_TOKEN>" bash <(curl -fsSL -H "Authorization: token $GH_TOKEN" https://raw.githubusercontent.com/ExoticSkywing/1key-3xui/main/1key.sh)
```

或直接克隆运行：

```bash
git clone git@github.com:ExoticSkywing/1key-3xui.git && cd 1key-3xui && bash 1key.sh
```

- **随时重新打开交互菜单**（首次运行会自动安装到 `/opt/1key-3xui` 并注册 `/usr/local/bin/1key-3xui`）：

```bash
1key-3xui
```

> 预演与无交互模式：`bash 1key.sh --help`、`bash 1key.sh --dry-run`、`bash 1key.sh --non-interactive --dry-run`（完整预演，不改动系统）。

---

## 你实际要做的全部事情（3 步极简流）

1. **自己 SSH 登进新 VPS，跑上面那条一键命令**
   选 `1) 一键全新部署`，一路按提示回车接受推荐默认值（或按需自定义域名、SNI、Brutal 带宽与混淆）。脚本全自动串行执行：系统内核调优 → 安装 3x-ui 并锁定 Xray `v26.6.27` → `nftables` 双栈端口跳跃 → 自动优选 Reality SNI + 部署 443 双协议 → 体检校验并保存完整摘要至 `/root/1key-3xui-summary.txt`（权限 `600`）。

2. **需要进面板时，直接走 SSH 本地隧道（零暴露、零反代）**
   默认面板只监听 `127.0.0.1`，公网完全扫描不到、平时也无需开启；仅在需要管理用户或查看流量时，复制脚本末尾（或 `/root/1key-3xui-summary.txt`）打印好的现成隧道命令在本机运行：

   ```bash
   ssh -L <PANEL_PORT>:127.0.0.1:<PANEL_PORT> root@<VPS_IP>
   ```

   随后在本地浏览器打开 `http://127.0.0.1:<PANEL_PORT>/<PANEL_BASE_PATH>/`，用完直接关掉终端即可。

3. **复制脚本末尾输出的 `vless://` 与 `hysteria2://` 链接丢进 `subhub` 刷新订阅**
   脚本输出的 `vless://` 与 `hysteria2://` 链接已带齐全部满血参数（`mport`、`upmbps=50`、`downmbps=150`，以及按所选模式自动附带的 `insecure=1` 或 `obfs=salamander`），直接粘贴到 `subhub` 即可全端同步，同时也输出了可直接使用的 Clash Verge / Mihomo YAML 片段。
   - **后续从 3x-ui 面板手拷链接提醒**：由于 3x-ui v3.12.0 导出的原始 `hysteria2://` 链接不包含带宽与自签标记，**以后若在面板新建用户并直接复制 Hy2 链接，只需在末尾补上 `&upmbps=50&downmbps=150`（自签证书模式再补 `&insecure=1`）即可！**

---

## 交互菜单总览（`1key-3xui`）

顶部状态栏自动展示 OS、RAM/Swap、公网 IPv4/IPv6、3x-ui 与当前 Xray 版本，提供 6 项高频运维入口：

| 选项 | 功能说明 | 底层调用 |
| :-: | :--- | :--- |
| `1` | **一键全新部署**（调优 → 3x-ui + 锁版 → 端口跳跃 → Reality + Hy2 双协议 → 体检输出链接）【推荐】 | `01` → `03` → `02` → `04` → `05 --skip-speedtest` |
| `2` | **查看已部署的节点链接 & 面板 SSH 隧道登录命令**（纯只读，随时复查） | `04-provision-dual-nodes.sh --show-links` |
| `3` | **运行服务端全套体检**（BBR/qdisc/nftables/面板安全/SNI/Xray/本机带宽） | `05-verify-vps.sh` |
| `4` | **升级/切换 Hysteria2 证书**（10 年自签 ↔ Let's Encrypt 自动续签真证书） | `04-provision-dual-nodes.sh`（幂等更新） |
| `5` | **切换/锁定 Xray-core 版本**（默认锁定 `v26.6.27`，或保留最新版 `keep`） | `03-install-3xui-xray.sh --skip-xui-install` |
| `6` | **调整 3x-ui 面板访问方式**（`127.0.0.1` SSH 隧道 / 指定 IP 白名单 / 公网直连） | `03` + `02`（自动开关 `xui_guard`） |

---

## 核心设计亮点（性能 + 隐蔽性双拉满）

| 维度 | 核心策略 | 带来的真实收益 |
| :--- | :--- | :--- |
| **面板零暴露** | 默认 `127.0.0.1` + `ssh -L` 按需隧道（可选 `nftables` 源 IP 白名单或公网直连） | 零公网探测面、无需维护外部反代与额外证书，告别跨机反代 `502` 折腾 |
| **内核自适应调优** | 清理 `/etc/sysctl.conf` 冲突项、BBR + `fq`、`<= 1536 MiB` 锁 `8 MiB` TCP 缓冲 + `1 GiB Swap`、UDP `16 MiB` 缓冲 | 避免小内存机在高丢包下撞穿 `tcp_mem` 压限墙，同时保障 QUIC/Hy2 零 `UdpRcvbufErrors` |
| **Xray 精准锁版** | 默认锁定 Xray `v26.6.27`（可选 `--xray-version keep`） | 避开 `>= v26.7.11` 的 `minClientVer` + 后量子握手导致的 Clash Verge / Mihomo Reality 断连坑 |
| **Reality 极致隐蔽** | `--reality-sni auto` 从 VPS 实测精选高信誉大站候选池，自动优选最低 RTT 的 TLS 1.3 + `h2` 目标；配合 `xtls-rprx-vision`、`fp=chrome`、随机 `shortId`/`spiderX` 与 `routeOnly` sniffing | 握手延迟最低、指纹贴近真实 Chrome 流量，TCP:443 与 UDP:443 共用端口零冲突 |
| **Hy2 抗 QoS 与防探测** | `nftables` 双栈 `20000-40000 -> 443` 端口跳跃 + Brutal（服务端 `200/200`、客户端甜点 `50/150`）+ ACME 真证书默认开启 `--reject-unknown-sni` + 可选 `--hy2-obfs salamander` | 彻底打破电信固定 UDP-443 突发归零，15%–35% 晚高峰丢包仍稳定输出，ACME 模式零 `insecure=1` 且拒接非法 SNI 主动探测 |
| **安全幂等运维闭环** | 全脚本 `--dry-run` + 幂等重跑、改库前自动备份、先 `xray run -test` 失败自动回滚、结果落盘 `/root/1key-3xui-summary.txt` (`600`) | 任意步骤可放心重跑不炸配置；`curl \| bash` 场景统一走 `/dev/tty` 读取交互输入不吞行 |

---

## Hysteria2 证书决策速查

由于 TCP 443（Reality）与 UDP 443（Hysteria2）共用 443 端口，**TCP 80 端口完全空闲**，Let's Encrypt HTTP-01 自动签发与续签零冲突、无需安装 Nginx。

| 对比维度 | Mode A：ACME 真证书（**隐蔽性最高 · 推荐长期使用**） | Mode B：10 年 ECDSA P-256 自签证书（**零域名即开即用**） |
| :--- | :--- | :--- |
| 前置条件 | 任意指向 `<VPS_IP>` 的子域名 `<SUBDOMAIN>`（关闭 CDN 代理），TCP 80 空闲 | 无需域名，纯 IP 30 秒上线 |
| 客户端校验 | **零 `insecure=1` / 零 `skip-cert-verify`**，全端原生信任 | 链接必须带 `insecure=1`（Mihomo 为 `skip-cert-verify: true`） |
| 防主动探测 | 默认启用 `--reject-unknown-sni`，非法 SNI 探测直接拒断 | 使用伪装 SNI（默认 `www.bing.com`） |
| 证书维护 | `acme.sh` 自动 90 天续签并热重启 `x-ui` | 有效期 10 年（3650 天），免续签 |
| 后期升级 | 随时通过 `1key-3xui` 菜单选项 `4` 一键从自签平滑升级为 ACME 真证书 | — |

---

## 目录结构总览

| 路径 | 定位 | 核心职责 | 关键参数 |
| :--- | :--- | :--- | :--- |
| `1key.sh` | **主入口（VPS）** | 单入口交互式部署与运维菜单；自动下载脚本至 `/opt/1key-3xui` 并注册 `/usr/local/bin/1key-3xui` | `--help`, `--dry-run`, `--non-interactive`, `--repo-raw-base <URL>`, `--install-dir <DIR>` |
| `scripts/01-sys-tune.sh` | 核心模块（VPS） | 注释 `/etc/sysctl.conf` 冲突项、按内存自适应调优 BBR+`fq`+UDP 缓冲、自动补建 Swap | `--dry-run`, `--skip-swap` |
| `scripts/02-nftables-setup.sh` | 核心模块（VPS） | 配置双栈 UDP 端口跳跃（`hy2-porthop`）及按需开关面板白名单（`xui-guard`） | `--panel-port <PORT>`, `--allow-ip <IP>`, `--hop-range <START-END>`, `--hy2-port <PORT>`, `--remove-panel-guard`, `--dry-run` |
| `scripts/03-install-3xui-xray.sh` | 核心模块（VPS） | 安装 3x-ui、配置 `127.0.0.1` 或 `0.0.0.0` 监听、锁定 Xray 版本（默认 `v26.6.27`）并打印隧道提示 | `--xray-version <VER\|keep>`, `--listen-localhost`, `--listen-all`, `--skip-xui-install`, `--dry-run` |
| `scripts/04-provision-dual-nodes.sh` | 核心模块（VPS） | 自动探测最低 RTT Reality SNI、签发 ACME/自签证书、幂等写入双协议入站（支持自定义 `--reality-port` / `--hy2-port` 与 3x-ui v3.12 `clients`/`client_inbounds` 同步）、`xray -test` 校验、生成链接与摘要 | `--host`, `--remark-prefix`, `--reality-port`, `--hy2-port`, `--reality-sni <SNI\|auto>`, `--hy2-cert-mode <acme\|selfsigned>`, `--hy2-domain`, `--hy2-sni`, `--hy2-obfs <none\|salamander>`, `--reject-unknown-sni`, `--hop-range`, `--brutal-up`, `--brutal-down`, `--client-up`, `--client-down`, `--show-links`, `--summary-file <PATH\|none>`, `--dry-run` |
| `scripts/05-verify-vps.sh` | 核心模块（VPS） | 只读全面体检：内核/qdisc/nftables/面板监听安全/Reality SNI/Hy2 特性与活跃客户端/自动识别实际端口并核验属主为 `xray`/summary 权限与本机带宽 | `--panel-port <PORT>`, `--skip-speedtest` |
| [PLAYBOOK.md](./PLAYBOOK.md) | 文档 | `1key.sh` 向导深度解析、模块化 CLI 参考与 3x-ui Web UI 核对清单 | — |
| [PITFALLS.md](./PITFALLS.md) | 文档 | 14 大实战踩坑复盘（含 1Panel 443 共存、3x-ui v3.12 关系表、云商高防 UDP 封禁等） | — |
| `local/*` | **可选本地工具** | 非部署必需！仅在需要本机绕 TUN 测速、手工修补链接或批量 Windows SSH 初始化时选用 | 见下方「可选本地辅助工具」 |

---

## 可选本地辅助工具（部署 VPS 完全不需要）

以下命令仅在你希望在本地电脑（Windows / Python 3）做进阶验证或辅助管理时按需使用，**不是部署 VPS 的前置步骤**：

- **`local/verify-local-ab.py`（本地绕过 Clash Verge TUN 的 A/B 测速）**：自动识别物理网卡并绑定 `interface-name`，排除 `Meta` TUN 劫持与双重代理，输出 Reality vs Hysteria2 1s 粒度吞吐与抖动对比表（支持 `--test-fixed-udp`、`--test-no-insecure`、`--self-test`）。
  ```powershell
  python .\local\verify-local-ab.py --reality-uri "vless://<REALITY_URI>" --hy2-uri "hysteria2://<HY2_URI>" --streams 4 --duration 12 --test-fixed-udp
  ```
- **`local/build-subhub-links.py`（手工链接补参 & Clash YAML 生成）**：当你后续从 3x-ui 面板手拷原始链接或想批量改写 `upmbps`/`downmbps`/`mport`/`insecure` 时使用（零第三方依赖，支持 `--self-test`）。
  ```powershell
  python .\local\build-subhub-links.py --hy2-uri "hysteria2://<RAW_HY2_URI>" --mport 20000-40000 --up 50 --down 150 --yaml
  ```
- **`local/00-ssh-onboard.ps1`（Windows SSH 别名与公钥辅助初始化）**：当你同时维护多台回收 IP VPS、希望在 Windows PowerShell 5.1 里一键清旧 `known_hosts` 并写入 `~/.ssh/config` 别名时使用（支持 `-DryRun`）。
  ```powershell
  .\local\00-ssh-onboard.ps1 -HostIp <VPS_IP> -Alias <ALIAS>
  ```

---

## 延伸阅读

- **完整操作指南（向导每一步原理解析 + 模块化 CLI 速查 + 3x-ui Web UI 核对清单）**：[PLAYBOOK.md](./PLAYBOOK.md)
- **14 大实战踩坑速查（502、Xray 锁版、3x-ui v3.12 关系表、1Panel 443 冲突、云商高防封 UDP、电信 UDP-443 归零、Brutal 调参、TUN 劫持等）**：[PITFALLS.md](./PITFALLS.md)
