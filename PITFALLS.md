# 实战踩坑与排障手册（PITFALLS）

本手册汇总了新购 VPS 上线 `1key-3xui` 双协议（VLESS+Reality + Hysteria2）及东京普通 163 线路深度排障过程中**全部 11 个实测验证的真实深坑**。每个条目均按 **「现象 → 根因 → 实测硬证据 → 根治与预防」** 结构整理，排障时直接按现象检索，避免走弯路。

---

## 速查索引

| # | 典型症状 | 核心根因 | 一句话解法 |
| :-: | :--- | :--- | :--- |
| 1 | 1Panel / Nginx 反代面板报 `502 Bad Gateway` | 3x-ui 默认只监听 `127.0.0.1` | 优先改用默认 `127.0.0.1 + ssh -L`；确需反代时用 `--listen-all` + `xui-guard` 白名单 |
| 2 | SSH 连新 VPS 报 `REMOTE HOST IDENTIFICATION HAS CHANGED` | 回收 IP 的旧主机指纹残留在本地 `known_hosts` | `ssh-keygen -R <VPS_IP>`（或可选运行 `local/00-ssh-onboard.ps1`） |
| 3 | 写了 `/etc/sysctl.d/` 调优却不生效，或越调越慢 | 第三方 `tcp.sh`/`./box` 污染且 `/etc/sysctl.conf` 覆盖 `sysctl.d` | 禁跑野脚本；`01-sys-tune.sh` 自动注释 `/etc/sysctl.conf` 冲突项 |
| 4 | 1G 小内存 VPS 高丢包时 TCP 断流/丢乱序包 | 单连接 `16 MiB` 缓冲撞穿内核 `52.7 MiB` `tcp_mem` 压限墙 | `<= 1536 MiB` 机器自动限 `tcp_rmem/wmem` 为 `8 MiB` + `1 GiB Swap` |
| 5 | Mihomo / Clash Verge 报 `REALITY authentication failed` | Xray `>= 26.7.11` 启用 `minClientVer 26.3.27` + `X25519MLKEM768` | `03-install-3xui-xray.sh` 锁定 Xray `v26.6.27`，勿在面板随意点更新 |
| 6 | Clash Verge 中 Hysteria2 节点红字 `Error` 连不上 | 自签证书 + 3x-ui 不导出 `insecure=1` 导致校验失败 | 手拷补 `&insecure=1`；**根治用 `--hy2-cert-mode acme` 真证书** |
| 7 | 电信 Hysteria2 起步跑一下就归零 `0 KB/s` | 电信固定 UDP 443 五元组 QoS 突发限速 | `02-nftables-setup.sh` 启 `20000-40000 -> 443` 双栈端口跳跃 |
| 8 | Hy2 只有几 Mbps，或填 `down=200` 反被限速 | 缺 `up/down` 退回 BBR；或过激 Brutal 发包触发运营商限速 | 服务端 `finalmask.quicParams` 写 `"200 mbps"`；客户端调 `50 / 120-150` |
| 9 | ITDOG 全绿 / 凌晨 33 MB/s，下午只剩 28 Mbps + 127 ms 抖动 | 普通 163/Hytron 高峰丢包 15%–35% + `SpaceCore.pro` 超载测速点 | `05-verify-vps.sh` 区分机房与线路；换干净测速点；拥塞时段用 Hy2 |
| 10 | 本机测速延迟仅 `1 ms` 或结果失真/双重代理 | Clash Verge `Meta` TUN 劫持默认路由并嗅探改写 SNI | `local/verify-local-ab.py` 自动绑定物理网卡 `interface-name` 绕过 TUN |
| 11 | 上线一台新机流程繁琐、心智负担重；或 `curl \| bash` 跳过交互提问 | 强制本地初始化 + 两阶段跨机反代过度设计；管道占用 stdin 导致 `read` 吞行 | 回归 `1key.sh` + 默认 `127.0.0.1 + ssh -L`；优先 `bash <(curl ...)` 且交互统一读 `/dev/tty` |

---

## Pitfall 1：3x-ui 面板反代 `502 Bad Gateway`

