# 1key-3xui 完整操作与原理解析手册（PLAYBOOK）

本手册面向 **Debian 12+ / Ubuntu 22.04+ 全新 VPS**，以单入口交互式脚本 **`1key.sh`** 为核心主路径，完整说明：
- 新机 SSH 登录后如何通过一条命令交互式完成 **TCP:443 VLESS+Vision+Reality + UDP:443 Hysteria2（PortHop + Brutal + 可选 ACME / Salamander）** 满血部署；
- 交互向导里每一项默认推荐背后的安全、隐蔽性与性能依据；
- 日常 SSH 隧道安全登录面板与 `subhub` 订阅分发（含从 3x-ui 面板手拷链接的补参法则）；
- 底层 5 个模块化服务端脚本的完整 CLI 参考、Xray 26.x `finalmask` Schema 与 3x-ui Web UI 核对清单；
- 可选本地辅助工具（非部署必需）。

> **通用约定**：
> - 全仓库所有脚本均支持 `--dry-run` 预演、幂等重跑、严禁任何硬编码真实密钥或个人 IP。
> - 文档命令统一使用占位符：`<VPS_IP>`、`<PANEL_PORT>`、`<PANEL_BASE_PATH>`、`<SUBDOMAIN>`、`<RELAY_IP>`、`<HY2_PASS>`、`<OBFS_PASS>`、`<GH_TOKEN>`、`<ALIAS>`。
> - 遇异常先查 [PITFALLS.md](./PITFALLS.md)（11 大实测踩坑复盘），不要盲目运行来源不明的 `tcp.sh` / `./box` 调优脚本。

---

## 一、`1key.sh` 一键交互式部署主路径（推荐）

### 1.1 启动入口与自动引导机制

自己手动 SSH 登录全新的 VPS（root 权限）后，只需一条命令：

```bash
# 公开仓库（推荐，进程替换保证 stdin 不被管道占用）
bash <(curl -fsSL https://raw.githubusercontent.com/ExoticSkywing/1key-3xui/main/1key.sh)

# 若仓库设为 Private，传入 GitHub Personal Access Token
GH_TOKEN="<GH_TOKEN>" bash <(curl -fsSL -H "Authorization: token $GH_TOKEN" https://raw.githubusercontent.com/ExoticSkywing/1key-3xui/main/1key.sh)

# 或在 VPS 上直接 git clone 运行
git clone git@github.com:ExoticSkywing/1key-3xui.git && cd 1key-3xui && bash 1key.sh
```

