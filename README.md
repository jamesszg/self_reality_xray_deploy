# self_reality_xray_deploy

在全新的 Debian / Ubuntu VPS 上，通过**单个自解压脚本**从 0 交互式完成：
1. **Stage 0 入口自检与基础依赖自动补齐**（系统/架构/内存/磁盘/NTP/BBR/GitHub 连通性检测，自动补装 `curl`、`openssl`、`jq`、`unzip`、`iproute2`、`libnginx-mod-stream`、`qrencode` 等）；
2. **Stage 1 可选一键 VPS 初始化与 BBR 优化**（直接调用 [jamesszg/vps_optimize](https://github.com/jamesszg/vps_optimize) GitHub 单命令流）；
3. **Stage 2 交互式配置向导 + 可选外部大站 REALITY 优选**（直接调用 [jamesszg/SNI-TLS-test_forked](https://github.com/jamesszg/SNI-TLS-test_forked) GitHub 单命令流）；
4. **单 443 端口 `Nginx stream (ssl_preread)` SNI 分流 + 多 REALITY 共存**（自偷主力 + 外部优选大站 REALITY 同走 TCP 443，全链路 PROXY protocol 还原真实源 IP，老版本 443 自动热切换且失败回滚），并安装全局短命令 **`srd`**（别名 `rd`），一键导出全部 4 类客户端配置与扫码二维码。

## 单文件一键部署

`dist/self_reality_xray_deploy.run` 把整套脚本、模板与伪装站打成一个文件，**不含任何密钥或硬编码域名**。

### 方式一：GitHub 单命令直接下载运行（推荐）

```bash
curl -fsSL https://raw.githubusercontent.com/jamesszg/self_reality_xray_deploy/main/dist/self_reality_xray_deploy.run -o /root/self_reality_xray_deploy.run && chmod +x /root/self_reality_xray_deploy.run && bash /root/self_reality_xray_deploy.run
```

### 方式二：管道直接运行（已兼容 `/dev/tty` 交互）

```bash
curl -fsSL https://raw.githubusercontent.com/jamesszg/self_reality_xray_deploy/main/dist/self_reality_xray_deploy.run | bash
```

### 方式三：本地上传运行

```bash
scp -P 22 dist/self_reality_xray_deploy.run root@新服务器:/root/
ssh -t -p 22 root@新服务器 'bash /root/self_reality_xray_deploy.run'
```

非交互自动化部署：

```bash
curl -fsSL https://raw.githubusercontent.com/jamesszg/self_reality_xray_deploy/main/dist/self_reality_xray_deploy.run -o /root/self_reality_xray_deploy.run && DOMAIN=node1.example.com bash /root/self_reality_xray_deploy.run --yes
```

## 单 443 多 REALITY 流量架构

```text
Internet :443 ──▶ Nginx stream (ssl_preread + proxy_protocol，不解密 TLS)
                    ├── SNI = 主域名        ──▶ Xray 127.0.0.1:10443 (自偷 REALITY, xver=1)
                    │                             └── 非法/普通访问 ──▶ Nginx 127.0.0.1:8443 (TLS 1.3 伪装站)
                    ├── SNI = 优选大站 1..N ──▶ Xray 127.0.0.1:10444+ (偷大站 REALITY, xver=0)
                    │                             └── 非法/普通访问 ──▶ 真实大站 :443
                    └── 裸 IP / 未知 SNI    ──▶ Nginx 127.0.0.1:8443 (ssl_reject_handshake on，绝不吐证书)
Internet :80  ──▶ Nginx HTTP（仅主域名响应 ACME 验证与固定跳转，未知 Host/裸 IP 直接 444）
```

## 日常运维命令（`srd` / `rd`）

部署完成后会自动安装全局短命令 `/usr/local/bin/srd`（软链别名 `rd`）：

| 命令 | 作用 |
| --- | --- |
| `srd status` | 查看服务、端口、BBR、证书剩余天数与多 REALITY 总览 |
| `srd show` | 立即打印全部 REALITY 节点分享链接（**不含服务端私钥**） |
| `srd qr [ip\|domain\|all\|<SNI>]` | 在终端输出手机扫码二维码（Shadowrocket / v2rayNG） |
| `srd export [all\|uri\|b64\|xray\|clash\|singbox]` | 一键输出 v2rayN / Shadowrocket / Clash Verge(Mihomo) / sing-box 全节点配置 |
| `srd reality list` | 列出自偷主力与全部外部大站 REALITY 节点 |
| `srd reality add [--auto\|<域名>] [--force]` | 在线调用 `SNI-TLS-test` 自动优选或校验并热新增外部大站 REALITY（同走 443） |
| `srd reality del <域名>` | 热移除指定外部大站 REALITY 并刷新全部客户端配置 |
| `srd reality test [参数...]` | 在线运行 `SNI-TLS-test_forked` 测速或 `--check` 校验 |
| `srd log [xray\|nginx] [-f]` | 查看最近请求与运行日志（加 `-f` 实时跟踪，日志默认保留 3 天 / 50M） |
| `srd optimize [参数...]` | 在线运行 `vps_optimize` 初始化与 BBR 优化 |
| `srd verify [--no-e2e]` | 全链路健康、多 REALITY 回落、E2E 代理与抗探测自检 |
| `srd deploy [--yes\|--ask]` | 幂等重部署（自动复用凭据与证书，v1/Phase 1 升级自动热切 443 并支持失败回滚） |
| `srd uninstall [--purge] [--yes]` | 安全卸载（清理 Nginx stream 配置；非交互模式必须显式 `--yes`） |

## 本地修改与重新打包

```bash
bash build.sh   # 全脚本语法检查 + CRLF 校验 + 生成 dist/self_reality_xray_deploy.run
```

从本机推送到目标 VPS（`VPS_HOST` 通过环境变量传入，不在脚本里写死）：

```bash
VPS_HOST=203.0.113.10 VPS_PORT=22 VPS_PASS='...' bash local/vps-ssh.sh put dist/self_reality_xray_deploy.run /root/self_reality_xray_deploy.run
VPS_HOST=203.0.113.10 VPS_PORT=22 VPS_PASS='...' bash local/vps-ssh.sh deploy DOMAIN=node1.example.com --yes
```