- **现象**：在反代机（`<RELAY_IP>`）的 1Panel / Nginx 配置好 `http://<VPS_IP>:<PANEL_PORT>` 后，访问面板域名直接返回 `502 Bad Gateway`，但在 VPS 本机执行 `curl http://127.0.0.1:<PANEL_PORT>` 却正常。
- **根因**：3x-ui 监听地址（`listenIP`）配置为 `127.0.0.1` 时，内核只接受本机回环连接，来自反代机 `<RELAY_IP>` 的跨机 TCP SYN 被直接 `RST`（Connection Refused），Nginx 向上游建连失败即返回 `502`。
- **实测证据**：在 VPS 上执行 `ss -tlpn | grep <PANEL_PORT>` 看到绑定为 `127.0.0.1:<PANEL_PORT>` 而非 `0.0.0.0:<PANEL_PORT>` 或 `*:<PANEL_PORT>`；反代机 Nginx 错误日志出现 `connect() failed (111: Connection refused) while connecting to upstream`。
- **根治与预防**：
  1. **最简避坑（推荐默认）**：若面板仅自己低频管理，直接保留 `1key.sh` 默认的 **`127.0.0.1` + `ssh -L` 隧道**模式，根本无需架设跨机反代（详见 Pitfall 11）；
  2. **确需跨机反代时**：在 `1key-3xui` 菜单选 `6` → `2`（底层成对执行 `scripts/03-install-3xui-xray.sh --listen-all` 与 `scripts/02-nftables-setup.sh --panel-port <PANEL_PORT> --allow-ip <RELAY_IP>`），由 `/etc/nftables.d/xui-guard.conf` 在内核层只放行 `lo` 和 `<RELAY_IP>`，丢弃所有公网扫描；
  3. 不要在面板侧开启全局 Fail2ban 限流，避免把反代机 `<RELAY_IP>` 误封。

---

## Pitfall 2：回收 VPS 的 SSH `REMOTE HOST IDENTIFICATION HAS CHANGED`

- **现象**：新买一台便宜 VPS 或重装系统后，本地执行 `ssh root@<VPS_IP>` 直接被 OpenSSH 拒绝，满屏警告 `WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!` / `Host key verification failed`。
- **根因**：预算型 VPS 厂商的 IPv4 地址池高频回收复用，或你对同一 IP 重装了系统，导致服务端生成了全新的 SSH Host Key，而本地 `~/.ssh/known_hosts` 仍缓存着旧机器的指纹。
- **实测证据**：OpenSSH 客户端比对 `~/.ssh/known_hosts` 中 `<VPS_IP>`（或 `[<VPS_IP>]:<Port>`）行号报错并强制退出（退出码 `255`），阻断后续所有 `ssh` / `scp` 命令。
- **根治与预防**：
  - 本地直接执行 `ssh-keygen -R <VPS_IP>`（非 22 端口执行 `ssh-keygen -R "[<VPS_IP>]:<PORT>"`）清除旧指纹后即可正常登录；
  - 若你在 Windows 端习惯维护多台机器的 SSH 别名与 Ed25519 免密，也可选用 `.\local\00-ssh-onboard.ps1 -HostIp <VPS_IP> -Alias <ALIAS>` 自动清理指纹并写入 `~/.ssh/config`。

---

## Pitfall 3：第三方 `tcp.sh` / `./box` 负优化 + Debian `/etc/sysctl.conf` 静默覆盖

- **现象**：明明在 `/etc/sysctl.d/99-zzz-proxy-tune.conf` 里配好了 `fq`、`bbr` 和合理缓冲，重启或执行 `sysctl --system` 后，`sysctl` 查询出的生效值依然是旧参数（例如 `fq_pie`、`tcp_timestamps=0` 或超大 `tcp_rmem`）。
- **根因**：
  1. 网上老旧的 `tcp.sh` / `./box` 脚本常写入过时或有害参数（关掉 `tcp_timestamps`、把 `tcp_syn_retries` 缩到 1–2、乱换第三方魔改内核、使用 `fq_pie` 代替 BBR 最佳拍档 `fq`），且直接追加到 `/etc/sysctl.conf`；
  2. 在 Debian 12 中，`sysctl --system` 会先按字典序加载 `/etc/sysctl.d/*.conf`，**最后加载 `/etc/sysctl.conf`**（且 `/etc/sysctl.d/99-sysctl.conf` 软链指向它），导致 `/etc/sysctl.conf` 里的旧条目静默覆盖你在 `/etc/sysctl.d/` 中的所有精调配置！
- **实测证据**：执行 `sysctl --system` 可在输出末尾看到 `* Applying /etc/sysctl.conf ...` 排在 `/etc/sysctl.d/99-zzz-proxy-tune.conf` 之后；运行 `tc qdisc show dev <iface>` 可见仍停留在旧 qdisc（如 `fq_pie`）而非 `fq`。
- **根治与预防**：
  - **严禁**对新 VPS 运行来源不明的 `tcp.sh` / `./box` 调优或换核脚本（Debian 12+ 原生 6.1+ 内核自带 BBR + `fq` 已经足够优秀）；
  - 统一使用 `1key.sh`（内部调用 `scripts/01-sys-tune.sh`）：自动首次备份 `/etc/sysctl.conf` 并注释所有冲突旧键（`tcp_timestamps`、`tcp_syn_retries`、`tcp_synack_retries`、`tcp_rmem`、`tcp_wmem`、`rmem_max`、`wmem_max`、`default_qdisc`、`tcp_congestion_control`），写入 `/etc/sysctl.d/99-zzz-proxy-tune.conf` 后立即执行 `sysctl --system` 与 `tc qdisc replace dev <iface> root fq`；
  - 用 `scripts/05-verify-vps.sh`（或 `1key-3xui` 菜单 `3`）核对生效值而非只看配置文件。

