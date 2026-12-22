# 08 · 备选路线 B：Android root + Linux Deploy（chroot）

> 什么时候看这一页：原厂 u-boot 不扫描 U 盘 / 牙签法进不去 recovery / 你只想先花一两个晚上验证「Cloudflare Tunnel + 站点」能不能满足需求，不想动 bootloader 和 U 盘。
>
> 一句话：**保留 YunOS，在 Android 里用 chroot 跑一个 Debian armhf，nginx + cloudflared 都跑在 chroot 里。** 不碰 eMMC 的系统分区，卸载 App、删掉镜像文件就完全回退。

---

## 1. 先接受它的边界

| 项目 | 路线 B 的真实情况 |
|---|---|
| 风险 | **低**：不写 bootloader、不写 eMMC 系统分区；只占用 Android 的 `/data` 或 U 盘空间 |
| systemd | **没有**。chroot 里只能手动起服务（`service nginx start`、`nohup cloudflared ... &`）或用 Linux Deploy 的"初始化/启动脚本" |
| 内存 | Android 层先吃掉约 300–400MB，chroot 只剩约 500–600MB，比路线 A 更紧；别跑数据库/容器 |
| 性能 | 原生 ARM 执行，损耗很小；瓶颈仍是 1GB 内存与百兆网口 |
| 内核 | Android 4.4 的 3.10 内核，同样没有安全更新；安全边界仍靠"只出站 + Access + 不暴露端口" |
| 开机自启 | Android 不会自动运行 chroot 的 init；需要 Linux Deploy 的启动脚本或手动点"启动"，重启盒子后要重新拉起 |
| 适合 | 验证 Cloudflare Tunnel / nginx / 轻量 API 是否满足需求；或路线 A 失败后的兜底 |

> 如果确认要 7×24 当服务器，还是回到 [路线 A（docs/02）](02-刷机流程-U盘启动Linux.md)。

---

## 2. 前提

- 盒子已 root（`adb shell su -c id` 返回 `uid=0(root)`），见 [docs/01 第 5 节](01-前置准备与检查清单.md)。
- Android 设置里允许"安装未知来源应用"；剩余存储 ≥ 3–4GB（建议把 chroot 镜像放在**第二张 U 盘**上，不占 eMMC）。
- PC 上有 `adb`，盒子与 PC 在同一局域网。
- 已按 [docs/01 第 6 节](01-前置准备与检查清单.md) 做过分区备份（仍然强烈建议，root 本身也有风险）。

---

## 3. 安装 Linux Deploy

Linux Deploy（作者 meefik）是一个开源 App，用 `chroot` + `mount` 在 Android 里跑 GNU/Linux。

1. 在 PC 上从项目 release 页下载 APK：`https://github.com/meefik/linuxdeploy/releases`。
   - **Android 4.4 只能装仍支持 API 19 的旧版本**（2.5.x/2.6.x 一带；以 release 说明里的最低系统要求为准）。新版可能直接解析失败。
   - APK 来自网盘/论坛时先在沙箱查毒、核对 SHA256。
2. 安装：

```powershell
adb connect 192.168.x.x:5555
adb install -r .\linuxdeploy-<版本>.apk
```

3. 盒子上打开 Linux Deploy，右上角菜单 → **属性/设置**，先改两处：
   - **ENV 目录**：建议指向第二张 U 盘（如 `/storage/usbhost0/linuxdeploy`），避免把几 GB 镜像写进 eMMC。
   - **镜像大小 / 安装路径**：按下面第 4 节配置。

---

## 4. Linux Deploy 属性（关键项）

不同版本菜单名略有差异，核心是这几项：

| 属性 | 建议值 | 说明 |
|---|---|---|
| Distribution（发行版） | `Debian` | 与路线 A 的脚本（04/05/06）兼容 |
| Architecture（架构） | `armhf` | S802 是 32 位 ARMv7；**不要选 arm64** |
| Release（版本） | `buster` 或 `bullseye` | 老的 `stretch`/`jessie` 源已进归档；太老的 rootfs 装不上新 cloudflared 的 glibc 依赖 |
| Mirror URL | 留默认；下载慢可换国内镜像的 `debian/` 目录 | 只在"安装"阶段用 |
| Installation type | `File`（镜像文件）或 `Directory`（目录） | File 是 ext4 镜像文件，Directory 直接是文件夹（更省空间、可读） |
| Installation path | 第二张 U 盘上的路径，如 `/storage/usbhost0/linux.img` 或 `/storage/usbhost0/linux` | 需要 Linux Deploy 对 U 盘路径有读写权限；不行就退回 `/data/local/linux` |
| Image size (MB) | `2048`–`4096` | 只放 nginx + cloudflared + 站点文件，2GB 足够；File 模式才需要 |
| File system | `ext4` | — |
| User name / Password | 如 `web` / 强密码 | 用于 chroot 内登录 |
| Privileged（特权） | 开 | 需要挂载 `/proc`、`/sys`、`/dev` |
| Mount points | 默认即可；可把 U 盘目录挂进 `/mnt` 放站点数据 | — |
| SSH | 开，端口 `22`（与 Android 冲突就换 `2222`） | 启动后 `ssh -p 22 web@<盒子IP>` 进入 chroot |
| DNS | `223.5.5.5` 或 `8.8.8.8` | chroot 内解析用 |
| Locale | `en_US.UTF-8` 或 `zh_CN.UTF-8` | 老 Android 上中文 locale 可能缺，建议 `en_US.UTF-8` |
| Init / Start / Stop 脚本 | 留空，等第 6 节再填 | Linux Deploy 支持在启动前后执行自定义脚本 |

