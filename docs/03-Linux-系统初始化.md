# 03 · Linux 系统初始化

前提：已按 [02](02-刷机流程-U盘启动Linux.md) 成功 SSH 登录，`uname -m` 为 `armv7l`。

---

## 1. 把脚本传到盒子

在 PC 上（PowerShell 或 Git Bash）：

```bash
scp scripts/04-post-install.sh scripts/05-cloudflared-setup.sh scripts/06-healthcheck.sh scripts/08-resize-rootfs.sh root@192.168.x.x:/root/
```

> 如果 `scp` 报 host key 变化：`ssh-keygen -R 192.168.x.x`。

---

## 2. 运行首次初始化脚本

先拿到你 PC 的公钥（没有就先生成：`ssh-keygen -t ed25519`）：

```powershell
Get-Content "$env:USERPROFILE\.ssh\id_ed25519.pub"
```

然后在盒子上执行（把公钥整行替换进去）：

```bash
cd /root
bash 04-post-install.sh \
  --hostname m10 \
  --timezone Asia/Shanghai \
  --mirror ustc \
  --with-nginx \
  --ssh-key "ssh-ed25519 AAAA...你的公钥... you@pc"
```

脚本做的事情（日志在 `/var/log/m10-post-install.log`）：

| 项目 | 内容 |
|---|---|
| 主机名/时区 | `m10`、`Asia/Shanghai`，写 `/etc/hosts` |
| apt 源 | 备份原 `sources.list` → 按发行版写入中科大/清华/阿里云镜像；老版本（jessie/stretch/buster/bullseye、xenial/bionic）自动切到 `archive.debian.org` 或 `ports.ubuntu.com`；禁用已失效的 Armbian 源；失败自动回退官方源并恢复原文件 |
| 升级与软件包 | 可选 `apt upgrade`，安装 `curl ca-certificates gnupg htop tmux nano jq ufw git unzip zram-tools nginx-light`（装不上的会警告，不中断） |
| 内存 | 优先 zram（lz4，50%）；没有 zram 时创建 256MB swapfile 并写入 fstab |
| 内核参数 | `vm.swappiness=20`、`kernel.panic=10` 等，写入 `/etc/sysctl.d/99-m10.conf` |
| 日志 | journald 限制 50MB，减少 U 盘写入 |
| SSH | 写入 root 公钥；`PermitRootLogin prohibit-password`、`PasswordAuthentication no`；未提供公钥时保留密码登录并警告 |
| 防火墙 | ufw 默认拒绝入站，仅允许 192.168/10/172.16 私网访问 22 端口 |
| 服务 | 禁用 bluetooth、avahi、ModemManager、snapd 等无关服务 |
| 用户 | 创建 `web`（锁定密码），目录 `/srv/site` |
| nginx | 站点只监听 `127.0.0.1:8080`，根目录 `/srv/site`，移除 default 站点 |

**参数说明**：

- `--mirror none`：不改源（你已手动配好时用）
- `--no-upgrade`：跳过 `apt upgrade`（老镜像源慢或怕升级破坏时用）
- 不带 `--ssh-key`：先保留密码登录，之后手动加 key 再关密码
- 老系统（Ubuntu 16.04 / Debian 9）跑这个脚本时，个别包（如 `zram-tools`、`nginx-light`）可能不存在，脚本会跳过并给出警告，属于正常

**跑完后的验证**：

```bash
cat /var/log/m10-post-install.log | tail -n 40
free -m                 # 应看到 Swap 有值
swapon --show
ufw status
systemctl is-active nginx
curl -sI http://127.0.0.1:8080 | head -n 1   # 应返回 HTTP/1.1 200 OK
```

**现在测试密钥登录**：新开一个终端 `ssh root@192.168.x.x`，不应再询问密码。确认能登录后再关掉当前会话。

**扩容根分区（如果根分区没占满 U 盘）**：

```bash
bash /root/08-resize-rootfs.sh --dry-run    # 先看计划：根设备、文件系统、可用空间
bash /root/08-resize-rootfs.sh              # 真正扩容（只扩 U 盘上的根分区，拒绝 eMMC）
df -h /                                     # 容量应接近 U 盘标称大小
```

