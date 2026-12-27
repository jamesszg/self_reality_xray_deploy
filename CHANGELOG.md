# Changelog

## v2.1.2 (2026-12-27)

兼容 **Xray-core `v26.12.22+`** Outbound 扁平化配置，并新增 **`srd` 从 GitHub 一键覆盖自更新能力**。

### 修复
- **适配 Xray-core `v26.12.22+` 客户端 Outbound Schema（`lib/export.sh`）**：
  - 上游 Xray `v26.12.22`（PR `#7505` / `#7599`）移除了 Outbound 中的旧版 `settings.vnext`（VLESS / VMess）与 `settings.servers`（Trojan）嵌套数组格式；
  - 将 `render_xray_node_client_json` 改为扁平化 `settings`（直接写入 `address`、`port`、`id`、`encryption` / `security`、`flow` / `password`），同时兼容 `25.x`~`26.11.9` 与 `26.12.22+`，一并恢复 `detect_client_auth_field` 检测与 `verify.sh` 全部 Xray E2E 自检。

### 新增
- **`srd` 自更新命令（`srd self-update` / `srd update self` / `srd update`，`lib/ops.sh`、`srd.sh`）**：
  - 支持直接从 GitHub（优先匹配最新版本标签/Release，API 受限时自动回退 `main/config.sh`；也支持 `--main` / `--ref <版本>`）拉取 `self_reality_xray_deploy.run`；
  - 下载后强制执行体积、`bash -n` 语法与内嵌 `PAYLOAD_SHA256` 校验，变更前自动快照状态，并通过 `exec` 覆盖安装到当前安装目录并幂等重部署（保留现有域名、节点、多用户与凭据；加 `--no-apply` 可仅刷新脚本不重跑部署，`--check` 仅检查版本）；
  - `srd update` / `srd update --check`（未指定单核心或 `--cores-only` 时）同步纳入 `srd` 工程自身版本检查与一键覆盖升级提示。

## v2.1.1 (2026-12-20)

完善 AnyTLS 节点全端 IP + 域名双版本导出与 `sing-box` 协议二维码支持。

### 优化与修复
- **AnyTLS 导出同时携带 IP 版与域名版（`lib/export.sh`）**：
  - URI / Base64（`links.txt` / `links.b64` / `srd show`）：对 AnyTLS 同步导出直连 IP 主链接（`anytls://<pass>@<IP>:<端口>/?sni=<AnyTLS域名>&insecure=0`）与 `-domain` 域名对照链接（仅在公网 IPv4 存在且与 SNI 不同时双出）；
  - Clash Verge / Mihomo YAML：将 IP 版放入 `Auto` 自动测速组与 `Proxy` 列表，同时保留 `-domain` 版供 `Proxy` 手动切换；
  - sing-box JSON：与 REALITY / Hysteria2 / TUIC / ShadowTLS 对齐，`server` 优先填写公网 IP 并保留 `tls.server_name` 为 AnyTLS 域名（无公网 IP 时回退到 SNI 域名）。
- **补全 `srd qr` 对 `sing-box` 协议链接支持（`lib/export.sh`）**：修复 `print_qr_codes` 正则漏匹配 `anytls://`、`tuic://` 与 `ss://` 的问题，`srd qr anytls` / `srd qr all` 可正常渲染全部核心二维码。
- **E2E 验证链路对齐（`verify.sh`）**：AnyTLS 自检优先经公网 IP（不可达时自动回退回环 `127.0.0.1`）实测连接，与客户端实际直连逻辑一致。

## v2.1.0 (2026-12-16)

新增分享链接/订阅节点统一别名头（`NODE_NAME_PREFIX`）交互配置与热修改命令。

