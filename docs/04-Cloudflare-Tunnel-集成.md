# 04 · Cloudflare Tunnel 集成

目标：让 `https://app.example.com` 通过 Cloudflare 的隧道访问盒子上 `127.0.0.1:8080` 的服务，**盒子只发起出站连接**，家庭宽带不需要公网 IP、不需要端口映射、不需要 DDNS。

```text
浏览器 ──HTTPS──▶ Cloudflare 边缘（你的域名，DNS 托管在 CF）
                      │  加密隧道（盒子主动出站，TCP 443 / HTTP2）
                      ▼
                  M10 上的 cloudflared ──▶ nginx 127.0.0.1:8080 ──▶ /srv/site 或本地 API
```

---

## 1. 前置条件

| 条件 | 说明 |
|---|---|
| 一个域名 | 可以把 NS 改到 Cloudflare（免费计划即可）。没有域名可以先用 `--quick` 临时隧道测试，但地址每次重启都会变 |
| Cloudflare 账号 | 开通 Zero Trust（免费计划，最多 50 个用户；开通时可能要求添加付款方式用于验证，不产生费用） |
| 盒子能出站访问 443 | `curl -I https://pkg.cloudflare.com` 或 `curl -I https://github.com` 能通 |
| 系统时间正确 | 误差过大会导致 TLS 失败（见 docs/03 第 3.3 节） |
| CA 证书较新 | 老镜像先 `apt-get install --reinstall ca-certificates`，否则访问 Cloudflare 报证书错误 |

先把域名接入 Cloudflare：Cloudflare Dashboard → Add a site → 选择 Free → 按提示到域名注册商把 NS 改为 Cloudflare 分配的两个 NS → 等待生效（几分钟到几小时）。**Tunnel 的 Public Hostname 必须使用已接入 Cloudflare 的域名。**

---

## 2. 方案 A：Dashboard 托管隧道（推荐）

Dashboard 托管（远程管理）隧道最省心：路由、DNS、认证都在网页上配，盒子上只需要一个 token。

### 2.1 创建隧道

1. 打开 Cloudflare Dashboard → 左侧 **Zero Trust** → **Networks** → **Tunnels**（不同时期菜单名可能是 Cloudflare One → Networks → Tunnels）。
2. 点击 **Create a tunnel**。
3. 连接器类型选 **Cloudflared**，隧道名填 `m10-s802`，保存。
4. 页面会给出各系统的安装命令。选择 **Debian / Ubuntu**，能看到类似：

   ```bash
   sudo cloudflared service install eyJhIjoi...
   ```

   **只复制 `eyJ...` 这一整串 token**（不是隧道 UUID，也不是整条命令）。token 是密钥，不要发到聊天群、不要提交到 git。

### 2.2 在盒子上安装并注册

在 PC 上把 token 写入盒子上的文件（避免进入 shell 历史和进程列表）：

```bash
# 在 PC 的 Git Bash / WSL / macOS 终端里执行；把 <TOKEN> 换成完整 token
ssh root@192.168.x.x "umask 077; cat > /root/cf-token" <<'EOF'
<TOKEN>
EOF
ssh root@192.168.x.x "chmod 600 /root/cf-token && wc -c /root/cf-token"
```

Windows PowerShell 不支持 here-doc，可以用管道：

```powershell
Read-Host "粘贴完整 token" | ssh root@192.168.x.x "umask 077; cat > /root/cf-token"
ssh root@192.168.x.x "chmod 600 /root/cf-token; wc -c /root/cf-token"
```

`wc -c` 应显示 150–250 左右的字符数。然后运行安装脚本：

```bash
ssh root@192.168.x.x
cd /root
bash 05-cloudflared-setup.sh --token-file /root/cf-token --protocol http2
```

脚本会：

1. 优先通过 Cloudflare 官方 apt 源安装 `cloudflared`（支持 armhf）；失败则回退下载 GitHub Release 的 `cloudflared-linux-armhf` 到 `/usr/local/bin/cloudflared`
2. 校验 token 格式（`eyJ` 开头、长度合理）
3. 执行 `cloudflared service install <token>`，生成并启用 systemd 服务
4. 写入 `TUNNEL_TRANSPORT_PROTOCOL=http2` 的 drop-in（规避国内 UDP 7844 被限速）
5. 等待并输出服务状态与最近日志

看到 `Service state: active` 且日志里出现 `Registered tunnel connection` 即成功。也可以在 Dashboard 的隧道页面看到 `HEALTHY` 和连接器 `m10-s802`。

### 2.3 配置 Public Hostname

回到 Dashboard 隧道页面 → **Route traffic**（或隧道的 Public Hostname 标签）→ **Add a public hostname**：

| 字段 | 值 |
|---|---|
| Subdomain | `app` |
| Domain | 选择你的域名（如 `example.com`） |
| Path | 留空 |
| Service Type | `HTTP` |
| URL | `127.0.0.1:8080` |