> 老镜像有时首次启动会自动扩容；如果 `df -h /` 已经接近 U 盘容量，这一步会直接提示"already fills the disk"并只检查文件系统，不会做多余改动。

---

## 3. 手工补充（按需）

### 3.1 固定局域网 IP

推荐在路由器里做 DHCP 静态绑定（按盒子 MAC）。如果必须在盒子里配，用 `nmcli`（NetworkManager 镜像）或 `/etc/network/interfaces`（ifupdown 镜像），先确认当前用的是哪套：

```bash
systemctl is-active NetworkManager
ip -4 addr show scope global
```

改静态 IP 前先准备好串口或 HDMI 键盘，避免失联。

### 3.2 /tmp 放内存（可选，减少 U 盘写入）

```bash
mountpoint -q /tmp || {
  echo 'tmpfs /tmp tmpfs defaults,noatime,nosuid,nodev,size=128m 0 0' | sudo tee -a /etc/fstab
  sudo mount -a
}
```

`/tmp` 太小可能影响 `apt` 解包，128MB 对轻量服务够用；不确定就跳过。

### 3.3 时间同步（无 RTC 的盒子）

S802 没有电池 RTC，断电后时间会丢。Debian 默认有 `fake-hwclock`（关机时保存时间，开机恢复），再靠 NTP 校准：

```bash
systemctl is-active systemd-timesyncd || systemctl is-active ntp || systemctl is-active chrony
timedatectl status
```

若都没有，安装 `systemd-timesyncd`（或 `chrony`）。时间不对会导致 HTTPS 证书校验失败，Cloudflare Tunnel 也会连不上。

### 3.4 熵不足（首次启动慢、TLS 握手卡）

老内核在无硬件随机数的盒子上可能熵不足：

```bash
cat /proc/sys/kernel/random/entropy_avail
# 低于 200 且经常卡顿时，安装 haveged（源里有的话）
sudo apt-get install -y haveged
```

### 3.5 重启失效的应对

S8xx 的电源管理在主线/老内核上经常不完善，`reboot` 可能卡住。先用 `reboot -f` 验证能起来；如果只能用断电重启，接受它，或者：

```bash
# 让 systemd 在重启时直接强制重启，跳过耗时的服务停止
sudo mkdir -p /etc/systemd/system.conf.d
printf '[Manager]\nDefaultTimeoutStopSec=10s\n' | sudo tee /etc/systemd/system.conf.d/99-m10.conf
```

---

## 4. 部署你的服务

### 4.1 静态站点

```bash
# 以 web 用户上传文件到 /srv/site（在 PC 上）
scp -r ./mysite/* root@192.168.x.x:/srv/site/
ssh root@192.168.x.x "chown -R web:web /srv/site"
```

nginx 已在 `127.0.0.1:8080` 提供 `/srv/site`。本地验证：`curl -sI http://127.0.0.1:8080`。

### 4.2 一个 systemd 管理的轻量服务

以 Python HTTP API 为例（`/srv/app/app.py`）：

```ini
# /etc/systemd/system/myapi.service
[Unit]
Description=My lightweight API
After=network.target

[Service]
User=web
Group=web
WorkingDirectory=/srv/app
ExecStart=/usr/bin/python3 /srv/app/app.py
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
# 1GB 内存的盒子，给服务设个上限（cgroup v2 支持时生效）
MemoryMax=200M

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now myapi
systemctl status myapi --no-pager
journalctl -u myapi -n 30 --no-pager
```

服务监听 `127.0.0.1:3000`，在 nginx 站点里加反向代理（模板 `config/nginx-site.example.conf` 里有注释示例）：

```nginx
location /api/ {
    proxy_pass http://127.0.0.1:3000/;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
}
```

```bash
sudo nginx -t && sudo systemctl reload nginx
```

### 4.3 监听地址原则

- 所有后端服务只监听 `127.0.0.1`
- 只有 nginx 对隧道暴露 `127.0.0.1:8080`
- ufw 已经拒绝公网入站；即使 ufw 失效，服务也没监听在公网接口上

