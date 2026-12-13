# self_reality_xray_deploy

在全新的 Debian / Ubuntu VPS 上，通过**单个自解压脚本**从 0 交互式完成：
1. **Stage 0 入口自检与基础依赖自动补齐**（系统/架构/内存/磁盘/NTP/BBR/GitHub 连通性检测，自动补装缺失依赖）；
2. **Stage 1 可选一键 VPS 初始化与 BBR 优化**（在线调用 [jamesszg/vps_optimize](https://github.com/jamesszg/vps_optimize) GitHub 单命令流）；
3. **Stage 2 添加式多节点交互向导与伪装站配置**（由声明式 `nodes.json` 统一驱动）：
   - **3 套快捷预设**（推荐双栈 / 全能立体抗封 / 极简纯净）或 **添加式自由搭配节点构建器**：
     - 支持从 **9 种快捷模板**反复追加节点，或按 **协议（`vless`/`vmess`/`trojan`/`hysteria2`）→ 传输方式（`tcp`/`xhttp`/`ws`/`grpc`/`quic`）→ 安全层（`reality-self`/`reality-steal`/`tls`）→ 特性（`none`/`vision`/`vlessenc`/`mldsa65`/`vision+vlessenc`/`vision+mldsa65`）** 自由搭配；
     - **内置组合兼容性校验器**：自动拦截不合法/冲突搭配（如 `trojan+xhttp+vision`、`vmess+reality`、`ws+reality`、`tcp+tls`、重复 SNI 等）并给出中文说明，合法组合即刻加入「待部署节点清单」；
     - 支持与 `SNI-TLS-test_forked` 联动在线优选 1~2 个外部大站 REALITY（单 443 端口无损 SNI 分流）；
     - 支持 `Hysteria2`（UDP 443 QUIC 晚高峰提速，共享 ECC 证书 + `127.0.0.1:8080` 内部伪装反代）；
     - **可选后量子安全**：`VLESS Encryption (ML-KEM-768)` / `ML-DSA-65` 签名（自偷证书链 `< 3500B` 时 `mldsa65` 自动平滑降级为 `vlessenc` 防静默失败；标准 Clash/sing-box 导出自动过滤后量子条目以保持兼容）；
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
  │                  │                             ├── /xh-...        ──▶ Xray XHTTP 节点（按 nodes.json 动态映射）
  │                  │                             ├── /ws-...        ──▶ Xray WebSocket 节点（VLESS/VMess/Trojan）
  │                  │                             ├── /gr-...        ──▶ Xray gRPC 节点（grpc_pass，VLESS/VMess/Trojan）
  │                  │                             └── /<sub_token>/  ──▶ 可选静态聚合订阅
  │                  ├── SNI = 优选大站 1..N ──▶ Xray 127.0.0.1:10444+ (外部大站 REALITY: TCP/XHTTP/gRPC, xver=0)
  │                  └── 裸 IP / 未知 SNI    ──▶ Nginx 127.0.0.1:8443 (ssl_reject_handshake on，绝不吐证书)
  ├── UDP :443 ──▶ Hysteria2（ssl-cert 共享 ECC 证书，普通 HTTP/3 探测反代 → 127.0.0.1:8080 伪装站）
  └── TCP :80  ──▶ Nginx HTTP（仅主/CDN 域名响应 ACME 验证与固定跳转，未知 Host/裸 IP 直接 444）
```

## 日常运维命令（`srd` / `rd`）

| 命令 | 作用 |
| --- | --- |
| `srd status` | 一览服务、TCP/UDP 监听、BBR、证书天数、全部节点清单、伪装站与用户数 |
| `srd node <list\|add\|del\|builder> [...]` | 添加式节点管理：支持快捷模板或 `协议 → 传输 → 安全 → 特性` 自由搭配与热生效 |
| `srd show [用户]` | 打印全部启用节点的分享链接与静态订阅地址（**不含服务端私钥**） |
| `srd qr [ip\|domain\|all\|<关键词>] [用户]` | 终端输出手机扫码二维码（支持按节点 ID/协议/SNI 筛选，超长后量子链接自动友好提示） |
| `srd export [all\|uri\|b64\|xray\|xhttp\|clash\|singbox] [用户]` | 一键导出 4 类客户端完整配置 |
| `srd user <list\|add\|del> [用户名]` | 多用户管理（自动同步 Xray + Hysteria2 + 静态订阅，随时单人吊销） |
| `srd reality <list\|add\|del\|test> [...]` | 在线调用 `SNI-TLS-test` 优选并热增删外部大站 REALITY |
| `srd proto <list\|enable\|disable\|pq> ...` | 快捷开关常用协议（`hy2`/`xhttp`/`ws-vless`/`ws-vmess`/`trojan`/`grpc-vless`/`grpc-trojan`/`pq`） |
| `srd site [status\|set <proxy\|tool\|custom\|minimal> [目标]]` | 热切换伪装站模式 |
| `srd sub <on\|off\|rotate\|url> [用户]` | 开关或轮换高熵路径静态聚合订阅 |
| `srd log [xray\|nginx\|hy2] [-f]` | 查看最近 3 天 / 50M 请求与运行日志 |
| `srd verify [--no-e2e]` | 自动覆盖 `nodes.json` 全部启用节点的健康、回落真证书、E2E 代理与抗探测自检 |
| `srd uninstall [--purge] [--yes]` | 安全卸载（含 Xray / Hysteria2 / Nginx stream / 订阅回收） |

## 本地修改与打包

```bash
bash build.sh   # 全脚本语法与 LF 校验 + 生成 dist/self_reality_xray_deploy.run
```
