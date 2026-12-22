# 06 · 附录：分区、DTB、命令速查

---

## 1. Amlogic（S802）常见分区名

实际名称以 `ls -l /dev/block/platform/*/by-name/` 和备份里的 `partition-table.txt` 为准。下表用于对照，不同固件会有增删。

| 分区名 | 内容 | 是否建议备份 | 说明 |
|---|---|---|---|
| `bootloader` / `uboot` | u-boot 引导程序 | **必须** | 刷坏会无法启动，但可 MaskROM 线刷救回 |
| `env` / `ubootenv` | u-boot 环境变量（bootcmd/bootargs 等） | **必须** | `aml_autoscript` 会改这里；改坏可用 `env default -a` 或线刷恢复 |
| `boot` | Android 内核 + ramdisk | 必须 | 恢复 Android 启动 |
| `recovery` | Recovery 镜像 | 必须 | 恢复出厂/升级入口 |
| `dtb` / `meson1_dtb` | 设备树 | 必须 | Android 启动需要 |
| `misc` | 启动控制块（recovery 标志等） | 建议 | 影响进入 recovery |
| `logo` | 开机 LOGO | 可选 | 不影响功能 |
| `bootargs` | 内核启动参数 | 建议 | 与 env 配合 |
| `param` | 参数区 | 建议 | — |
| `persist` | 传感器/校准数据 | 建议 | 丢失可能导致部分功能异常 |
| `factory` | 出厂数据 | 建议 | — |
| `tee` / `secure` | 安全执行环境/密钥 | 建议 | 刷第三方固件可能失效 |
| `frp` | 恢复出厂保护 | 可选 | — |
| `system` | Android 系统 | 可选（大） | 恢复原厂系统时需要 |
| `cache` | 缓存 | 可选 | — |
| `data` | 用户数据 | 可选（很大） | 应用数据，FAT32 U 盘放不下 |
| `media` / `backup` 等 | 其他 | 按需 | 以实际分区表为准 |

**命令**：

```bash
# Android root shell
ls -l /dev/block/platform/*/by-name/
cat /proc/partitions
cat /proc/cmdline
```

---

## 2. S802 可用 DTB 候选

> 命名规律：S802 = **Meson8**（`meson8-*`），S812 = **Meson8m2**（`meson8m2-*`），S805 = **Meson8b**（`meson8b-*`）。

| 文件名（主线 6.12 实际命名） | 来源板 | 预期 |
|---|---|---|
| `meson8-minix-neo-x8.dtb` | Minix Neo X8（**S802 / meson8**） | **首选**，主线里唯一的 S802 设备树 |
| `meson8m2-mxiii-plus.dtb` | MXIII Plus（S812 / meson8m2） | 次选，电视盒硬件接近但外设/时钟可能不匹配 |
| `meson8b-mxq.dtb` | MXQ（S805 / meson8b）电视盒 | 兜底，外设可能缺 |
| `meson8b-ec100.dtb` | Endless EC-100（S805） | 兜底，外设可能缺 |
| `meson8b-odroidc1.dtb` | ODROID-C1（S805） | 兜底，外设可能缺 |
| `meson8b-mxiii.dtb`、`meson8b-mxiii-plus.dtb` | 老版 balbes150 Aml-s812 镜像命名（S802/S812） | 只在老镜像里有，见到可试 |
| `meson8m2-b860a.dtb` | ZTE B860A（S812，jamyu-li 27.02 镜像默认） | 当前镜像默认值，仅对照 |

查看镜像里有哪些 DTB：

```powershell
# Windows，挂载 U 盘的 FAT 分区后
Get-ChildItem X:\dtb -Filter *.dtb | Select-Object Name
# 或解压镜像后查看
```

```bash
# Linux
ls /boot/dtb/ 2>/dev/null || ls /usr/lib/linux-image-*/ 2>/dev/null
```

---

## 3. 命令速查

### PC 端（PowerShell）

```powershell
# 前置检查
powershell -ExecutionPolicy Bypass -File .\scripts\01-pc-preflight.ps1 -ImagePath "D:\images\s802.img"

# 写盘（推荐）：balenaEtcher → Flash from file 选 image\...minimal.img → Select target 选 U 盘 → Flash
# 写盘（备用脚本）演练
powershell -ExecutionPolicy Bypass -File .\scripts\03-write-usb.ps1 -ImagePath "D:\images\s802.img"

# 写盘（管理员；按提示输入 ERASE）
powershell -ExecutionPolicy Bypass -File .\scripts\03-write-usb.ps1 -ImagePath "D:\images\s802.img" -DiskNumber 3 -ConfirmWrite

# 计算哈希
Get-FileHash .\s802.img -Algorithm SHA256

# 查看磁盘
Get-Disk | Format-Table Number,FriendlyName,BusType,@{n='GB';e={[math]::Round($_.Size/1GB,1)}},IsSystem,IsBoot
```