保存。Cloudflare 会自动创建一条 `app.example.com` → `<隧道UUID>.cfargotunnel.com` 的代理 CNAME（橙云）。**不要手动把它改成灰云或指向别的 IP。**

> 为什么是 `127.0.0.1:8080`：nginx 只监听本地回环，隧道在本机转发，外部无法直接访问 8080。服务本身只暴露在 Cloudflare 的认证/防护之后。

### 2.4 验证

```bash
# 在盒子上
curl -sI http://127.0.0.1:8080 | head -n 1          # 应为 200
systemctl is-active cloudflared                      # 应为 active
journalctl -u cloudflared -n 30 --no-pager           # 看到 Registered tunnel connection

# 在 PC 上
curl -sI https://app.example.com | head -n 5         # 看到 cf-ray / server: cloudflare
```

浏览器打开 `https://app.example.com` 应看到 `/srv/site/index.html` 的内容。

---

## 3. 方案 B：本地管理型隧道（可选）

适合想用 `config.yml` 管理多条路由、或不希望依赖 Dashboard 的场景。需要 `cloudflared tunnel login` 在浏览器里授权（headless 盒子不方便，通常在 PC 上完成后再拷贝文件）。

在 PC 上：

```bash
cloudflared tunnel login
cloudflared tunnel create m10-s802
cloudflared tunnel route dns m10-s802 app.example.com
```

把生成的 `~/.cloudflared/<隧道UUID>.json` 拷到盒子的 `/etc/cloudflared/`（权限 600），参考 `config/cloudflared-config.example.yml` 写好 `config.yml`（填入隧道 UUID、hostname、`http://127.0.0.1:8080`），然后：

```bash
bash 05-cloudflared-setup.sh --config /etc/cloudflared/config.yml --protocol http2
```

脚本会安装 systemd 单元，以 `cloudflared` 用户运行 `cloudflared --config /etc/cloudflared/config.yml tunnel run`。

---

## 4. 临时测试：不配置域名的快速通道

想先验证"盒子 → CF → 外网"链路是否通，可以用临时隧道（地址形如 `https://random-words.trycloudflare.com`，每次重启都变）：

```bash
bash 05-cloudflared-setup.sh --quick 8080
```

前台运行，按 Ctrl+C 结束。**只用于测试**，不要当生产入口。

---

## 5. 协议与国内网络

| 协议 | 传输 | 适用 |
|---|---|---|
| `http2`（默认） | TCP 443 | 国内家宽更稳，能穿过大多数对 UDP 限速的网络 |
| `quic` | UDP 7844 | 延迟可能更低，但常被运营商 QoS/阻断，表现为连接间歇性中断、Dashboard 显示 degraded |
| `auto` | 自动 | 由 cloudflared 探测，不推荐用于需要稳定性的场景 |

脚本默认写入 `http2`。要改：

```bash
bash 05-cloudflared-setup.sh --token-file /root/cf-token --protocol quic
# 或手动改 drop-in 后重启
systemctl daemon-reload && systemctl restart cloudflared
```

另外要知道的现实：Cloudflare 的 Anycast 边缘节点不在中国大陆，国内访问通常绕行香港/东京/新加坡/美西，**延迟高（常见 100–300ms）、晚高峰丢包**，免费版没有中国网络优化。它适合"能访问、能管理、能展示"，不适合低延迟实时业务或大流量下载。如果主要用户在国内且对速度敏感，Cloudflare Tunnel 不是最优解（可考虑国内合规的云服务器中转或备案后直连）。

---

## 6. 安全加固

### 6.1 给站点加 Cloudflare Access（强烈建议）

让 `https://app.example.com` 在到达盒子之前先经过身份验证（邮箱一次性验证码、Google/GitHub 登录等）：

1. Zero Trust → **Access** → **Applications** → **Add an application** → **Self-hosted**。
2. Application name：`M10 Site`；Session duration：`24h`。
3. Application domain：`app.example.com`（路径留空保护整站）。
4. 添加策略：Action `Allow`；Include → `Emails` → 填你的邮箱。
5. 保存。Identity provider 默认有 **One-time PIN**，无需额外配置。
6. 用无痕窗口访问 `https://app.example.com`，应出现 Cloudflare Access 登录页，验证通过后才看到站点。

**SSH 也可以走隧道 + Access**（可选）：在隧道里加 `ssh.example.com` → `ssh://127.0.0.1:22`，再给该域名加 Access 策略；客户端安装 `cloudflared` 后 `cloudflared access ssh --hostname ssh.example.com`。这样 22 端口永远不暴露在公网。

### 6.2 其他措施