**`1key.sh` 自动完成的底层引导**：
1. **就地复用 / 自动拉取**：若同级目录下已存在 `./scripts/01-sys-tune.sh` ~ `05-verify-vps.sh`，直接就地调用；否则自动将 `1key.sh` 与 5 个模块脚本拉取至 `--install-dir`（默认 `/opt/1key-3xui`），并自动支持 `GH_TOKEN` 鉴权头（遇 HTTP 404 会明确提示配置 `GH_TOKEN` 或改用 `git clone`）。
2. **注册常驻快捷命令**：在非 `--dry-run` 模式下，自动安装 `/usr/local/bin/1key-3xui`，此后在任意目录输入 `1key-3xui` 即可重新打开管理菜单。
3. **`/dev/tty` 交互安全**：所有交互输入与调用 3x-ui 交互安装器均显式从 `/dev/tty` 读取，即使通过 `curl ... | bash` 执行也不会出现吞行、跳过提问或默认乱填（详见 [PITFALLS.md Pitfall 11](./PITFALLS.md#pitfall-11过度设计强制本地-ssh-初始化--两阶段-1panel-反代增加运维心智负担)）。

### 1.2 交互主菜单（`1key-3xui`）

启动后，顶部状态栏自动探测并显示 **OS、RAM/Swap、公网 IPv4/IPv6、3x-ui 安装状态与当前 Xray 版本**，主菜单包含 6 大入口：

| 菜单项 | 作用 | 说明 |
| :-: | :--- | :--- |
| `1` | **一键全新部署【推荐】** | 串联 `01` → `03` → `02` → `04` → `05 --skip-speedtest`，全程默认项一路回车即可完成 |
| `2` | **查看已部署节点链接 & 面板隧道命令** | 调用 `04-provision-dual-nodes.sh --show-links`，纯只读读取 `/etc/x-ui/x-ui.db` 输出 |
| `3` | **运行服务端全套体检** | 调用 `05-verify-vps.sh`，含内核、qdisc、nftables、面板安全、SNI 探活、Xray 与本机带宽测速 |
| `4` | **升级/切换 Hysteria2 证书** | 在 10 年自签证书与 Let's Encrypt ACME 域名证书间平滑切换，幂等更新入站并重出链接 |
| `5` | **切换/锁定 Xray-core 版本** | 调用 `03-install-3xui-xray.sh --skip-xui-install --xray-version <VER>`，默认锁定 `v26.6.27` |
| `6` | **调整 3x-ui 面板访问方式** | 随时在「`127.0.0.1` SSH 隧道 / 指定 IP 白名单 / 公网直连」间切换，联动更新监听 IP 与 `nftables` |
| `0` | **退出** | 安全退出菜单 |

### 1.3 选项 `1`（一键全新部署）向导 6 项选择深度解析

向导中每个问题都提供清晰 `[默认]` 选项，**直接一路回车**即可落成最简、高隐蔽、高性能的生产配置；以下是 6 项选择背后的工程依据：

#### 第 1 步：3x-ui 面板访问方式（默认 `1`）
- **`1) [推荐 · 最简最安全] 仅本机 127.0.0.1 + SSH 隧道访问`**
  - **为什么设为默认**：3x-ui 面板属于极低频管理面，只有初始化、新增用户或排障时才会打开。绑定 `127.0.0.1`（`--listen-localhost`）并移除多余面板防火墙规则（`--remove-panel-guard`）后，**公网对面板端口完全不可达（零暴露面）**，既省去了单独架设 1Panel/Nginx 反代与面板证书的维护心智，也彻底避免了跨机反代 `502`（见 Pitfall 1）。
  - **怎么进面板**：需要时在本机终端跑一条脚本末尾打印好的 `ssh -L <PANEL_PORT>:127.0.0.1:<PANEL_PORT> root@<VPS_IP>`，用完关掉窗口即可。
- **`2) 仅放行指定 IP（如外部 1Panel/Nginx 反代机或固定办公 IP）`**
  - 自动配置 `03 --listen-all` + `02 --panel-port <PORT> --allow-ip <IP>`，通过 `nftables` 表 `inet xui_guard` 仅放行 `lo` 与白名单 IP，丢弃其余公网流量。
- **`3) 面板公网直连`**
  - 配置 `03 --listen-all` + `02 --remove-panel-guard`，放开面板端口公网访问（仅适合明确要公网直接打开的场景，务必在 3x-ui 内开启 HTTPS/SSL 与强密码）。

#### 第 2 步：Xray-core 版本（默认 `1`）
- **`1) [推荐] 锁定 v26.6.27`**：Xray `>= v26.7.11`（含 `v26.11.9`）在 Reality 握手中提高了 `minClientVer` 并引入后量子混合密钥交换（`X25519MLKEM768`），会导致大量 Mihomo / Clash Verge（`1.8.x` 客户端实现）报 `REALITY authentication failed`（详见 Pitfall 5）。锁定 `v26.6.27` 既完整支持 Xray 26.x 的 `finalmask.quicParams` Hysteria2 Brutal，又 100% 兼容主流客户端。
- **`2) 保留 3x-ui 默认最新版`**：透传 `--xray-version keep`，不覆盖 3x-ui 自带的 Xray 核心（适合全端已确认升级到支持新版 Reality 的环境）。
- **`3) 手动指定版本号`**：按需指定特定 Release Tag（例如 `v26.6.27`）。

#### 第 3 步：节点备注前缀
- 默认自动清洗当前主机名（或回退为 `vps`），也可以输入易辨识的地区标签（如 `tokyo-01`、`sg-01`），脚本会自动生成 `<PREFIX>-reality` 与 `<PREFIX>-hy2` 两个入站备注。

#### 第 4 步：Reality 伪装 SNI（TCP:443，默认 `1`）
- **`1) [推荐 · 隐蔽性最高] 自动测速优选（`--reality-sni auto`）`**
  - 脚本直接从当前 VPS 实测精选高信誉大站候选池（`www.icloud.com`、`swdist.apple.com`、`updates.cdn-apple.com`、`gateway.icloud.com`、`www.microsoft.com`、`learn.microsoft.com`、`www.amazon.com`、`www.apple.com`、`dl.google.com`），逐一验证 **TLS 1.3 + ALPN `h2`** 并测量 TCP/TLS RTT（ms），打印测速对比表后自动选取**最低 RTT 的有效目标**！
  - **为什么隐蔽性更高**：就近机房的低延迟大站不仅建连最快，也能避免跨洲回源伪装导致的握手时序异常。
- **`2) 手动指定 SNI`**：若希望显式避开 Apple/iCloud 域名告警或固定使用特定站点（如 `www.microsoft.com`、`learn.microsoft.com`），可直接手填。
- **内置高隐蔽 Reality 默认组合**：
  - `flow: "xtls-rprx-vision"`（消除内层 TLS 特征嵌套，防 TLS-in-TLS 长度识别）；
  - `fingerprint: "chrome"`（uTLS 贴近主流 Chrome 浏览器指纹）；
  - 随机生成 8–16 位十六进制 `shortId` 与随机 `spiderX`；
  - 开启 `sniffing`（`enabled: true`、`destOverride: ["http","tls","quic"]`、`routeOnly: true`）。

#### 第 5 步：Hysteria2 证书模式（UDP:443，默认 `1`）
- **`1) 极速自签证书（`--hy2-cert-mode selfsigned`）`**：零域名即开即用，签发 10 年期 ECDSA P-256 证书（默认伪装 SNI `www.bing.com`）；脚本输出的链接会自动附带 `insecure=1`（Mihomo YAML 带 `skip-cert-verify: true`）。
- **`2) [隐蔽性最高 · 免 insecure=1] 自有子域名 Let's Encrypt 自动续期证书（`--hy2-cert-mode acme`）`**：
  - 提前把任意子域名 `<SUBDOMAIN>` 的 A/AAAA 记录指向 `<VPS_IP>`（关闭 CDN 代理），利用空闲 TCP 80 端口通过 `acme.sh` 自动签发并注册 `systemctl restart x-ui` 续签钩子；
  - 客户端 **零 `insecure=1`**，权威 CA 原生绿灯信任；
  - 向导在 ACME 模式下默认同时开启 **`--reject-unknown-sni`**（在 `tlsSettings` 写入 `"rejectUnknownSni": true`），外部主动探测若未携带正确 `<SUBDOMAIN>` SNI 会被服务端直接拒断，显著提升抗主动探测隐蔽性！
  - **灵活升级**：先用模式 1 跑通，日后备好域名随时运行 `1key-3xui` 选菜单项 `4` 即可无痛升级到 ACME 真证书。

#### 第 6 步：Hysteria2 抗 QoS 与深度伪装参数（默认回车一键确认）
- **默认推荐组合**：
  - `端口跳跃 20000-40000 -> 443`（打破运营商对固定 UDP 443 五元组的突发限速/归零）；
  - `服务端 Brutal 200/200 Mbps`（写入带单位字符串 `"200 mbps"`）+ `客户端建议 50/150 Mbps`（兼顾 15%–35% 高丢包抗性与防触发运营商 Policer）；
  - `Salamander 混淆 关闭`（`--hy2-obfs none`，确保全平台客户端最大兼容性）。
- **输入 `c` 可自定义**：
  - 修改端口跳跃区间；
  - 按需开启 **Salamander QUIC 混淆**（`--hy2-obfs salamander`）：自动生成 16 位随机混淆密码，在 Xray `finalmask.udp` 中注入 `salamander` 混淆层，同步输出 `&obfs=salamander&obfs-password=<OBFS_PASS>` 与对应 Clash YAML。适合 UDP/QUIC 特征被严格干扰的极端网络环境（开启前需确认目标客户端支持 Hysteria2 Salamander）。
  - 调整服务端/客户端 Brutal 带宽档位。

### 1.4 自动执行流水线与最终产物

确认 5 行配置摘要后，`1key.sh` 自动按顺序执行：
1. **Step 1**：`scripts/01-sys-tune.sh` — 清理 `/etc/sysctl.conf` 冲突项、按内存自适应应用 BBR + `fq` + UDP 16 MiB 缓冲、小内存补建 1 GiB Swap；
2. **Step 2**：`scripts/03-install-3xui-xray.sh` — 安装 3x-ui（按第 1 步设置 `--listen-localhost` 或 `--listen-all`），锁定 Xray 版本；
3. **Step 3**：自动从 `/etc/x-ui/install-result.env` 或 SQLite `settings` 表读取实际 `<PANEL_PORT>` → 调用 `scripts/02-nftables-setup.sh` 开启双栈 UDP 端口跳跃，并按所选访问模式挂载或清理 `xui-guard`；
4. **Step 4**：`scripts/04-provision-dual-nodes.sh` — 自动探测 Reality SNI、签发证书、幂等写入 TCP:443 Reality + UDP:443 Hy2 双入站，经 `xray run -test` 验证通过后重启 `x-ui`，输出链接与 Clash YAML，并写入 **`/root/1key-3xui-summary.txt`（`chmod 600`）**；
5. **Step 5**：`scripts/05-verify-vps.sh --skip-speedtest` — 执行快速只读体检，确认全部绿灯后提示快捷命令 `1key-3xui` 与摘要文件路径。

---

## 二、面板日常访问与 `subhub` 订阅分发

### 2.1 默认模式：按需 SSH 本地隧道登录面板（推荐）

日常完全不需要打开面板；需要增删用户或看流量时，在自己电脑终端运行：

```bash
ssh -L <PANEL_PORT>:127.0.0.1:<PANEL_PORT> root@<VPS_IP>
```

保持该终端窗口打开，本地浏览器访问：

```text
http://127.0.0.1:<PANEL_PORT>/<PANEL_BASE_PATH>/
```

忘记端口或路径时，在 VPS 上执行 `cat /root/1key-3xui-summary.txt` 或运行 `1key-3xui` 选择 `2)` 即可立即重新打印完整隧道命令与节点链接。

### 2.2 可选模式：1Panel / Nginx 跨机反代与白名单切换

若你确实需要给多人共享 Web 面板域名，请在向导（或菜单项 `6`）中选择 **模式 2（指定 IP 白名单）**，并在反代机 `<RELAY_IP>` 的 Nginx / 1Panel 站点中配置：
- **上游地址**：`http://<VPS_IP>:<PANEL_PORT>`（与 VPS 侧 `--listen-all` + `xui-guard` 仅放行 `<RELAY_IP>` 形成闭环）；
- **必须透传的请求头**：
  ```nginx
  proxy_set_header Host $host;
  proxy_set_header X-Real-IP $remote_addr;
  proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
  proxy_set_header X-Forwarded-Proto $scheme;
  proxy_http_version 1.1;
  proxy_set_header Upgrade $http_upgrade;
  proxy_set_header Connection "upgrade";
  ```
- 访问时必须带全随机根路径 `https://<PANEL_DOMAIN>/<PANEL_BASE_PATH>/`（末尾斜杠不可省略），且**不要**在 3x-ui 内开启全局 Fail2ban 以免误封反代机 `<RELAY_IP>`。
- 日后若想取消反代、回归最简 `127.0.0.1` SSH 隧道：运行 `1key-3xui` 选 `6` → `1`（底层自动执行 `03 --skip-xui-install --listen-localhost` 与 `02 --remove-panel-guard`）。

### 2.3 `subhub` 订阅分发与 3x-ui 手拷链接补参法则

- **直接部署后的链接**：`1key.sh` / `04-provision-dual-nodes.sh`（以及 `1key-3xui` 菜单 `2`）输出的 `vless://` 和 `hysteria2://` 均已带齐 `mport`、`upmbps`、`downmbps`（以及按需自动附带的 `insecure=1`、`obfs=salamander&obfs-password=...`），**直接复制进 `subhub` 刷新订阅即可**，`subhub` 会自动翻译为完整的 Mihomo / Clash Verge YAML 字段（`ports`、`up`、`down`、`skip-cert-verify`、`obfs`）。
- **以后在 3x-ui Web UI 里新建用户并手动复制 Hy2 链接时**：
  - 3x-ui v3.12.0 导出的原始 `hysteria2://` 存在两个固定缺口：**永远不导出 `upmbps`/`downmbps`**（缺带宽会强制退回 BBR，拥塞线路速度暴跌 >15 倍），且**永远不导出 `insecure=1`**（自签证书客户端直接红字 `Error`）。
  - **一行补参口诀**：把面板复制出的 `hysteria2://` 粘贴进 `subhub` 前，在链接查询参数末尾（`#备注` 之前）补上：
    - ACME 真证书模式：`&upmbps=50&downmbps=150`
    - 自签证书模式：`&upmbps=50&downmbps=150&insecure=1`
  - 若需批量改参或同时产出 Clash YAML，也可使用可选本地脚本 `local/build-subhub-links.py`。

### 2.4 Brutal 带宽黄金法则（别留空，也别把 `down` 拉爆）

在普通东京 163 拥塞线路（丢包 15%–35%）上的实测结论：
- **服务端**：`brutalUp = "200 mbps"`、`brutalDown = "200 mbps"`（给足上限，实际速率取服务端与客户端协商的较小值）。
- **客户端甜点**：**`up=50`、`down=120`～`150`**。
  - **绝不留空**：留空即退回普通 BBR，实测 4 线程吞吐从 **55.7 Mbps 暴跌至 3.6 Mbps**；
  - **绝不盲填 `200+` / `500`**：在 25%–35% 丢包下，Brutal 按 `目标速率 / (1 - 丢包率)` 放大发包，盲填过大反而瞬间触发运营商 UDP 突发限速器（Policer）导致连续掉速。

---

## 三、底层模块化脚本完整 CLI 参考（高级 / 自动化用法）

除交互菜单外，所有脚本均可独立调用，适合 CI、自动化编排或单项维护。

### 3.1 `1key.sh`（主入口）

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `--help` / `-h` | — | 打印帮助信息并退出 |
| `--dry-run` | 关闭 | 预演模式，将 `--dry-run` 透传给底层脚本，不改动系统 |
| `--non-interactive` | 关闭 | 非交互模式，直接采用全部推荐默认值（非常适合 `--non-interactive --dry-run` 自动化校验） |
| `--repo-raw-base <URL>` | `https://raw.githubusercontent.com/ExoticSkywing/1key-3xui/main` | 自定义脚本拉取的 Raw 基础 URL |
| `--install-dir <DIR>` | `/opt/1key-3xui` | 本地安装目录（非 dry-run 时同步安装 `/usr/local/bin/1key-3xui`） |

### 3.2 `scripts/01-sys-tune.sh`（自适应内核调优与 Swap）

- **参数**：`--dry-run`（仅预览不改动）、`--skip-swap`（跳过小内存机器的 1 GiB `/swapfile` 创建）。
- **防覆盖机制**：首次备份 `/etc/sysctl.conf` 并自动注释其中与网络调优冲突的旧键（防止 Debian `sysctl --system` 最后读取 `/etc/sysctl.conf` 静默覆盖 `/etc/sysctl.d/*.conf`），再写入 `/etc/sysctl.d/99-zzz-proxy-tune.conf` 并立即执行 `sysctl --system` 与 `tc qdisc replace dev <iface> root fq`。

| 参数 | 小内存（`<= 1536 MiB`） | 常规内存（`> 1536 MiB`） | 作用说明 |
| :--- | :--- | :--- | :--- |
| `net.core.default_qdisc` | `fq` | `fq` | BBR 必需的 EDT 精确发包步调器（优于 `fq_pie`） |
| `net.ipv4.tcp_congestion_control` | `bbr` | `bbr` | 跨境高丢包/高延迟场景标配拥塞控制 |
| `net.ipv4.tcp_rmem` / `tcp_wmem` 上限 | **`8388608` (8 MiB)** | **`16777216` (16 MiB)** | 防止 1G 级机器在高丢包乱序重传时撞穿约 52.7 MiB 的 `tcp_mem` 压限墙 |
| `net.core.rmem_max` / `wmem_max` | **`16777216` (16 MiB)** | **`16777216` (16 MiB)** | 保障 Hysteria2 / QUIC UDP 突发收发零 `UdpRcvbufErrors` |
| `net.ipv4.tcp_notsent_lowat` | `131072` (128 KiB) | `131072` (128 KiB) | 抑制 bufferbloat 同时保留单核高突发调度余量 |
| `net.ipv4.tcp_timestamps` | `1` | `1` | 保持精确 RTT 采样与 PAWS 保护 |
| `net.ipv4.tcp_mtu_probing` | `1` | `1` | 自动避开跨境黑洞 MTU |
| `net.ipv4.tcp_slow_start_after_idle` | `0` | `0` | 保持长连接复用不回退慢启动 |
| `/swapfile`（RAM `<= 1536 MiB` 且 Swap `< 512 MiB`） | `1 GiB` | 跳过 | 兜底面板/Xray 升级与内存尖峰，防 OOM |

### 3.3 `scripts/02-nftables-setup.sh`（双栈端口跳跃 & 面板白名单）

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `--hop-range <START-END>` | `20000-40000` | Hysteria2 双栈 UDP 跳跃端口范围，写入 `/etc/nftables.d/hy2-porthop.conf`（`table inet hy2_porthop`） |
| `--hy2-port <PORT>` | `443` | Hysteria2 实际监听的后端 UDP 端口 |
| `--panel-port <PORT>` | — | 可选；传入即生成 `/etc/nftables.d/xui-guard.conf`（`table inet xui_guard`，`policy accept` 避免误锁 SSH/443），仅放行 `lo` 与 `--allow-ip` |
| `--allow-ip <IP>` | — | 允许访问 `<PANEL_PORT>` 的源 IP（可重复传多次，支持 IPv4/IPv6） |
| `--remove-panel-guard` | 关闭 | 清理 `/etc/nftables.d/xui-guard.conf` 并卸载内核中已加载的 `table inet xui_guard`（切回 `127.0.0.1` SSH 隧道或公网直连时使用） |
| `--dry-run` | 关闭 | 仅打印规则与计划动作，不修改系统 |

> 所有改动均先通过 `nft -c -f /etc/nftables.conf` 语法校验后再加载，并启用 `systemctl enable --now nftables`。不传 `--panel-port` 时以纯端口跳跃模式运行，仅维护 `hy2-porthop.conf`。

### 3.4 `scripts/03-install-3xui-xray.sh`（3x-ui 安装、监听切换与 Xray 锁版）

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `--xray-version <VER\|keep>` | `v26.6.27` | 锁定的 Xray-core Release 版本（自动识别 `amd64`/`arm64` 并备份原二进制为 `.bak-<oldver>`）；传入 `keep` 则保留 3x-ui 自带 Xray 不重下 |
| `--listen-localhost` | — | 显式设置 `x-ui setting -listenIP 127.0.0.1`（推荐默认，公网零暴露，完事自动打印 `ssh -L` 隧道命令） |
| `--listen-all` | — | 设置 `x-ui setting -listenIP 0.0.0.0`（用于跨机反代白名单或公网直连） |
| `--skip-xui-install` | 关闭 | 跳过 3x-ui 安装，仅执行监听调整或 Xray 版本切换 |
| `--dry-run` | 关闭 | 预演模式，不修改系统 |

> 实战模式下安装或调整监听后，脚本会自动从 `/etc/x-ui/install-result.env` 或 SQLite `settings` 表读取 `webPort`、`webBasePath`、`webListen`；只要监听在 `127.0.0.1`，立刻打印可直接复制的 `ssh -L <PORT>:127.0.0.1:<PORT> root@<VPS_IP>` 隧道命令。

### 3.5 `scripts/04-provision-dual-nodes.sh`（双协议部署、只读查看与摘要输出）

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `--host <IP_OR_DOMAIN>` | 非 `--show-links` 时必填 | 写入订阅链接的目标地址（ACME 模式填 `<SUBDOMAIN>`，自签模式填 `<VPS_IP>`） |
| `--remark-prefix <PREFIX>` | `vps` | 入站备注前缀（生成 `<PREFIX>-reality` / `<PREFIX>-hy2`） |
| `--reality-sni <SNI\|auto>` | `www.icloud.com`（向导默认传 `auto`） | 传 `auto` 时自动从 VPS 探测高信誉大站池，按 TLS 1.3 + ALPN `h2` 校验并优选最低 RTT 目标；也可手动指定域名 |
| `--hy2-cert-mode <acme\|selfsigned>` | `selfsigned` | Hysteria2 TLS 证书模式 |
| `--hy2-domain <DOMAIN>` | — | `acme` 模式必填，通过空闲 TCP 80 签发 Let's Encrypt 证书至 `/etc/x-ui/hy2.crt` & `hy2.key` |
| `--hy2-sni <SNI>` | `acme` 同 `--hy2-domain`；`selfsigned` 为 `www.bing.com` | Hy2 TLS `serverName`、自签证书 SAN 及客户端 SNI |
| `--hy2-obfs <none\|salamander>` | `none` | 是否启用 Salamander QUIC 混淆（`salamander` 时自动生成 16 位密码写入 `finalmask.udp` 与输出链接/YAML） |
| `--reject-unknown-sni` | 关闭（向导 ACME 模式默认开启） | 在 Hy2 `tlsSettings` 中设置 `"rejectUnknownSni": true`，拒断未知 SNI 主动探测 |
| `--hop-range <START-END>` | `20000-40000` | 写入 `finalmask.quicParams.udpHop.ports` 及输出链接 `mport` |
| `--brutal-up <MBPS>` / `--brutal-down <MBPS>` | `200` / `200` | 服务端 `finalmask.quicParams.brutalUp` / `brutalDown`（自动格式化为 `"200 mbps"` 字符串） |
| `--client-up <MBPS>` / `--client-down <MBPS>` | `50` / `150` | 输出给客户端 / `subhub` 链接的 `upmbps` / `downmbps` 建议值 |
| `--show-links` | 关闭 | **纯只读模式**：读取当前 `/etc/x-ui/x-ui.db`，立即打印面板 SSH 隧道命令、`vless://`、`hysteria2://`、面板手拷补参提示与 Clash YAML，不做任何修改 |
| `--summary-file <PATH\|none>` | `/root/1key-3xui-summary.txt` | 实战模式下保存权限为 `600` 的部署摘要文件；传 `none` 禁用落盘 |
| `--dry-run` | 关闭 | 仅做探测与打印计划，不改动证书、数据库或摘要文件 |

**安全保障机制**：修改 `/etc/x-ui/x-ui.db` 前自动创建带时间戳的备份，生成完整 Xray 配置并先运行 `xray run -test` 严格校验 Schema；**仅校验通过才重启 `x-ui`**，失败自动回滚数据库！

#### Xray 26.x Hysteria2 `streamSettings` 关键 Schema（含 `rejectUnknownSni` 与可选 `salamander`）

> **铁律**：`brutalUp` 与 `brutalDown` 必须是带单位的字符串（如 `"200 mbps"`），绝不能写成纯数字 `200`！

```json
{
  "network": "hysteria",
  "security": "tls",
  "tlsSettings": {
    "serverName": "<SUBDOMAIN_OR_HY2_SNI>",
    "minVersion": "1.3",
    "maxVersion": "1.3",
    "alpn": ["h3"],
    "rejectUnknownSni": true,
    "certificates": [
      {
        "certificateFile": "/etc/x-ui/hy2.crt",
        "keyFile": "/etc/x-ui/hy2.key"
      }
    ]
  },
  "hysteriaSettings": {
    "version": 2
  },
  "finalmask": {
    "udp": [
      {
        "type": "salamander",
        "settings": {
          "password": "<OBFS_PASS>"
        }
      }
    ],
    "quicParams": {
      "congestion": "brutal",
      "brutalUp": "200 mbps",
      "brutalDown": "200 mbps",
      "maxIdleTimeout": 30,
      "keepAlivePeriod": 10,
      "udpHop": {
        "ports": "20000-40000"
      }
    }
  }
}
```

> 说明：仅当启用 `--hy2-obfs salamander` 时才会写入 `finalmask.udp`；未启用 `--reject-unknown-sni` 时 `rejectUnknownSni` 为 `false`。

### 3.6 `scripts/05-verify-vps.sh`（VPS 只读全面体检）

- **参数**：`--panel-port <PORT>`（可选，指定需核查的面板端口）、`--skip-speedtest`（跳过本机外网带宽测速，快速出结果）。
- **核心体检项与绿灯标准**：
  1. **系统与内核**：OS/RAM/Swap、`default_qdisc = fq`、`tcp_congestion_control = bbr`、按内存档位匹配的 `tcp_rmem/wmem`、`rmem_max/wmem_max = 16777216`、`tcp_notsent_lowat = 131072`、主网卡 `tc qdisc` 为 `fq` 且无持续增长 `dropped`；
  2. **防火墙与面板监听安全审计**：`nftables` 存在 `hy2_porthop`（`20000-40000 -> 443`）；若面板监听 `127.0.0.1` 判定 SSH 隧道安全绿灯，若监听 `0.0.0.0` 则审计 `xui_guard` 白名单状态；
  3. **3x-ui / Xray 与双协议核查**：`x-ui` 服务 `active (running)`、Xray 版本为预期锁定版本（默认 `26.6.27`）、`ss -tulnp` 同时可见 `tcp :443` 与 `udp :443`；
  4. **隐蔽性与特性核查**：实时探测当前配置的 Reality SNI（TLS 1.3 + ALPN `h2` + RTT），核对 `bin/config.json` 中 Hy2 的 `brutal`、`udpHop`、`salamander`（若启用）及 `rejectUnknownSni` 字段，检查 `/root/1key-3xui-summary.txt` 文件权限是否为 `600`；
  5. **本机出站与带宽基线**（未传 `--skip-speedtest` 时）：检测 IPv4/IPv6 出站连通与至 Vultr Tokyo / Cloudflare（带浏览器 UA）本机下载带宽，第一时间区分“VPS 机房问题”与“跨境线路拥塞”。

---

## 四、3x-ui Web UI 逐字段手工核对清单

通过 `ssh -L` 打开面板后，可按以下清单核对由 `1key.sh` 自动创建的两个 443 入站，或用于日后手动微调：

### 入站 A：TCP 443 — VLESS + Vision + Reality
- **备注**：`<PREFIX>-reality`
- **协议**：`vless` / **监听 IP**：留空 / **端口**：`443`
- **客户端**：随机 UUID，**Flow** 为 `xtls-rprx-vision`
- **传输（Transmission）**：`TCP (RAW)`
- **安全（Security）**：`Reality`
  - **Dest (Target)**：`<SELECTED_REALITY_SNI>:443`
  - **Server Names (SNI)**：`<SELECTED_REALITY_SNI>`
  - **uTLS (Fingerprint)**：`chrome`
  - **Private / Public Key**：X25519 密钥对
  - **ShortIds**：8–16 位十六进制随机串 / **SpiderX**：随机短路径
- **Sniffing**：开启，勾 `http`、`tls`、`quic`，开启 `Route Only`

### 入站 B：UDP 443 — Hysteria2 + Brutal + PortHop
- **备注**：`<PREFIX>-hy2`
- **协议**：`hysteria`（Version `2`）/ **监听 IP**：留空 / **端口**：`443`
- **客户端**：16 位以上随机高强度 `auth` 密码 `<HY2_PASS>`
- **传输（Transmission）**：`hysteria`
- **安全（Security）**：`TLS`
  - **ServerName**：Mode A 为 `<SUBDOMAIN>`；Mode B 为 `www.bing.com`（或自定义 `--hy2-sni`）
  - **Min/Max TLS Version**：`1.3` / `1.3`，**ALPN**：`h3`
  - **Reject Unknown SNI**：ACME 模式下勾选开启（`true`）
  - **证书路径**：公钥 `/etc/x-ui/hy2.crt`，私钥 `/etc/x-ui/hy2.key`
- **Finalmask**：
  - `quicParams.congestion`: `"brutal"`，`brutalUp`: `"200 mbps"`，`brutalDown`: `"200 mbps"`（必须为字符串），`maxIdleTimeout`: `30`，`keepAlivePeriod`: `10`，`udpHop.ports`: `"20000-40000"`；
  - 若启用了 Salamander：`finalmask.udp` 包含 `type: "salamander"` 与对应密码。

---

## 五、可选本地辅助工具（部署 VPS 无需使用）

`local/` 目录下的脚本仅用于本机（Windows / Python 3）进阶排障或辅助批量维护，**上线新 VPS 完全不必运行它们**：

### 5.1 `local/verify-local-ab.py`（本地绕过 Clash Verge TUN 的 A/B 测速）

当本机开着 Clash Verge `Meta` TUN 模式时，普通测速会被虚拟网卡劫持或套娃双重代理（详见 Pitfall 10）。本脚本自动识别物理网卡并注入 `interface-name` 绕过 TUN，直连测出 Reality vs Hysteria2 的 1s 粒度吞吐曲线与归零停顿秒数：

```powershell
# 离线自检
python .\local\verify-local-ab.py --self-test

# 4 线程 A/B 对比 + 固定 UDP 443 QoS 对照
python .\local\verify-local-ab.py `
  --reality-uri "vless://<REALITY_URI>" `
  --hy2-uri "hysteria2://<HY2_URI>" `
  --streams 4 --duration 12 `
  --test-fixed-udp

# Mode A ACME 证书：追加 --test-no-insecure 严格校验权威 CA 信任链
python .\local\verify-local-ab.py `
  --hy2-uri "hysteria2://<HY2_URI>" `
  --streams 4 --duration 12 `
  --test-no-insecure
```

- **主要参数**：`--reality-uri`、`--hy2-uri`、`--streams`（默认 `4`，附带 1 线程基线）、`--only-multi`、`--duration`（默认 `12`）、`--url`（默认 Vultr Tokyo 100MB 测速文件，带浏览器 UA）、`--nic`、`--mihomo`、`--test-fixed-udp`、`--test-no-insecure`、`--self-test`。
- **手机/桌面 Speedtest 选点警告**：切勿信任自动选中的超载节点 **`SpaceCore.pro Tokyo`**（底层超载 Contabo VPS，连东京本机直连都自带 +65–173 ms 延迟与 67–128 ms 抖动，见 Pitfall 9）；建议改选 **Rakuten Mobile Tokyo**、**FDCservers Tokyo**、**Vultr Tokyo** 或 **Cloudflare Speedtest**。

### 5.2 `local/build-subhub-links.py`（手工链接补参 & Clash YAML 转换）

当你后续从 3x-ui Web UI 手拷原始链接、或想快速修改 Brutal 带宽与跳跃参数时使用：

```powershell
# 离线自检
python .\local\build-subhub-links.py --self-test

# ACME 真证书（不加 --insecure）；自签证书请追加 --insecure
python .\local\build-subhub-links.py `
  --reality-uri "vless://<RAW_REALITY_URI>" `
  --hy2-uri "hysteria2://<RAW_HY2_URI>" `
  --mport 20000-40000 --hop-interval 30 `
  --up 50 --down 150 --remark "<ALIAS>" --yaml
```

- **主要参数**：`--hy2-uri`、`--reality-uri`、`--mport`（默认 `20000-40000`，传 `none` 可省略）、`--hop-interval`（默认 `30`）、`--up`（默认 `50`）、`--down`（默认 `150`）、`--insecure`、`--remark`、`--yaml`、`--self-test`。

### 5.3 `local/00-ssh-onboard.ps1`（Windows SSH 公钥与别名初始化）

若经常批量购入回收 IP 的 VPS、希望在 Windows PowerShell 5.1 中自动清旧 `known_hosts`、部署 Ed25519 公钥并写入 `~/.ssh/config` 别名时按需使用：

```powershell
.\local\00-ssh-onboard.ps1 -HostIp <VPS_IP> -Alias <ALIAS> -DryRun
.\local\00-ssh-onboard.ps1 -HostIp <VPS_IP> -Alias <ALIAS>
```

- **主要参数**：`-HostIp`（必填）、`-Alias`（必填）、`-User`（默认 `root`）、`-Port`（默认 `22`）、`-KeyPath`（默认 `$HOME\.ssh\id_ed25519`）、`-SkipKeyGen`、`-DryRun`。

---

## 六、上线验收检查单

- [ ] VPS 上执行 `1key.sh` 完成一键部署，`/usr/local/bin/1key-3xui` 快捷命令可用，`/root/1key-3xui-summary.txt` 存在且权限为 `600`
- [ ] `scripts/05-verify-vps.sh`（或菜单项 `3`）核心项全部绿灯：`fq` + `bbr`、自适应 `tcp_rmem/wmem`、`hy2_porthop`（`20000-40000 -> 443`）、Xray 锁定 `26.6.27`、TCP+UDP 443 共用监听、Reality SNI 为有效 TLS 1.3 + `h2`
- [ ] 默认面板监听 `127.0.0.1` 公网零暴露，按需运行 `ssh -L <PANEL_PORT>:127.0.0.1:<PANEL_PORT> root@<VPS_IP>` 可正常打开 Web 面板（若选模式 2，则确认公网直连超时、仅白名单 IP 可通）
- [ ] 将输出的 `vless://` 与 `hysteria2://` 链接粘贴进 `subhub` 刷新订阅后，客户端拉取的配置完整包含 `ports`、`up`、`down`（Mode A ACME 证书无 `skip-cert-verify` 且服务端开启 `rejectUnknownSni`）
- [ ] （可选）本地运行 `local/verify-local-ab.py` 验证无 `Zero-sec stalls`，且 Hysteria2 在跨境拥塞时段明显优于单连接 TCP