---

## Pitfall 4：小内存 VPS（`<= 1G`）过大 `tcp_rmem/wmem` 撞穿 `tcp_mem` 压限墙

- **现象**：1G 内存（实际可用约 `960 MiB`）VPS 在闲时 0% 丢包跑满 500+ Mbps 一切正常，但进入跨境高丢包乱序场景后，内核 `nstat` 出现大量 `TCPMemoryPressures`、乱序队列裁剪（`PruneCalled` / `TCPOFODrop`）甚至接收窗口骤降。
- **根因**：Linux 内核按物理内存自动计算全局 `net.ipv4.tcp_mem`（单位为 4 KiB 页）。在 960 MiB 内存机器上，默认 `tcp_mem = 10110 13483 20220` 页，折算全局 TCP 内存阈值仅为 **39.5 MiB（low）/ 52.7 MiB（pressure 压限线）/ 79.0 MiB（hard cap）**。如果盲目把单连接 `tcp_rmem`/`tcp_wmem` 上限设到 `16 MiB` 或 `32 MiB`，高丢包时只需 3–4 条连接囤积乱序重传包就会撞破 `52.7 MiB` 压限墙，触发内核强行裁剪乱序队列并通告零窗口！
- **实测证据**（960 MiB 东京 KVM VPS 实测 `nstat -az`）：
  - 在 `tcp_rmem/wmem = 16 MiB` 下经历跨境 15%–35% 丢包后，累计记录到：`TcpExtTCPMemoryPressures = 22`（持续 `31,068 ms`）、`TcpExtPruneCalled = 11,397`、`TcpExtTCPOFODrop = 8,011`、`TcpExtTCPRcvQDrop = 2,489`、`TcpExtTCPWantZeroWindowAdv = 3,537`；
  - 而在本地 0% 丢包 500–711 Mbps 满载测速期间，`dMemP = 0`、`dPrune = 0`，证实正是高丢包乱序缓存叠加过大单连接上限所致。
- **根治与预防**：
  - `scripts/01-sys-tune.sh` 已内置**内存自适应档位**：
    - `RAM <= 1536 MiB`：`tcp_rmem`/`tcp_wmem` 上限收紧至 **`8 MiB`（`8388608`）**，留足安全余量，同时自动补建 **`1 GiB /swapfile`** 兜底内存尖峰；
    - `RAM > 1536 MiB`：`tcp_rmem`/`tcp_wmem` 上限放宽至 **`16 MiB`（`16777216`）**；
    - 无论内存大小，UDP 缓冲 `rmem_max`/`wmem_max` 保持 **`16 MiB`**（不占用 `tcp_mem`），且 `tcp_notsent_lowat = 131072`（128 KiB）。

---

## Pitfall 5：Xray `>= 26.7.11`（含 `26.11.9`）导致 Mihomo / Clash Verge `REALITY authentication failed`

- **现象**：3x-ui 刚装好或手点了面板里的“更新 Xray 核心”后，VPS 端口通畅、配置逐字核对无误，但 Clash Verge / Mihomo 客户端连 Reality 节点全部失败，日志报 `REALITY authentication failed` 或 TLS 握手直接断开。
- **根因**：Xray-core 从 **`v26.7.11`** 起（包括后续 `v26.11.9` 等新版）在 Reality 服务端抬高了客户端最低版本校验（`minClientVer 26.3.27`）并引入后量子混合密钥交换（`X25519MLKEM768`）；当前大量桌面与移动端基于 Mihomo（内置 Reality 客户端版本 `1.8.x`）的核心无法通过新门限握手校验。
- **实测证据**：同配置、同密钥、同 VPS 下，Xray `v26.11.9` 导致 Mihomo / Clash Verge 100% 握手失败；回退并锁定至 **`v26.6.27`** 后，VLESS+Vision+Reality 秒连，本地环回吞吐达 **513.1 Mbps**、闲时跨境实测跑满 **33.3 MB/s（~266 Mbps）**，且完整支持 Xray 26.x 的 Hysteria2 `finalmask.quicParams` Brutal。
- **根治与预防**：
  - `1key.sh`（底层 `scripts/03-install-3xui-xray.sh --xray-version v26.6.27`）默认安装并锁定 Xray `v26.6.27`（自动备份原二进制至 `/usr/local/x-ui/bin/xray-linux-<arch>.bak-<oldver>`），日后亦可随时通过 `1key-3xui` 菜单 `5` 切换；
  - **操作纪律**：不要在 3x-ui Web UI 随意升级 Xray 核心；升级前必须先确认你使用的 Mihomo / Clash Verge / iOS 客户端已正式支持目标 Xray 版本的 Reality 协议变更。