---

## 5. U 盘寿命与稳定性

U 盘是这套方案里最容易坏的部件。措施：

1. **用好盘**：高耐久型号（见 docs/01），不要用手机淘汰的旧盘、杂牌盘。
2. **减少写入**：zram 优先、journald 限 50MB、日志轮转、不要把数据库/日志写到系统 U 盘（需要额外存储就再挂一个 U 盘，把数据目录放过去）。
3. **监控错误**：
   ```bash
   dmesg | grep -iE 'usb|sd ' | grep -iE 'error|timeout|reset|I/O' | tail
   ```
   出现 `usb` 重置/超时或 `sda` I/O 错误，尽快备份并换盘。
4. **定期整盘备份**（见下节）。
5. **温度**：`06-healthcheck.sh` 会报告温度；>70°C 加散热片/小风扇。

---

## 6. 备份与恢复整张 U 盘

### 6.1 在 PC 上备份（推荐，最干净）

Linux/macOS（把 `/dev/sdX` 换成系统 U 盘的设备，**别写错**）：

```bash
sudo dd if=/dev/sdX of=m10-usb-$(date +%Y%m%d).img bs=4M status=progress conv=fsync
gzip m10-usb-$(date +%Y%m%d).img
```

Windows：用 Win32DiskImager 的 Read 功能（或 `dd for Windows`）。

### 6.2 在盒子上备份到第二个 U 盘

```bash
# 系统盘通常是 /dev/sda，备份盘是另一个 U 盘（/dev/sdb1），务必先用 lsblk 确认！
lsblk
sudo mkdir -p /mnt/usb
sudo mount /dev/sdb1 /mnt/usb        # 第二个 U 盘 / 移动硬盘
sudo dd if=/dev/sda of=/mnt/usb/m10-usb-$(date +%Y%m%d).img bs=4M status=progress
sync
sudo umount /mnt/usb
```

> 注意：备份盘必须是 exFAT/ext4 或足够大的 FAT32（整盘镜像 = U 盘容量，可能 8/16GB，FAT32 放不下 >4GB 单文件）。最稳的还是把系统 U 盘插到 PC 上备份。

### 6.3 恢复

把备份镜像写回一个新 U 盘（方法同 [docs/01 第 8 节](01-前置准备与检查清单.md)），插上即可。换盘不用改任何配置。

**备份节奏**：大改前必备份；稳定运行后每月一次；换盘/升级内核前必备份。

---

## 7. 更新策略

- **系统包**：老发行版（buster/bullseye、bionic/focal）的源已进归档，能装但不再有安全更新。`apt upgrade` 前先做整盘备份；不要指望靠升级获得安全修复，安全靠"不暴露端口 + Access + 强认证"。
- **cloudflared**：apt 源安装的会随 `apt upgrade` 更新；二进制安装的需手动下载新版本覆盖 `/usr/local/bin/cloudflared` 后 `systemctl restart cloudflared`。Cloudflare 只支持最近一年内的 cloudflared 版本，长期不更新会连不上。
- **内核**：不要随意升级。社区镜像的内核与 DTB 是配套的，升级内核可能导致无法启动。
- **配置变更**：改 nginx/cloudflared/systemd 前先 `cp` 备份，改完 `nginx -t` 或 `systemctl cat` 检查再 reload。

---

## 8. 安装健康检查定时任务

```bash
sudo cp /root/06-healthcheck.sh /usr/local/sbin/m10-healthcheck.sh
sudo chmod 755 /usr/local/sbin/m10-healthcheck.sh
# 把 config/ 下的 service 与 timer 传上来
scp config/m10-healthcheck.service config/m10-healthcheck.timer root@192.168.x.x:/etc/systemd/system/
ssh root@192.168.x.x "systemctl daemon-reload && systemctl enable --now m10-healthcheck.timer"
```

查看结果：

```bash
journalctl -u m10-healthcheck -n 50 --no-pager
/usr/local/sbin/m10-healthcheck.sh --json
```

下一步：[04 · Cloudflare Tunnel 集成](04-Cloudflare-Tunnel-集成.md)