### 设备端（Android / adb）

```bash
adb connect 192.168.x.x:5555
adb devices
adb shell su -c id
adb push scripts/02-device-backup.sh /data/local/tmp/
adb shell su -c "sh /data/local/tmp/02-device-backup.sh"
adb pull /sdcard/m10-backup D:\M10-backup
adb shell su -c "reboot update"
```

### 设备端（Linux）

```bash
# 系统信息（lsblk: mmcblk0=eMMC, sda=启动 U 盘）
uname -a; cat /etc/os-release; free -m; lsblk; ip a; df -h /
dmesg | grep -iE "usb|mmc|eth|wlan|error" | tail -n 40

# 首次初始化
bash /root/04-post-install.sh --hostname m10 --timezone Asia/Shanghai --with-nginx --ssh-key "ssh-ed25519 AAAA..."

# 隧道
bash /root/05-cloudflared-setup.sh --token-file /root/cf-token --protocol http2
bash /root/05-cloudflared-setup.sh --status
bash /root/05-cloudflared-setup.sh --uninstall

# 健康检查
bash /root/06-healthcheck.sh
bash /root/06-healthcheck.sh --json

# 服务排查
systemctl status cloudflared nginx ssh --no-pager
journalctl -u cloudflared -n 50 --no-pager
ss -lntup
curl -sI http://127.0.0.1:8080
```

### 串口

| 参数 | 值 |
|---|---|
| 波特率 | 115200 |
| 数据位/校验/停止位 | 8N1 |
| 流控 | 无 |
| 电平 | 3.3V（不接 VCC） |

---

## 4. 脚本参数速查