---

## Pitfall 6：Clash Verge 中 Hysteria2 节点红字 `Error`

- **现象**：服务端 `ss -ulnp` 确认 `udp :443` 正常监听，环回测速也完全健康，但导入 3x-ui 导出的 `hysteria2://` 链接到 Clash Verge / `subhub` 后，节点检测直接红字 `Error` 或无延迟。
- **根因**：
  1. 自签证书（Mode B，`/etc/x-ui/hy2.crt`）不被系统 CA 信任；
  2. **3x-ui v3.12.0 导出的 `hysteria2://` 链接永远不会自动附加 `insecure=1`**，导致 Mihomo / Clash Verge 生成的代理配置里缺少 `skip-cert-verify: true`，TLS 1.3 握手阶段直接拒绝证书并报 `Error`！
- **实测证据**：
  - 在 VPS 本机环回测试中，Xray `v26.6.27` Hysteria2 稳定跑出 **154.1–207.1 Mbps**（`0` UDP 错误）；
  - 核查 3x-ui 导出 URI，仅含 `?alpn=h3&security=tls&sni=www.bing.com`，缺失 `insecure=1`；补齐 `insecure=1`（或改用 Let's Encrypt 真证书）后红字立刻消失。
- **根治与预防**：
  - **终极根治（强烈推荐）**：利用空闲的 TCP 80 端口，部署时（或通过 `1key-3xui` 菜单 `4`）采用 **Mode A ACME 真证书**（`scripts/04-provision-dual-nodes.sh --hy2-cert-mode acme --hy2-domain <SUBDOMAIN> --reject-unknown-sni`），彻底消灭 `insecure=1`；
  - **自签过渡方案（Mode B）**：直接使用 `1key.sh` / `04-provision-dual-nodes.sh --show-links` 输出的满参数链接（已自动附带 `insecure=1`）；若后续从 3x-ui 面板手拷新用户链接，务必在末尾补 `&insecure=1`（或经 `local/build-subhub-links.py --insecure` 转换）。

---

## Pitfall 7：电信固定 UDP 443 起步即归零（`0 KB/s`）

- **现象**：中国电信宽带 / 4G/5G 使用 Hysteria2 节点时，打开网页或测速前 2–4 秒能起一点速度，随后速度迅速坍塌甚至卡死归零（`0 KB/s`），但切换同一台机器的 TCP Reality 仍可正常传输。
- **根因**：中国电信（`AS4134` 及省级宽带出口）对**固定目的端口 UDP 443** 的长流存在极严苛的 QoS / 突发限速器（Burst Policer）：允许短暂小包通过，一旦持续发包即对该固定五元组大幅丢包或直接黑洞化；叠加高峰期 15%–35% 基础丢包后，固定 UDP 443 基本不可用。
- **实测证据**（东京 163 案例，固定 UDP 443 vs 环回基线）：
  - **先排除 Xray 与宿主机故障**：VPS 环回 `127.0.0.1:443` 实测 Hy2 达 **154.1–207.1 Mbps**，`nstat` UDP 错误数 `UdpInErrors = UdpRcvbufErrors = UdpSndbufErrors = 0`，`nftables` 无拦截；
  - **跨境固定 UDP 443 呈现教科书式阶梯衰减**：秒级速率曲线 `2s: 1.94 → 3s: 2.06 → 4s: 1.94 → 5s: 0.77 → 10s: 0.51 → 22s: 0.39 Mbps`（平均仅 **`0.74 Mbps`**）；8 线程共用单条固定 UDP 443 时，实测 `UDP_in/UDP_out` 收发比跌至 **`19%–24%`**，吞吐仅 **`3.88 Mbps`**（不到同刻 8 线程 TCP 的三分之一）。
- **根治与预防**：
  1. `1key.sh` 默认通过 `scripts/02-nftables-setup.sh --hop-range 20000-40000 --hy2-port 443`，用双栈 `nftables` 把 `udp dport 20000-40000` 全部重定向到 `:443`；
  2. `scripts/04-provision-dual-nodes.sh` 同步写入 `finalmask.quicParams.udpHop.ports = "20000-40000"`，并在输出链接中携带 `mport=20000-40000`，客户端默认每 30 秒换端口打破单五元组限速器；
  3. 极端干扰环境下还可叠加 `--hy2-obfs salamander` QUIC 混淆；需要直观复核固定 443 与端口跳跃差距时，可选用 `local/verify-local-ab.py --test-fixed-udp`。

---

## Pitfall 8：Hy2 客户端缺 `up/down` 退回 BBR + `down=200` 过激反被限速

