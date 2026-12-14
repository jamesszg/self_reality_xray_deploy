# Changelog

## v1.0.0 (2026-12-14)

首个正式大版本发布：完整实现单文件、零面板、单 443 端口全协议多节点自建与全生命周期运维闭环。

### 核心能力
- **Stage 0 入口自检与外部联动**：自动探测系统/架构/内存/磁盘/NTP/BBR/GitHub 连通性，两级依赖自动补齐；集成 `jamesszg/vps_optimize`（初始化与 BBR 优化）与 `jamesszg/SNI-TLS-test_forked`（REALITY 目标大站优选）实时 GitHub 单命令流，兼容 `curl ... | bash`（`/dev/tty` 交互）。
- **单 443 端口 Nginx `stream` 安全底座**：`ssl_preread` 无损 SNI 分流 + `proxy_protocol` 全链路透传 + 未知 SNI/裸 IP `ssl_reject_handshake on`（零证书泄露）+ 80 端口未知 Host `return 444` 防开放重定向；默认启用 `ec-384` ECC 证书与 DoH 公网 DNS 预检；保留 Xray 请求日志并将 `journald` 限制在 `50M / 3day`。
- **声明式 `nodes.json` 添加式节点构建器**：3 套快捷预设 + 9 种快捷模板 + 4 步自由搭配（`协议 × 传输 × 安全 × 特性`），内置组合兼容性校验器自动拒绝冲突/不支持组合；覆盖 `VLESS`/`VMess`/`Trojan`/`Hysteria2`、`TCP`/`XHTTP`/`WS`/`gRPC`/`QUIC`、`REALITY-self`/`REALITY-steal`/`TLS`、`Vision` 及可选后量子（`ML-KEM-768` / `ML-DSA-65`，含 `< 3500B` 证书链自动降级保护）。
- **Hysteria2 (UDP 443) 深度集成**：通过 `ssl-cert` 组与统一续期钩子共享 ECC 证书，独立 `127.0.0.1:8080` 内部伪装反代，强化 IPv4/IPv6/mapped-IPv6 ACL，二进制下载 SHA-256 校验与真实 UDP QUIC 端到端实测。
- **4 种去同质化伪装站**：反代精选真实站点（清洗 HTTP/2 冲突头 + 502 自动降级到本地工具页）、离线开发者工具站、自定义目录/Git 仓库、动态化极简博客。
- **全端交付与运维闭环（`srd` / `rd`）**：多用户管理、高熵路径静态聚合订阅、4 类客户端配置导出（URI/Base64、Xray JSON、Clash/Mihomo YAML 含显式 ALPN、sing-box JSON，严格零私钥）与终端二维码；提供 `srd node`、`srd update`（核心与 `geo*.dat` 安全热升级 + 失败自动回滚旧二进制）、`srd backup / restore`（支持 AES-256-CBC PBKDF2 加密与 `--apply` 一键无缝换机）及快照自动轮转。