### 新增
- **交互式别名头配置（`lib/settings.sh`、`config.sh`）**：在确认开始自动部署前，支持可选输入统一节点别名头（如 `myhk`，留空不加、`none` 清空），持久化保存在 `settings.env` 并随备份无缝迁移；非交互部署也支持环境变量 `NODE_NAME_PREFIX=...`。
- **全格式一致命名（`lib/export.sh`）**：所有分享链接（URI / Base64 / 二维码）、Clash Verge/Mihomo YAML 与 sing-box JSON 节点名称均自动统一前置 `<别名头>-`（如 `myhk-Reality-ani-com.hk`、`myhk-AnyTLS-...`、`myhk-TUIC5-...`）。
- **日常快捷命令（`srd prefix`）**：支持 `srd prefix <新前缀|none>` 随时修改或清空节点别名头并立即刷新全端导出与静态订阅。

## v2.0.1 (2026-12-16)

热修复交互式添加外部大站 REALITY / ShadowTLS 时因 Bash 局部变量遮蔽导致 `sni` 为空的问题。

### 修复
- **消除 `printf -v` 局部变量遮蔽（`lib/nodes.sh`）**：将 `_prompt_external_steal_sni`、`_prompt_standalone_adaptation`、`_prompt_anytls_node_flow`、`_prompt_tuic_node_flow`、`_prompt_shadowtls_node_flow` 内部局部变量统一改为双下划线前缀，修复调用方传入同名 `sni` 变量时无法回写导致 `nodes.json` 写入空 `sni` 与 `target: ":443"` 的问题。
- **空 SNI 与本机域名双重防呆**：`append_node_record` 拒绝为 `reality-steal` / `shadowtls` 写入空 SNI；`validate_node_combo` 同步拦截所有本机多 SAN 证书覆盖的本地 TLS 域名（含 AnyTLS 子域名）；`print_nodes_table` 对缺失 SNI 的外站节点显式标红提醒而不误显为主域名。

## v2.0.0 (2026-12-16)

重大架构升级：正式引入 **三引擎按需并存架构（Xray-core + Hysteria2 + sing-box）**，在不破坏单 443 `proxy_protocol` 与单套 ECC 证书的前提下完整接入 `sing-box` 核心与现代抗封协议。

### 核心新增
- **三引擎声明式编排（`lib/singbox.sh`、`templates/sing-box.service`）**：
  - `nodes.json` 扩展 `engine`（`xray` / `hy2` / `sing-box`，老配置缺省自动推断、100% 向后兼容）与 `ss_key`，双核默认 `xray`，Hysteria2 默认 `hy2`，按需自动下载（官方 GitHub Releases SHA-256 校验）并仅在存在对应节点时拉起 `sing-box.service`；
  - 服务端严格遵循 `sing-box 1.12–1.14+` 原生 Schema（`action: sniff / reject` 零废弃字段），内置 `sing-box check` 校验与失败自动回滚。
- **首批接入 3 大 `sing-box` 专属协议 + 可选 `sing-box REALITY`**：
  - **`AnyTLS`**：TCP TLS 抗长度/TLS-in-TLS 指纹填充；交互流优先引导填写专属子域名自动并入单套多 SAN ECC 证书并经 Nginx SNI 特判共用 443，留空则自动回退独立公网 TCP 端口（`2053/2083/2087/2096`）；
  - **`TUIC v5`**：QUIC + BBR 低延迟 UDP 协议；`UDP 443` 专属保留给 Hysteria2，额外 UDP 协议自动检测并分配可用独立 UDP 适配端口（`2053/2083/2087/2096/8443`），防火墙自动放行；
  - **`ShadowTLS v3 + Shadowsocks 2022 (2022-blake3-aes-128-gcm)`**：复用 `SNI-TLS-test_forked` 外站优选流，经 Nginx SNI 特判零损共用 443（同 SNI 冲突时可转独立端口），内层 SS-2022 仅绑定 `127.0.0.1` 通过内存 `detour` 转发。
- **Nginx `stream` 内部 PP 剥离桥（`lib/nginx.sh`）**：
  - 针对 `sing-box 1.6+` 移除 `proxy_protocol` 的约束，按需启用本机 `127.0.0.1:10499` PP 剥离桥接层：Xray 与伪装站 `8443` 零改动且继续保留真实源 IP，`sing-box` 共用 443 节点收到纯净原始 TCP 流；启用 `sing-box` 自偷 REALITY 时自动在 `127.0.0.1:8444` 暴露无 PP 伪装回落端点。