- **现象**：开启端口跳跃后，Hysteria2 速度依然只有几 Mbps（和单线程 TCP 差不多）；或者把客户端 `down` 一股脑拉到 `200` / `500` 后，反而出现剧烈掉速、断流。
- **根因（两个极端都会翻车）**：
  1. **缺省退化（速度断崖下跌）**：
     - **客户端侧**：3x-ui v3.12.0 **永远不会**在导出链接里写 `upmbps`/`downmbps`；客户端不声明带宽时，Hysteria2 协议规定**强制禁用 Brutal 并退回普通 BBR**，在 15%–35% 丢包下 BBR 窗口被压死在 1–3 Mbps！
     - **服务端侧**：Xray 26.x 中，若未配置 `streamSettings.finalmask.quicParams`（或把 `brutalUp`/`brutalDown` 错写成整数而非 `"200 mbps"` 字符串），服务端 `brutalUp = 0` 会拒绝客户端的 Brutal 请求，哪怕客户端填了 `500` 也会被强制降级回 BBR！
  2. **过激发包（反触发限速）**：Brutal 的抗丢包原理是按 `目标速率 / (1 - 丢包率)` 强行放大发包。在 25%–35% 丢包的拥塞 163 线路上，如果客户端盲填 `down=200` 甚至 `500`，服务端实际瞬时发包会冲向 `270–310+ Mbps`，瞬间撞上运营商 UDP 出口限速阀值，引发连锁丢包甚至限速锁死。
- **实测证据**（东京 163 拥塞时段实测）：
  - **客户端缺 `up/down` 退回 BBR vs 启用 Brutal**：同时间同节点 4 线程测速，**Brutal 实测 `55.7 Mbps`，去掉 `up/down` 退回 BBR 后暴跌至 `3.6 Mbps`**（差距超过 **15 倍**！）；
  - **服务端缺 `finalmask.quicParams` 实证**：哪怕客户端强填 `up=100 / down=500` 跑 8 线程，服务端每秒只发出约 `400–480` 个 UDP 包，吞吐被锁死在 **`3.30 Mbps`**；
  - **客户端 `down` 档位对比**：在 15%–35% 丢包 163 线路上，`down=200` 易触发运营商突发限速与抖动，收至 **`up=50` / `down=120–150`** 反而稳态吞吐更高、零停顿。
- **根治与预防**：
  - 服务端通过 `scripts/04-provision-dual-nodes.sh --brutal-up 200 --brutal-down 200` 正确写入 `finalmask.quicParams`（**确认 JSON 里是 `"200 mbps"` 字符串**，并经 `xray run -test` 校验）；
  - 客户端订阅直接使用 `1key.sh` / `04` 输出的满参数链接（默认 `--client-up 50 --client-down 150`，极度拥塞 163 晚高峰可下调至 `120`）；若以后从 3x-ui 面板手拷新用户链接，记得末尾补 `&upmbps=50&downmbps=150`。

---

## Pitfall 9：“ITDOG 全绿 / 凌晨跑满 33 MB/s，下午却拉胯”的真相

- **现象**：同一台东京 VPS，ITDOG 全国 Ping 一片绿（44–81 ms），早上 06:45 实测能跑满 **33.3 MB/s（~266 Mbps）**；到了下午 14:30 或晚高峰，手机 Speedtest 却掉到 **28 Mbps**、延迟飙到 **264–306 ms**、抖动高达 **127 ms**——很容易让人误以为“VPS 超流量被限速了”或“早上的 sysctl 调优把机器调坏了”。
- **根因（双重叠加，与 VPS 本机和 sysctl 完全无关）**：
  1. **普通东京 BGP / Hytron → 中国电信 163（`AS4134`）昼夜拥塞落差**：无 CN2 GIA / CMIN2 优化的普通东京国际出口，在凌晨闲时丢包接近 0%（直连海缆约 60–80 ms，轻松跑满 260+ Mbps）；而午后与晚高峰电信 163 国际出口严重拥塞，**丢包率飙升至 15%–35%**，大量重传和乱序会把 TCP BBR 单连接压到 1.5–3 Mbps。ITDOG 只发极稀疏的空载 ICMP Ping，**完全掩盖了高负载下的真实丢包和 TCP RTT 膨胀**！
  2. **Speedtest 自动选到了严重超载的 `SpaceCore.pro Tokyo` 测速点**：该测速点底层是超载的 Contabo VPS，它自身就额外贡献了 **+65–173 ms 延迟与 67–128 ms 抖动**！
