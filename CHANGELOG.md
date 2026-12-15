# Changelog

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
