# self_reality_xray_deploy

在全新的 Debian / Ubuntu VPS 上，通过**单个自解压脚本**从 0 交互式完成：
1. **Stage 0 入口自检与基础依赖自动补齐**（系统/架构/内存/磁盘/NTP/BBR/GitHub 连通性检测，自动补装缺失依赖）；
2. **Stage 1 可选一键 VPS 初始化与 BBR 优化**（在线调用 [jamesszg/vps_optimize](https://github.com/jamesszg/vps_optimize) GitHub 单命令流）；
3. **Stage 2 交互式多协议方案与伪装站向导**：
   - **单 443 端口全协议矩阵**（预设一键选或自定义逐项勾选）：
     - `VLESS + TCP(Vision) + REALITY`（自偷主力 + 可选 `SNI-TLS-test_forked` 优选 1~2 个外部大站）
     - `Hysteria2`（UDP 443 QUIC 晚高峰提速，与 TCP 443 零冲突，共享 ECC 证书 + `127.0.0.1:8080` 内部伪装反代）
     - `VLESS + XHTTP + TLS`（Xray 新一代传输，支持独立 CDN 子域名套 Cloudflare 代理复活）
     - `VLESS / VMess + WebSocket + TLS`（广泛兼容 CDN 兜底）
     - `Trojan + WebSocket + TLS`（支持 CDN、四端兼容）
     - **可选后量子实验项**：`ML-DSA-65` 签名 / `VLESS Encryption (ML-KEM-768)`（默认关闭，保护 Shadowrocket/Clash/sing-box 全端兼容）
   - **4 种去同质化伪装站模式**：反代精选真实站点（文档/博客/公版名著库 + 502 自动降级到本地页）、纯静态开发者工具站、自定义目录/Git 仓库、动态化极简博客；
   - **多用户管理 + 可选高熵路径静态聚合订阅 + 4 类客户端一键导出（v2rayN / Shadowrocket / Clash Verge(Mihomo) / sing-box）与终端二维码**。

## 单文件一键部署

### 方式一：GitHub 单命令直接下载运行（推荐）

```bash
curl -fsSL https://raw.githubusercontent.com/jamesszg/self_reality_xray_deploy/main/dist/self_reality_xray_deploy.run -o /root/self_reality_xray_deploy.run && chmod +x /root/self_reality_xray_deploy.run && bash /root/self_reality_xray_deploy.run
```

### 方式二：管道直接运行（已兼容 `/dev/tty` 交互）

```bash
curl -fsSL https://raw.githubusercontent.com/jamesszg/self_reality_xray_deploy/main/dist/self_reality_xray_deploy.run | bash
```

### 非交互自动化部署

```bash
curl -fsSL https://raw.githubusercontent.com/jamesszg/self_reality_xray_deploy/main/dist/self_reality_xray_deploy.run -o /root/self_reality_xray_deploy.run && DOMAIN=node1.example.com ENABLE_HY2=1 ENABLE_XHTTP=1 bash /root/self_reality_xray_deploy.run --yes
```

## 单 443 端口全协议架构

```text
Internet
  ├── TCP :443 ──▶ Nginx stream (ssl_preread + proxy_protocol，不解密 TLS)
  │                  ├── SNI = 主域名        ──▶ Xray 127.0.0.1:10443 (自偷 REALITY, xver=1)
  │                  │                             └── 普通 TLS 回落 ──▶ Nginx 127.0.0.1:8443
  │                  ├── SNI = CDN 子域名    ──▶ Nginx 127.0.0.1:8443 (直连/Cloudflare CDN)
  │                  │                             ├── /              ──▶ 伪装站（反代 + 502 本地降级）
  │                  │                             ├── /<xhttp_path>  ──▶ Xray XHTTP (:10451)
  │                  │                             ├── /<ws_path>     ──▶ Xray VLESS/VMess WS (:10452)
  │                  │                             ├── /<trojan_path> ──▶ Xray Trojan WS (:10453)
  │                  │                             └── /<sub_token>/  ──▶ 可选静态聚合订阅
  │                  ├── SNI = 优选大站 1..N ──▶ Xray 127.0.0.1:10444+ (外部大站 REALITY, xver=0)
  │                  └── 裸 IP / 未知 SNI    ──▶ Nginx 127.0.0.1:8443 (ssl_reject_handshake on，绝不吐证书)
  ├── UDP :443 ──▶ Hysteria2（ssl-cert 共享 ECC 证书，普通 HTTP/3 探测反代 → 127.0.0.1:8080 伪装站）
  └── TCP :80  ──▶ Nginx HTTP（仅主/CDN 域名响应 ACME 验证与固定跳转，未知 Host/裸 IP 直接 444）
```

## 日常运维命令（`srd` / `rd`）

| 命令 | 作用 |
| --- | --- |
| `srd status` | 一览服务、TCP/UDP 监听、BBR、证书天数、协议栈、伪装站与用户数 |
| `srd show [用户]` | 打印全部启用协议的分享链接与静态订阅地址（**不含服务端私钥**） |
| `srd qr [ip\|domain\|all\|<关键词>] [用户]` | 终端输出手机扫码二维码（超长后量子链接自动友好提示） |
| `srd export [all\|uri\|b64\|xray\|xhttp\|clash\|singbox] [用户]` | 一键导出 4 类客户端完整配置 |
| `srd user <list\|add\|del> [用户名]` | 多用户管理（自动同步 Xray + Hysteria2 + 静态订阅，随时单人吊销） |
| `srd reality <list\|add\|del\|test> [...]` | 在线调用 `SNI-TLS-test` 优选并热增删外部大站 REALITY |
| `srd proto <list\|enable\|disable\|pq> ...` | 热开关 `hy2` / `xhttp` / `ws-vless` / `ws-vmess` / `trojan` 或切换后量子模式 |
| `srd site [status\|set <proxy\|tool\|custom\|minimal> [目标]]` | 热切换伪装站模式 |
| `srd sub <on\|off\|rotate\|url> [用户]` | 开关或轮换高熵路径静态聚合订阅 |
| `srd log [xray\|nginx\|hy2] [-f]` | 查看最近 3 天 / 50M 请求与运行日志 |
| `srd verify [--no-e2e]` | 全协议健康、回落真证书、E2E 代理与抗探测自检 |
| `srd uninstall [--purge] [--yes]` | 安全卸载（含 Xray / Hysteria2 / Nginx stream / 订阅回收） |

## 本地修改与打包

```bash
bash build.sh   # 全脚本语法与 LF 校验 + 生成 dist/self_reality_xray_deploy.run
```