- **实测证据**（东京 163 案例，同分钟交叉实测）：
  - **证伪 VPS 限速与 sysctl 锅**：在已跑完 >10 GiB 流量后的同一时刻，VPS 本机本地测速依然高达 **514–637 Mbps（Cloudflare IPv6）/ 619 Mbps（Cloudflare IPv4）/ 507 Mbps（Vultr Tokyo）/ 711 Mbps 上传**，本地 ping `1.1.1.1` 为 `1.13 ms / 0% 丢包`，CPU 空闲 steal `0%`，`eth0` 与 `fq` 均 `0` 丢包；环回 VLESS+Reality 达 **513.1 Mbps**。
  - **三网同分钟回程实测对比（铁证）**：从同一台 VPS 在午后同一分钟 Ping 三大运营商——**中国联通 `AS4837` = `0%` 丢包（57.6 ms，抖动 0.45 ms）**、**上海移动 = `0%` 丢包（63.2 ms，抖动 0.065 ms）**，而**中国电信 163 国际出口与核心节点 = `15%–35%` 丢包**（`202.97.*` 最高 35% 丢包）；本机直连 VPS 的 TCP `:22` 10 次建连中有 5 次触发 1 秒 SYN/Banner RTO，VPS 侧 `ss -ti` 实测 `:443` 重传率 `10%–49%`、乱序 `15–300`、负载 RTT 从 `62–80 ms` 膨胀至 `99–202 ms`。
  - **抓获 `SpaceCore.pro Tokyo` 测速点伪证**：从**东京机房本机**直测 `tyo.st.spacecore.pro`，IPv6 平均延迟竟高达 **`172.9 ms`（最大 `375.4 ms`，抖动 `127.9 ms`）**，IPv4 平均 **`65.4–86.7 ms`（抖动 `66.7–83.8 ms`）**；而同机房直测 FDC Tokyo 仅 **`0.33 ms`**、Rakuten Tokyo 仅 **`4.09 ms`**！账面完全闭合：`100–200 ms`（拥塞 163）+ `65–173 ms`（超载 SpaceCore）≈ **`264–306 ms` 与 `127 ms` 抖动**！
- **根治与预防**：
  1. 怀疑掉速时，先跑 `1key-3xui` 菜单 `3`（`scripts/05-verify-vps.sh`）验证 VPS 自身本地带宽（脚本固定测 Vultr Tokyo + Cloudflare 带浏览器 UA，绝不使用 SpaceCore），第一时间把“机器问题”和“跨境线路问题”切割干净；
  2. 手机/桌面跑 Speedtest 时**手动避开 `SpaceCore.pro`**，改选 Rakuten Tokyo、FDC Tokyo 或 Cloudflare Speedtest；
  3. **软件层最大解**：拥塞时段切换配置完善的 **Hysteria2（PortHop `20000-40000` + Brutal `50/150`）** 扛住 15%–35% 丢包；
  4. **硬件/线路边界认知**：软件调优无法消灭 163 骨干网物理拥塞；若要求电信全天候低抖动百兆体验，只能换联通/移动宽带或升级 CN2 GIA / CMIN2 / IEPL 线路。

---

## Pitfall 10：本机测试被 Clash Verge `Meta` TUN 劫持

- **现象**：在 Windows 本机跑直连连通性测试或用临时 Mihomo 跑 A/B 测速时，出现两种诡异结果：
  1. 直连测 VPS `:443` 的 TCP 握手延迟只有离谱的 **`1.1 ms`**（跨海直连绝不可能 1 ms）；
  2. 测试流量被宿主正在运行的 Clash Verge 截走，SNI 嗅探改写了目标或套娃进了另一条代理（双重代理），测出来的速度与延迟完全失真。
- **根因**：Clash Verge 开启 TUN 模式后，会在系统创建 `Meta` 虚拟网卡（常见网关 `198.18.0.1/2`）并插入优先级高于物理 Wi-Fi / 有线网卡的 `0.0.0.0/0` 默认路由。本机所有未显式绑定物理网卡的出站连接都会先落入 `Meta` TUN：SYN 包在本地内核/TUN 层被瞬间代理应答（所以只有 1.1 ms），后续流量则按 Clash Verge 现有规则与 SNI 嗅探路由转发。
- **实测证据**：在 Windows 执行 `Find-NetRoute -RemoteIPAddress <VPS_IP>` 可见选路接口为 `Meta`（`198.18.0.2`）而非物理网卡 `WLAN` / `Ethernet`；对 `<VPS_IP>:443` 的裸 TCP 建连 15/15 次全在 `1.1 ms` 内返回，而真实跨境物理链路往返至少 60–90 ms。
- **根治与预防**：
  - 本地 A/B 验收**始终使用 `local/verify-local-ab.py`**——脚本会自动扫描网卡列表、过滤掉 `Meta|Clash|Loopback|vEthernet|WSL|Tailscale|WireGuard` 等虚拟接口，并在临时 Mihomo 配置中强制注入 `interface-name: <物理网卡名>`，彻底绕过系统 TUN 劫持；
  - 若宿主机有多张物理网卡（如同时接有线和 Wi-Fi），可显式传参 `--nic "WLAN"` 或 `--nic "Ethernet"` 指定测试出口。