- **单套多 SAN ECC 证书与全链路运维闭环**：
  - `list_local_cert_domains()` 统一汇总主域名、CDN 子域名及 AnyTLS 子域名，仍仅维护一套 `/etc/nginx/ssl/<主域名>/{fullchain,privkey}.pem`，四服务共享 `ssl-cert` 组并由 `cert-reload.sh` 统一续期重载；热增 AnyTLS 子域名时自动扩展 SAN；
  - 全面打通 `anytls://` / `tuic://` / SIP002 `shadow-tls` 分享链接、Clash Verge/Mihomo YAML、sing-box JSON、多用户同步、`srd update singbox`、`srd log singbox`、`srd uninstall` 与 `verify.sh` 真实 `sing-box` E2E 代理实测。

## v1.2.0 (2026-12-16)

静态开发者工具伪装站（`tool` 模式，同时作为 `proxy` 模式 502 降级兜底页）新增纯浏览器离线二维码生成器。

### 新增
- **离线 ISO/IEC 18004 二维码生成器（`site/tool/index.html`）**：零外部 CDN 依赖、零数据上传，完整支持 Version 1~40（最高 2,953 字节 UTF-8，可直接生成常规与超长后量子分享链接二维码）；支持粘贴即实时生成、L/M/Q/H 容错切换（内容超限时自动降级容错）、尺寸选择、深色模式白底高对比静区、PNG 下载、复制图片与 `#qr` 锚点直达。

## v1.1.1 (2026-12-14)

热修复 Hysteria2 ACL 误拦截全部 IPv4 流量及自检残留输出问题。

### 修复
- **Hysteria2 私有地址 ACL 修复（`lib/hy2.sh`）**：移除 `reject(::ffff:0:0/96)`（Go `net.IPNet` 会将其归一化为 `0.0.0.0/0` 从而拒绝全部 IPv4 出站导致 `dial error: rejected`），改为精确拦截 `0.0.0.0/8`、`127.0.0.0/8`、`10.0.0.0/8`、`100.64.0.0/10`、`172.16.0.0/12`、`192.168.0.0/16`、`169.254.0.0/16`、`::/128`、`::1/128`、`fc00::/7`、`fe80::/10`（Go 匹配 IPv4 CIDR 时已自动覆盖 IPv4-mapped IPv6）。
- **端到端自检清理（`verify.sh`）**：每次 Xray / Hysteria2 E2E 测试前清空临时 `trace.txt` 与客户端日志，避免单节点失败时误显示上一个节点的出口 IP。

## v1.1.0 (2026-12-14)

新增「独立公网端口适配流」与三态组合兼容性校验，打通所有 Xray 合法协议组合的自由搭配、部署、导出与全链路自检。

### 新增与优化
- **三态组合兼容性校验器（`lib/nodes.sh`）**：清晰区分「协议/核心本质不支持」（硬拒绝，如 `Trojan+REALITY`、`Trojan+XHTTP`、`VMess+REALITY`、`WS+REALITY`、`Vision` 非 TCP 等）与「协议本身受 Xray 支持，但与单 443 复用架构冲突」（如 `Trojan+TCP+TLS`、`VLESS+TCP(Vision)+TLS`、`VMess+TCP+TLS` 或单 443 上已存在的同 SNI REALITY）。
- **独立公网端口适配交互流（`2053 / 2083 / 2087 / 2096`）**：遇到架构冲突组合时，明确告知冲突原因与适配方案，允许用户确认是否强制添加为独立公网端口节点（从 Cloudflare 兼容 HTTPS 端口池 `2053 / 2083 / 2087 / 2096` 随机分配空闲端口，也支持手填自定义端口）；同时为 `srd node add` 新增 `--standalone` 与 `--port <端口>` 参数。
- **Xray 直连监听 + 证书共享 + 抗探测与伪装回落**：
  - `xray.service` 加入 `SupplementaryGroups=ssl-cert` 与统一续期钩子 `cert-reload.sh` 自动感知重载，免改权限无缝复用本机 ECC 证书；
  - 独立 TLS 入站默认开启 `rejectUnknownSni: true`（裸 IP 或未知 SNI 拒握手不吐证书），经典 `VLESS/Trojan+TCP+TLS` 自动启用 `fallbacks → 127.0.0.1:8080` 伪装站回落（启用 `vlessenc` 时自动排除 `fallbacks` 防止与 Xray 冲突）；
  - 防火墙 `ensure_firewall`、安装预检 `preflight`、`srd status`、`srd reality list`、`srd update` 均完整覆盖独立端口监听与放行提醒。