| 脚本 | 参数 | 说明 |
|---|---|---|
| `01-pc-preflight.ps1` | `-ImagePath <img>` | 检查镜像；可省略 |
| | `-ExpectedSha256 <hash>` | 与来源页哈希比对 |
| | `-SkipHash` | 大文件跳过哈希计算 |
| | `-ReportDir <dir>` | 报告目录，默认 `reports\` |
| `01b-inspect-image.ps1` | `-ImagePath <img>` | 必填；支持 `.img/.img.gz/.img.xz`（压缩包需 7z） |
| | `-SkipHash` | 跳过 SHA256 |
| | `-ReportDir <dir>` | 报告目录，默认 `reports\`；退出码 0 可用 / 1 有警告 / 2 不可用 |
| `02b-pc-backup.ps1` | `-Box <ip[:port]>` | 先 `adb connect`（默认补 `:5555`）；省略则用唯一已连接设备 |
| | `-OutDir <dir>` | 拉回 PC 的目录，默认 `backup\m10-backup-<时间>` |
| | `-UsbOut <设备端目录>` | 让盒子把备份写到指定 U 盘目录 |
| | `-All` / `-Data` | 透传给 02 脚本（追加 system+cache / data） |
| | `-Serial <serial>` | 多设备时指定序列号 |
| | `-SkipPull` | 只在盒子上跑，不拉回校验 |
| `03-write-usb.ps1` | `-ImagePath <img>` | 必填；支持 `.img/.img.gz/.img.xz` |
| | `-DiskNumber <n>` | 目标盘号；省略则交互选择 |
| | `-ConfirmWrite` | 真正写入（否则演练） |
| | `-Force` | 跳过 `ERASE` 输入（仅实验环境） |
| `03b-set-dtb.ps1` | `-Drive <X>` | U 盘 FAT 分区的盘符；省略则自动找唯一候选盘 |
| | `-Dtb <name>` | dtb/ 里的文件名（或 .dtb 完整路径）；省略只显示候选 |
| | `-List` | 只列出当前 DTB 设置与候选表 |
| | `-Apply` | 真正写入（否则演练）；自动备份 `.orig`，UTF-8 无 BOM + LF |
| `02-device-backup.sh` | `[outdir]` | 输出目录；默认自动找 U 盘，否则 `/sdcard/m10-backup` |
| | `--all` | 追加备份 `system`、`cache` |
| | `--data` | 追加备份 `data`（很大） |
| `04-post-install.sh` | `--hostname` `--timezone` `--mirror` | 基础设置 |
| | `--ssh-key "KEY"` | 写入 root 公钥并切密钥登录 |
| | `--with-nginx` | 配置 nginx 站点 |
| | `--no-upgrade` | 跳过 apt upgrade |
| | `--swap-mb N` | 无 zram 时的 swapfile 大小 |
| `05-cloudflared-setup.sh` | `--token` / `--token-file` | Dashboard 托管隧道 |
| | `--config <yml>` | 本地管理型隧道 |
| | `--quick <port>` | 临时 trycloudflare 隧道 |
| | `--protocol auto|http2|quic` | 传输协议，默认 http2 |
| | `--status` / `--uninstall` / `--reinstall` | 运维 |
| `06-healthcheck.sh` | `--json` | 输出 JSON；退出码 0/1/2（含根设备是否在 U 盘、系统时钟是否明显错误两项检查） |
| `07-serial-monitor.ps1` | `-ListPorts` | 列出本机 COM 口 |
| | `-Port COM3` | 打开串口抓 TTL 日志；`-Baud` 默认 115200，`-Seconds N` 自动停止，`-LogPath` 默认 `reports\serial-<时间>.log` |
| `08-resize-rootfs.sh` | `--dry-run` | 只显示扩容计划 |
| | `--force` | 允许非 `/dev/sd*` 根设备（默认拒绝 mmcblk，防止误扩 eMMC） |
| | `--device /dev/sda2` | 手动指定根分区（默认从 `findmnt /` 推断） |

---

## 5. 端口与路径

| 项目 | 值 |
|---|---|
| nginx 站点 | `127.0.0.1:8080` |
| 站点根目录 | `/srv/site` |
| 服务用户 | `web` |
| cloudflared 配置（本地模式） | `/etc/cloudflared/config.yml` |
| cloudflared 服务单元 | `/etc/systemd/system/cloudflared.service` |
| 协议 drop-in | `/etc/systemd/system/cloudflared.service.d/10-m10-transport.conf` |
| token 文件 | `/root/cf-token`（权限 600） |
| 初始化日志 | `/var/log/m10-post-install.log` |
| 健康检查脚本 | `/usr/local/sbin/m10-healthcheck.sh` |
| 健康检查定时器 | `m10-healthcheck.timer`（每 15 分钟） |
| cloudflared 指标端口（本地模式示例） | `127.0.0.1:20241` |

---

## 6. 参考链接

**设备与刷机**

- Armbian 社区主题：Armbian for Amlogic S805 and S802/S812 — `https://forum.armbian.com/topic/3023-armbian-for-amlogic-s805-and-s802s812/`
- 150balbes 构建仓库（`armbian-tv` 分支）— `https://github.com/150balbes/build`
- LibreELEC Amlogic 文档（AMLMX box image、uEnv.ini、牙签法）— `https://wiki.libreelec.tv/hardware/amlogic`
- LibreELEC device-trees-amlogic — `https://github.com/LibreELEC/device-trees-amlogic`
- ZNDS 天猫魔盒 M10 评测（接口/配置）— `https://n.znds.com/article/1857.html`
- 天极网 天猫魔盒 M10 参数 — `https://product.yesky.com/product/958/958797/param.shtml`
- ZNDS 天猫魔盒 M10/M11/1S+ S802 线刷包及刷机帖 — `https://www.znds.com/forum.php?mod=viewthread&tid=1264950`
- Linux Deploy（路线 B 的 chroot 工具，APK 在其 Releases 页）— `https://github.com/meefik/linuxdeploy`

**Cloudflare**

- Cloudflare Tunnel 文档 — `https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/`
- 下载与安装 — `https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/downloads/`
- Cloudflare 包仓库（apt 源，含 armhf）— `https://pkg.cloudflare.com/`
- cloudflared GitHub Releases — `https://github.com/cloudflare/cloudflared/releases`

---

## 7. 术语

| 术语 | 含义 |
|---|---|
| MaskROM | Amlogic SoC 内部固化的引导/烧录模式，USB Burning Tool 靠它救砖 |
| `aml_autoscript` | Amlogic vendor u-boot 在 recovery 模式下从 USB 介质（SD 卡槽在 M10 上被取消）查找并执行的脚本 |
| DTB | Device Tree Blob，描述板级硬件（内存、网口、MMC、引脚）的数据 |
| uEnv.ini / uEnv.txt | 社区镜像的启动配置文件，用来选 DTB 和内核参数 |
| `installtointernal` | 旧 LibreELEC/Armbian 脚本，把系统写入 eMMC；本方案明确禁止 |
| CF Tunnel | Cloudflare Tunnel，盒子主动出站建立的加密隧道 |
| Public Hostname | CF 隧道里"公网域名 → 本地服务"的映射 |
| Access | Cloudflare Zero Trust 的访问控制（登录/邮箱验证码等） |
| armhf | 32 位 ARM 硬浮点 ABI，S802（ARMv7-A）使用的用户态 |