- **只出站**：盒子不需要任何入站端口映射；ufw 默认拒绝入站（04 脚本已配置）。
- **token 保护**：`/root/cf-token` 权限 600；不要留在 shell 历史里（用 `--token-file` 而不是 `--token`）。
- **管理面最小化**：不要在盒子上装面板（宝塔等）；不要暴露 `/proc`、Docker API、数据库端口。
- **服务只监听 127.0.0.1**：nginx 与后端都遵守。
- **WAF/限流**：Cloudflare Dashboard → Security → WAF 可加自定义规则（如限制单 IP 速率、只允许特定国家/方法），免费计划有基础规则。
- **日志**：`journalctl -u cloudflared`、nginx 访问日志；定期看 `06-healthcheck.sh`。
- **Cloudflare 侧安全**：账号开 2FA；API Token 最小权限；定期检查隧道列表有没有陌生连接器。

---

## 7. 故障排查

| 现象 | 可能原因 | 排查/处理 |
|---|---|---|
| 浏览器 502 Bad Gateway | 隧道通了但源站不可达 | 盒子上 `curl -sI http://127.0.0.1:8080`；`systemctl status nginx`；检查 Public Hostname 的端口是不是 8080 |
| 浏览器 530 / 1033 Argo Tunnel error | cloudflared 没运行或没连上 CF | `systemctl status cloudflared`；`journalctl -u cloudflared -n 50`；检查 DNS/出站 443；看 Dashboard 隧道是否 HEALTHY |
| 隧道显示 degraded / 频繁重连 | QUIC(UDP 7844) 被限速 | 切 `http2`（脚本默认）；`systemctl cat cloudflared` 确认 drop-in 生效 |
| `cloudflared service install` 报 token 无效 | 传了隧道 UUID，或 token 复制不完整 | 重新从 Dashboard 复制 `eyJ...` 完整 token；确认 `wc -c /root/cf-token` 长度 |
| `apt-get update` 后 cloudflared 装不上 | 老系统 apt/源不兼容 Cloudflare 仓库 | 脚本会自动回退 GitHub 二进制；也可手动下载 `cloudflared-linux-armhf` 放 `/usr/local/bin/` |
| 下载 GitHub 失败 | 国内访问 GitHub 不稳定 | 在 PC 上下载后 `scp` 到盒子 `/usr/local/bin/cloudflared`，`chmod 755` |
| 服务启动即退出，日志报证书错误 | 系统时间错 / CA 证书过期 | `date`、`timedatectl`；`apt-get install --reinstall ca-certificates` |
| 域名打不开，无 5xx | DNS 记录不对/未代理 | Dashboard → DNS 看 `app` 的 CNAME 是否指向 `<UUID>.cfargotunnel.com` 且橙云开启 |
| 能打开但一直转圈/超时 | 国内到 CF 链路差，或源站慢 | `curl -v https://app.example.com` 看耗时；检查 nginx 日志；换时间段测试 |
| 重启盒子后隧道不自动起 | 服务未 enable / 网络未就绪 | `systemctl enable cloudflared`；`systemctl status` 看是否在等网络；必要时加 `After=network-online.target`（官方 unit 通常已有） |
| Access 登录后仍 502 | Access 正常但源站问题 | 同 502 排查；与 Access 无关 |

**常用诊断命令**：

```bash
bash /root/05-cloudflared-setup.sh --status
systemctl cat cloudflared
systemctl status cloudflared --no-pager
journalctl -u cloudflared -n 100 --no-pager
curl -sI http://127.0.0.1:8080
ss -lntup
```

---

## 8. 更新与卸载

```bash
# 查看状态
bash /root/05-cloudflared-setup.sh --status

# 重新安装（例如从 apt 版本换成二进制版本，或反过来）
bash /root/05-cloudflared-setup.sh --reinstall --token-file /root/cf-token

# 卸载服务与配置（保留 apt 包）
bash /root/05-cloudflared-setup.sh --uninstall
```

- **apt 安装**：`apt-get update && apt-get install --only-upgrade cloudflared`，然后 `systemctl restart cloudflared`。
- **二进制安装**：下载新版 `cloudflared-linux-armhf` 覆盖 `/usr/local/bin/cloudflared`，`systemctl restart cloudflared`。
- Cloudflare 只支持最近一年内发布的 cloudflared 版本；长期不更新可能突然无法连接。

---

## 9. 合规与边界提醒

- 家宽对外提供服务可能违反运营商服务条款；被投诉/检测到异常流量可能被限制。
- 在中国大陆，通过域名对外提供网站服务通常涉及 ICP 备案；面向公众的信息服务还需遵守相关法律法规。请只用于个人学习、测试或合规的自有服务。
- 流量经过 Cloudflare 的境外节点，若涉及个人信息或重要数据，请自行评估数据出境合规要求。
- Cloudflare 免费计划不提供 SLA，隧道/边缘节点故障时没有赔付；重要业务需要准备备用访问方式（如局域网直连）。

下一步：[05 · 风险与救砖恢复](05-风险与救砖恢复.md)