- **全端导出与 E2E 自检全覆盖**：URI/Base64、Xray 客户端 JSON、Clash Verge/Mihomo YAML、sing-box JSON 与终端二维码无缝支持独立端口节点（自动附加 `-P<端口>` 防重名）；`verify.sh` 新增独立端口监听校验、浏览器伪装回落校验、未知 SNI 抗探测校验与真实端到端代理实测。

## v1.0.0 (2026-12-14)

首个正式大版本发布：完整实现单文件、零面板、单 443 端口全协议多节点自建与全生命周期运维闭环。

### 核心能力
- **Stage 0 入口自检与外部联动**：自动探测系统/架构/内存/磁盘/NTP/BBR/GitHub 连通性，两级依赖自动补齐；集成 `jamesszg/vps_optimize`（初始化与 BBR 优化）与 `jamesszg/SNI-TLS-test_forked`（REALITY 目标大站优选）实时 GitHub 单命令流，兼容 `curl ... | bash`（`/dev/tty` 交互）。
- **单 443 端口 Nginx `stream` 安全底座**：`ssl_preread` 无损 SNI 分流 + `proxy_protocol` 全链路透传 + 未知 SNI/裸 IP `ssl_reject_handshake on`（零证书泄露）+ 80 端口未知 Host `return 444` 防开放重定向；默认启用 `ec-384` ECC 证书与 DoH 公网 DNS 预检；保留 Xray 请求日志并将 `journald` 限制在 `50M / 3day`。
- **声明式 `nodes.json` 添加式节点构建器**：3 套快捷预设 + 9 种快捷模板 + 4 步自由搭配（`协议 × 传输 × 安全 × 特性`），内置组合兼容性校验器自动拒绝冲突/不支持组合；覆盖 `VLESS`/`VMess`/`Trojan`/`Hysteria2`、`TCP`/`XHTTP`/`WS`/`gRPC`/`QUIC`、`REALITY-self`/`REALITY-steal`/`TLS`、`Vision` 及可选后量子（`ML-KEM-768` / `ML-DSA-65`，含 `< 3500B` 证书链自动降级保护）。
- **Hysteria2 (UDP 443) 深度集成**：通过 `ssl-cert` 组与统一续期钩子共享 ECC 证书，独立 `127.0.0.1:8080` 内部伪装反代，强化 IPv4/IPv6/mapped-IPv6 ACL，二进制下载 SHA-256 校验与真实 UDP QUIC 端到端实测。
- **4 种去同质化伪装站**：反代精选真实站点（清洗 HTTP/2 冲突头 + 502 自动降级到本地工具页）、离线开发者工具站、自定义目录/Git 仓库、动态化极简博客。
- **全端交付与运维闭环（`srd` / `rd`）**：多用户管理、高熵路径静态聚合订阅、4 类客户端配置导出（URI/Base64、Xray JSON、Clash/Mihomo YAML 含显式 ALPN、sing-box JSON，严格零私钥）与终端二维码；提供 `srd node`、`srd update`（核心与 `geo*.dat` 安全热升级 + 失败自动回滚旧二进制）、`srd backup / restore`（支持 AES-256-CBC PBKDF2 加密与 `--apply` 一键无缝换机）及快照自动轮转。