配置好后点右上角 **安装（Install）**：App 会下载 rootfs、解包、安装 SSH 等。老镜像源下载可能很慢或 404；失败时换 `Release`（如 `buster` ↔ `bullseye`）或换镜像源再试，也可以把 PC 上准备好的 Debian armhf rootfs 压缩包放进 App 指定的目录（见 Linux Deploy 文档的 `deploy` 目录说明）。

---

## 5. 启动并进入 chroot

1. Linux Deploy 主界面点 **启动（START）**，授权 root；状态栏出现 `<<< start` 即成功。
2. 在 PC 上登录：

```bash
ssh -p 22 web@192.168.x.x          # 端口按你配置的改
# 或从 Android 侧直接进入
adb shell su -c "ls /data/local/mnt"
```

3. 进入后先体检（chroot 里没有 systemd，`systemctl` 会报错是正常的）：

```bash
cat /etc/os-release          # 应为 Debian armhf
uname -m                     # armv7l
ip a                         # 看到 Android 共享的网络接口与 IP
free -m                      # 可用内存
ping -c2 1.1.1.1
getent hosts one.one.one.one
```

4. **没有 systemd 的替代品**：Debian 的 sysvinit 脚本仍可用——`service ssh status`、`service nginx start`、`service nginx reload` 都可以；cloudflared 用后台进程方式跑（见下）。

---

## 6. 在 chroot 里部署 nginx + cloudflared

### 6.1 换源并安装基础包

chroot 的 `/etc/apt/sources.list` 默认指向安装时的 Release。buster/bullseye 的普通源仍可用（buster 已进 `archive.debian.org`）：

```bash
# 以 buster 为例；bullseye 把 buster 全部替换为 bullseye 即可（bullseye 仍在 deb.debian.org）
sudo tee /etc/apt/sources.list >/dev/null <<'EOF'
deb http://archive.debian.org/debian buster main contrib non-free
deb http://archive.debian.org/debian-security buster/updates main contrib non-free
EOF
sudo apt-get -o Acquire::Check-Valid-Until=false update
sudo apt-get install -y --no-install-recommends curl ca-certificates gnupg nano jq nginx-light
```

> 和路线 A 一样：这些版本早已没有安全更新，`apt upgrade` 前先备份镜像文件。nginx 只监听 `127.0.0.1:8080`，配置可参考 [config/nginx-site.example.conf](../config/nginx-site.example.conf) 与 [04-post-install.sh](../scripts/04-post-install.sh) 第 10 节生成的站点配置。

```bash
sudo nginx -t && sudo service nginx start
curl -sI http://127.0.0.1:8080 | head -n 1     # 期望 HTTP/1.1 200 OK
```

### 6.2 安装 cloudflared（armhf 二进制）

chroot 里没有 systemd，`cloudflared service install` 不可用；直接用官方 GitHub Release 的 `cloudflared-linux-armhf`：

```bash
curl -fL --retry 3 -o /tmp/cloudflared \
  https://github.com/cloudflare/cloudflared/releases/download/2026.12.2/cloudflared-linux-armhf
sudo install -m 755 /tmp/cloudflared /usr/local/bin/cloudflared
cloudflared --version
```

若 GitHub 下载不动：在 PC 上下载同名文件后 `adb push` / `scp` 进 chroot，再 `install -m 755`。若报 glibc 版本不够（`GLIBC_2.xx not found`），说明 rootfs 太老（stretch/jessie），换 buster/bullseye 的 rootfs，或改用 Cloudflare 的旧版 cloudflared（Cloudflare 只支持最近一年内的版本，旧版随时可能被拒绝连接）。

### 6.3 用 token 跑隧道（不需要 systemd）

隧道创建、拿 token、Public Hostname、Access 的步骤与 [docs/04](04-Cloudflare-Tunnel-集成.md) 第 2 节完全相同，只是**不要**执行 `cloudflared service install`。把 token 存进文件并后台启动：