---

## Pitfall 11：过度设计（强制本地 SSH 初始化 + 两阶段 1Panel 反代）增加运维心智负担

- **现象**：
  1. 买来一台全新 VPS 上线双协议节点，本应 2–3 分钟搞定；如果把 Windows 端 SSH 密钥初始化脚本、本地手工 `scp` 多份脚本、以及跨机 1Panel/Nginx 两阶段反代与白名单同步都绑死在必经主路径里，每开一台新机都要在本地终端、反代中转机、目标 VPS 三端反复横跳，极易漏步或卡在反代配置上；
  2. 此外，把交互式一键脚本直接用 `curl -fsSL <URL> | bash` 管道执行时，常出现菜单与提问瞬间全被跳过、输入错乱或脚本直接退出的经典故障。
- **根因**：
  1. **管理面频率与架构错配**：个人自用 3x-ui 面板属于极低频管理面（建机完成把链接丢进 `subhub` 后，几周甚至几个月都不会打开一次）。为低频管理面硬上跨机 1Panel/Nginx 反代，不仅多维护一条域名/证书/反代链路，还人为制造了 `listenIP` 不匹配 `502`（Pitfall 1）和防火墙白名单联动复杂度；
  2. **管道占用标准输入（stdin fd 0）**：执行 `curl ... | bash` 时，`bash` 的标准输入连接到 `curl` 的 stdout（脚本源码本身），脚本里普通的 `read` 命令（以及 3x-ui 交互安装脚本）会直接把剩余脚本代码当成用户输入吞掉，或读到 EOF 直接跳过提问！
- **实测证据**：
  - 在全新 VPS 真机全流程实测中，手动 SSH 登录后直接运行单入口 `1key.sh`，全程一路回车即可在 2–3 分钟内端到端完成内核调优、3x-ui 安装、Xray `v26.6.27` 锁版、端口跳跃、Reality 自动优选 SNI + Hysteria2 双协议上线与体检；
  - 面板默认监听 `127.0.0.1` 时，VPS 侧 `ss -tlpn` 确认无任何公网端口暴露；需要进面板时直接复制 `/root/1key-3xui-summary.txt` 中的 `ssh -L <PANEL_PORT>:127.0.0.1:<PANEL_PORT> root@<VPS_IP>` 即可加密直达；
  - 对比 `curl ... | bash`（不重定向 stdin 时交互 `read` 被管道吞掉）与进程替换 `bash <(curl -fsSL ...)` 叠加脚本内显式 `</dev/tty`，后者在交互向导与 3x-ui 子安装器中均能稳定等待并接收真实终端按键输入。
- **根治与预防**：
  1. **主路径极简化**：以服务端单入口 **`1key.sh`**（装后常驻 `/usr/local/bin/1key-3xui`）为核心，面板默认 **`127.0.0.1` + `ssh -L`** 隧道访问，彻底摆脱强制跨机反代；确需反代或公网直连时再在向导或 `1key-3xui` 菜单项 `6` 按需切换；
  2. **本地脚本全部降级为可选**：`local/00-ssh-onboard.ps1`、`local/build-subhub-links.py`、`local/verify-local-ab.py` 定位为可选本地辅助工具，绝不作为上线 VPS 的前置依赖；
  3. **`curl | bash` 交互输入铁律**：启动命令优先推荐进程替换 `bash <(curl -fsSL ...)`，且在 `1key.sh` 中所有 `read` 与调用交互式子脚本（如 `03-install-3xui-xray.sh` 内的 3x-ui 安装器）均显式判断可读 `/dev/tty` 并使用 `</dev/tty` 重定向，彻底杜绝管道吞输入。

---

## Pitfall 12：3x-ui v3.12.0+ 全新空库写 SQLite 漏同步 `clients` + `client_inbounds` 表导致 `clients: []`

- **现象**：在全新安装的 3x-ui `v3.12.0` 空库上通过脚本往 `inbounds` 和 `client_traffics` 插入 VLESS+Reality 与 Hysteria2 入站后，`x-ui` 正常启动且 `xray run -test` 通过，但 `05-verify-vps.sh` 报错 `VLESS:443 missing reality security or xtls-rprx-vision flow (flows=[])`，实查 `/usr/local/x-ui/bin/config.json` 发现两条入站的 `clients` 数组均为 `[]`（0 个生效用户）。
- **根因**：3x-ui `v3.12.0` 将客户端数据从旧版单表 `inbounds.settings.clients` JSON 规范化拆分到了独立关系表 **`clients`** 与关联表 **`client_inbounds`**（含 `flow_override`）。生成运行时 `bin/config.json` 时，3x-ui 以 `clients JOIN client_inbounds` 为准；此前在老机（面板手点建过节点）上因这两张表已有记录而未暴露。
- **根治与预防**：
  - `scripts/04-provision-dual-nodes.sh` 已内置 `upsert_v3_client_records()`，按 `PRAGMA table_info` 幂等同步写入 `clients` + `client_inbounds`（VLESS 写入 `flow_override="xtls-rprx-vision"`），并在 `systemctl restart x-ui` 后二次强校验 `bin/config.json` 中两条入站均存在活跃客户端；
  - `scripts/05-verify-vps.sh` 同步对 VLESS 与 Hysteria2 双方均做活跃客户端数量断言。