```bash
# 在 PC 上把 token 写进 chroot 的文件（避免进入 shell 历史）
ssh -p 22 web@192.168.x.x "umask 077; cat > /root/cf-token" <<'EOF'
<TOKEN>
EOF
# 在 chroot 里启动
sudo -i
export TUNNEL_TOKEN="$(cat /root/cf-token)"
nohup /usr/local/bin/cloudflared --no-autoupdate tunnel --protocol http2 run \
  >/var/log/cloudflared.log 2>&1 &
sleep 5
tail -n 20 /var/log/cloudflared.log        # 应看到 Registered tunnel connection
```

> `cloudflared tunnel run` 会读取环境变量 `TUNNEL_TOKEN`；不要把 token 直接写在命令行参数里（会进 `ps` 和历史）。`--protocol http2` 走 TCP 443，国内家宽比 QUIC(UDP 7844) 稳。

### 6.4 让它在启动 chroot 时自动跑起来

Android 不会执行 chroot 里的 init，所以要在 **Linux Deploy 的"初始化/启动脚本"（Init / Start script）** 里补上（或写一个 `/data/local/tmp/start-m10.sh`，每次 `adb shell su -c "sh /data/local/tmp/start-m10.sh"` 手动执行）：

```sh
#!/system/bin/sh
# 在 Linux Deploy 的 Start 脚本里执行（此时已 chroot 到 Debian 环境）
service nginx start
export TUNNEL_TOKEN="$(cat /root/cf-token)"
nohup /usr/local/bin/cloudflared --no-autoupdate tunnel --protocol http2 run \
  >>/var/log/cloudflared.log 2>&1 &
```

Linux Deploy 的脚本执行环境与版本有关（是否已经 `chroot` 到 rootfs、PATH 是否包含 `/usr/sbin`），先在 chroot 里手动验证上面两行能跑通，再放进脚本。重启盒子后：打开 Linux Deploy → 启动，隧道和 nginx 就会被拉起。

### 6.5 验证

```bash
# chroot 内
curl -sI http://127.0.0.1:8080 | head -n 1
pgrep -a cloudflared
tail -n 20 /var/log/cloudflared.log

# PC / 手机浏览器
curl -sI https://app.example.com | head -n 5
```

看到 `Registered tunnel connection` 且浏览器能打开（或出现 Access 登录页）即路线 B 验证通过。

---

## 7. 路线 B 的运维与限制

- **没有 systemd / ufw**：不要在 Android 上把 22/8080 映射到公网；chroot 的 nginx 只监听 `127.0.0.1:8080`，对外只靠 cloudflared 出站。Android 侧防火墙规则因固件而异，无法像 `ufw` 那样统一管理。
- **进程不会自己复活**：`nohup` 起的 cloudflared 挂了不会自动重启。需要守护就用一个 `while true; do ...; sleep 5; done &` 小脚本，或用 Linux Deploy 的启动脚本配合 Android 的 `init.d`（若有）。
- **内存**：Android + chroot 同时占内存，`free -m` 低于 80MB 时先停掉 Android 侧无关应用（如果有精简/root 固件更好）。
- **时间同步**：Android 侧一般已联网校时，chroot 共享同一个内核时钟；若 `date` 明显不对，先修 Android 的时间。
- **性能与存储**：chroot 镜像放在 eMMC 上会持续写入 eMMC；放在第二张 U 盘更合适（但要注意 Android 对 U 盘的挂载路径与权限，常见为 `/storage/usbhost0`）。
- **安全**：Android 4.4 的 root + 老内核同样没有安全更新；token 文件权限 600，SSH 只开在局域网，Access 必须开。

---

## 8. 回退 / 卸载

1. Linux Deploy 主界面点 **停止（STOP）**。
2. 卸载 Linux Deploy（`adb uninstall ru.meefik.linuxdeploy`），或至少删除它创建的镜像文件/目录（如 `/storage/usbhost0/linux.img`、`/data/local/linux`）。
3. 删除 `/root/cf-token` 与 chroot 里的 `/var/log/cloudflared.log`。
4. 想彻底撤销公网入口：Cloudflare Dashboard → Zero Trust → Networks → Tunnels → 删除 `m10-s802` 隧道；DNS 里删掉对应的 CNAME。
5. 卸载 App、删掉镜像后，Android 系统分区没有任何改动；盒子恢复成原来的电视盒子。

---

## 9. 路线 B 验证通过之后

- 如果只是要"有个域名能访问盒子上的静态站/轻量 API"：路线 B 已经够用，可以长期这样跑，只要接受"重启后要手动点启动"。
- 如果想要 7×24 稳定、开机自启、systemd 管理：按 [docs/01](01-前置准备与检查清单.md) → [docs/02](02-刷机流程-U盘启动Linux.md) 走路线 A。两种路线可以**共存**：U 盘插着就进 Linux，拔掉 U 盘回 Android（YunOS 里的 Linux Deploy 仍在，随时可再验证）。

返回：[README](../README.md) · [00 · 可行性与硬件评估](00-可行性与硬件评估.md) · [04 · Cloudflare Tunnel 集成](04-Cloudflare-Tunnel-集成.md)