---

## Pitfall 13：建站机（1Panel / OpenResty / Nginx）`TCP :443` 冲突与 1Panel 防火墙串显进程名

- **现象**：在已跑 1Panel 建站/反代（`openresty` 占用 `TCP :443`）的 VPS 上部署双 443 节点时，Xray 因 `TCP :443` `address already in use` 启动失败，顺带导致 `UDP :443` 也未能监听；此外，1Panel 防火墙列表在放行 `udp 443` 后界面仍显示 `已使用 (openresty)` 易造成误判。
- **根因**：
  1. 同一端口下 `TCP :443` 不能同时由 `openresty` 和 `xray` 绑定；Xray 任一入站绑定失败会导致整个进程退出，连带拖挂原本空闲的 `UDP :443`；
  2. 1Panel 防火墙 UI 按端口号查询占用进程，未严格隔离 TCP 与 UDP，因此把占用 `TCP :443` 的 `(openresty)` 显示在了 `udp 443` 旁。
- **根治与预防**：
  - `1key.sh` 已内置 `detect_port_conflict`，检测到 `TCP :443`（或 `UDP :443`）被非 `xray` 进程占用时，自动提醒并引导为 Reality 改用独立空闲端口（默认建议 `8443` / `2443`），**零影响现有网站**，而 `UDP :443` 可继续留给 Hy2（若未启用 HTTP/3）；
  - `scripts/04-provision-dual-nodes.sh` 支持 `--reality-port` / `--hy2-port`；`scripts/05-verify-vps.sh` 自动识别实际配置端口并强制核验监听进程包含 `xray`（若被 `openresty` 占用直接报 `[FAIL]` 而非假绿）；
  - 核查真实占用一律以 `ss -tulnp | grep -E ':443|:<PORT>|xray'` 为准，且别忘了在 1Panel/云商防火墙同时放行自定义 Reality TCP 端口与 Hy2 UDP 跳跃范围 `20000-40000`。

---

## Pitfall 14：云商强制防火墙拦 UDP 与高防机误杀 Brutal 源 IP

- **现象**：
  1. 机内 `iptables`/`nftables` 全 `ACCEPT`、Xray 监听 `UDP *:443` 正常，但所有客户端连 Hy2 全部 `Timeout`（而非证书 `Error`），跨国发 UDP 测试包时 VPS 内核 `/proc/net/snmp` `Udp: InDatagrams` 纹丝不动（收到 `0` 个包）；
  2. 云商防火墙放行 `UDP 443` 与 `UDP 20000-40000` 后刚跑两轮高并发 Hysteria2 Brutal 测速，几分钟内整台 VPS 对当前家宽 IP 全协议（`TCP 22` / `443` / `UDP` / `ICMP`）彻底超时，但从海外跳板机连 VPS 依然正常且 VPS 反 ping 国内其他电信网关 `0%` 丢包。
- **根因**：
  1. 部分云商（尤其带强制安全组/高防的 PA/BGP 机型）默认白名单只放行 `TCP 22/80/443`，完全丢弃入站 UDP；
  2. 带上游 Anti-DDoS 清洗的高防机房在看到单个海外源 IP 短时间内向 UDP 高位端口突发射包（Brutal 测速几秒数万 UDP 包）时，极易误判为 UDP Flood 攻击，自动把该源 IP 拉入临时清洗黑洞（15–60 分钟）。
- **根治与预防**：
  - 出现 Hy2 `Timeout` 且机内防火墙无拦截时，第一时间核查云商控制台安全组是否放行 `UDP 443` 与 `UDP 20000-40000`，并用 `/proc/net/snmp` 对比发包前后 `InDatagrams` 是否递增；
  - 出现“测速后整机对家宽失联”时，用**手机关 Wi-Fi 切 4G/5G** 10 秒立判：4G/5G 秒通即为高防临时拉黑家宽源 IP（等解封或光猫重拨换 IP）；在这类带清洗且 TCP 回程本就低丢包的高防机上，主力优先用 **VLESS+Reality（TCP）**，Hy2 客户端 `down` 调温和（`80–100 Mbps`）避免连续狂跑多线程 Brutal 测速。
