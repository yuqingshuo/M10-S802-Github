# 02 · 刷机流程：U 盘启动 Linux

前提：已完成 [01 · 前置准备](01-前置准备与检查清单.md)，U 盘已写好并设置好第一个 DTB。

---

## 镜像从哪来（2026-12 核实）

原始 balbes150 下载页 `users.armbian.com/balbes150` 已下线。他的源码仓库 [`150balbes/build`](https://github.com/150balbes/build)（默认分支 `armbian-tv`）仍在更新、仍支持 meson8 系列，但**没有 Releases**，只能自己编（或看仓库 wiki/issue 里别人分享的链接）。

目前能直接下载、确认仍可访问的 Aml-s812 预编译镜像（32 位 armhf，内核 6.12.x）：

- **GitHub：`jamyu-li/Armbian-on-B860A-S812-TVBOX`** — <https://github.com/jamyu-li/Armbian-on-B860A-S812-TVBOX/releases>
  - 作者为 ZTE B860A（同样是 Amlogic S812，Android 4.4.2）做的 Armbian 非官方构建，用 Armbian build 框架 + 主线 6.12 内核；已实测 27.02 镜像结构：200MB FAT16 启动分区（`s805_autoscript`、`boot.cmd`、`armbianEnv.txt`、`uImage`、`uInitrd`、`dtb/` 8 个 dtb）+ 1.4GB ext4 rootfs。
  - 默认 root 密码 `1234`。**注意**：27.02 镜像 FAT 里**没有 `aml_autoscript`**（恢复模式靠它拉起 `s805_autoscript`），仓库 `aml_autoscript/` 里提供了该文件；本工具包已把它收进 `assets/aml_autoscript`，写盘后 `03b-set-dtb.ps1 ... -Apply` 会自动复制到 FAT 根目录。
  - **选 `*_with_wifi_*`**（支持板载 WiFi，不碰 eMMC）；**不要选 `*_with_emmc_*`**（那一版面向"装进 eMMC"，违背本工具包"Linux 只跑 U 盘"的原则）。
  - 2026-12-04 版（Armbian 27.02，内核 6.12.28）以 `.tar.xz` 发布（里面是 `.img`）；2026-07-07 版（26.08）是 `.img.xz`。本仓库的 `01b` / `03` 脚本两种都支持。
  - **版本命名注意**：上游发布页的附件名带 `_with_wifi` / `_with_emmc`，但解压出来的 `.img` 名字里**没有**这一段（统一叫 `..._minimal.img`）。所以看 `.img` 文件名分不出是哪个包，要用包名、`.img.sha`（27.02 实测 `b1a929b6…fd7b0219fda`）和 `.img.txt`（里面 `Board: Aml-s812-b860a`、`Boot partition type: fat (200 MB)`）来核对。本目录 `image/` 里的 `.img` 就来自 `with_wifi` 的 bookworm 包（`with_wifi` 包内 `.img.sha` = `b1a929b6…`）。
  - **信任边界**：这是个人小仓库（jamyu-li，2026-12 发布，star/fork 很少）用 Armbian build 框架出的非官方包。SHA256 对得上只说明文件与发布页一致、传输没坏，**不代表镜像经过审计**。先只读跑 `01-pc-preflight.ps1` / `01b-inspect-image.ps1`，备份好原机再写盘；Cloudflare token、SSH 私钥不要贴进聊天或提交到任何仓库。

  | 文件（20261204） | 大小 | SHA256 |
  |---|---|---|
  | `Armbian-unofficial_27.02.0-trunk_Aml-s812-b860a_bookworm_current_6.12.28_minimal_with_wifi.tar.xz` | 336 MB | `71851b150212355d5e965b9867b0974ffe9c77a679351b83437cc4e74cf56257` |
  | `Armbian-unofficial_27.02.0-trunk_Aml-s812-b860a_trixie_current_6.12.28_minimal_with_wifi.tar.xz` | 347 MB | `094ccab1e59bd73a65f7369c91ea0d947561c0b5a4ab30a40efc7891330179ee` |

  > 这两个 SHA256 来自 GitHub Releases API 的 `digest` 字段（2026-12-22 查询），是 `.tar.xz` 的 hash。下载后先 `certutil -hashfile <文件> SHA256` 核对，再跑 `01b-inspect-image.ps1`。

  - **重要提醒（板级差异）**：这是 B860A 的 DTB（默认 `meson8m2-b860a.dtb`，由 `armbianEnv.txt` 里的 `dtb_file=/dtb/...` 选择；`03b-set-dtb.ps1` 已支持直接改这个文件），不是 M10 的。27.02 镜像 `dtb/` 实际只有：`meson6-atv1200`、`meson8-minix-neo-x8`、`meson8b-ec100`、`meson8b-mxq`、`meson8b-odroidc1`、`meson8b-onecloud`、`meson8m2-b860a`、`meson8m2-mxiii-plus`（没有老命名 `meson8b-mxiii.dtb`）。
  - **DTB 命名先理清**：Amlogic 里 S802 = **Meson8**（`meson8-*`），S812 = **Meson8m2**（`meson8m2-*`），S805 = **Meson8b**（`meson8b-*`）。主线 6.12 里唯一的 S802 板子是 **`meson8-minix-neo-x8.dtb`**（Minix Neo X8，meson8），所以它排第一；`meson8b-*` 是 S805 的板子（`meson8b-mxq` 是 S805 电视盒），只能兜底。写盘后用 `03b-set-dtb.ps1 -List` 确认，再按 **`meson8-minix-neo-x8.dtb` → `meson8m2-mxiii-plus.dtb`（S812 电视盒，硬件最接近）→ `meson8b-mxq.dtb` → `meson8b-ec100.dtb` → `meson8b-odroidc1.dtb`** 的顺序试。网口 PHY、指示灯、红外不一定一次匹配，先求"能进系统 + 网口通 + SSH 上得去"。
  - **核心未知项（只能真机验证）**：M10 原厂 u-boot 在 recovery 下认不认 U 盘、会不会执行 `aml_autoscript`、哪个 DTB 能让网口起来——这些仓库作者也声明"无法在没有真机的情况下端到端验证"。强烈建议备一根 **CH340G 等 USB-TTL 串口线**（3.3V 电平），接 GND/TX/RX，115200 8N1，用 `scripts/07-serial-monitor.ps1 -Port COMx` 看日志；没有串口就只能靠网口灯 + 路由器 DHCP 列表 + HDMI 盲试。

- **老 Aml-s812 镜像（2020 年，5.6/5.8 内核，如 `Armbian_20.05.3_Aml-s812_buster_legacy_5.6.0`）**：只在社区转存里出现——Armbian 论坛、恩山/right.com.cn、ZNDS、4pda、网盘分享。链接失效快、文件来源杂，下载后**必须**过一遍 `01b-inspect-image.ps1` 再写盘。

- **都不满意 / 想自己编**：`git clone --depth=1 -b armbian-tv https://github.com/150balbes/build` 后按仓库 README 用 `./compile.sh`（或参考 `jamyu-li` 仓库把 `config/boards/*.tvb` 换成 Aml-s812 板型）自己出镜像。需要 Linux 构建机或 Docker，耗时以小时计。

---

## 0. 先理解启动链路（能省一半排查时间）

```text
上电
 └─ 原厂 U-Boot（Amlogic vendor 2015.01，eMMC 里）
     ├─ 正常启动 ──→ Android / YunOS（eMMC）
     └─ 触发 recovery（reset 键按住上电，或 root 下 reboot update）
         ├─ 查找 USB 介质上的 aml_autoscript（或 update.zip）
         ├─ 执行脚本：设置 bootcmd / 加载内核
         └─ 加载 zImage/Image + dtb + initrd（来自 U 盘 FAT 分区）
             └─ 挂载 U 盘上的 rootfs ──→ Debian / Ubuntu
```

几个推论：

1. **eMMC 里的 Android 没有被删除**，只是 u-boot 的启动顺序被改了。拔掉 U 盘，通常就回到 Android。
2. **DTB 是关键**。u-boot 把设备树交给内核，DTB 不对应 M10 的硬件，就会出现"串口有输出但卡住""找不到网口/U 盘""黑屏无输出"。
3. **"没有 HDMI 画面"不等于没启动**。S802 的 Linux 可能没有配置显示输出，但系统、网口、SSH 已经起来了。优先看网口灯、路由器 DHCP 列表、串口日志。
4. **`aml_autoscript` 只在 recovery 模式被执行**。正常上电时 u-boot 仍然走 Android；所以第一次必须用 reset 键（或 `reboot update`）触发。

---

## 阶段 1：探针启动（不改 eMMC）

目标：用最小的改动确认"U 盘能被引导、DTB 至少能进内核"。

1. 盒子断电，只插入写好系统的 U 盘（HDMI 可留着看画面）；两个 USB 口都试，优先靠近网口的那个。
2. 找到机身侧面的 reset 小孔，用牙签顶住里面的按键**不要松手**。
3. 接通电源，保持顶住约 **5–7 秒**，然后松开。
   - 观察：电源灯/指示灯是否变化、HDMI 是否出现企鹅/内核日志/登录提示、网口灯是否闪烁。
   - 不同 u-boot 的时机不一样，5–7 秒是 LibreELEC 文档给的经验值；第一次可以试 3 秒、5 秒、8 秒。
4. 等待 2–5 分钟（首次启动要初始化文件系统、生成 SSH key，U 盘慢）。
5. 在路由器管理页或 PC 上找新设备：

```bash
# Windows
arp -a | findstr "192.168."
# Linux/macOS
ip neigh
# 或者直接扫 22 端口（需要 nmap）
nmap -p 22 --open 192.168.1.0/24
```

6. 如果找到了新 IP，直接 SSH：

```bash
ssh root@192.168.x.x
# 默认密码：1234（Armbian 传统默认值）
# 首次登录会强制修改 root 密码，并提示创建普通用户；按提示操作
```

> 没有 HDMI 画面但能 SSH：正常，继续。
> 有 HDMI 画面但卡在某一行：拍照/抄下最后几行，对照下面的排错表，多半是 DTB 或 rootfs 参数问题。

---

## 阶段 2：DTB 选择（迭代）

如果阶段 1 黑屏/卡住/SSH 连不上，先换 DTB。每次只改一个变量：

1. 断电，拔出 U 盘，插到 PC。
2. 编辑 FAT 分区的 `uEnv.ini`（或 `uEnv.txt` / 根目录 `dtb.img`，取决于镜像格式）。在 Windows 上推荐直接用 `scripts\03b-set-dtb.ps1 -List` 看候选、`-Dtb <名字> -Apply` 切换（见 [docs/01 第 9.2 节](01-前置准备与检查清单.md)）。
3. 换下一个候选 DTB，保存（UTF-8 无 BOM，LF）。
4. 插回盒子，重复阶段 1。

**S802 候选 DTB**（以镜像 `dtb/` 目录里实际存在的文件为准）：

| 优先级 | 文件名（主线 6.12 实际命名） | 说明 | 27.02 镜像里有？ |
|---|---|---|---|
| 1 | `meson8-minix-neo-x8.dtb` | Minix Neo X8（**S802 / meson8**），主线里唯一的 S802 板，首选 | ✅ 有 |
| 2 | `meson8m2-mxiii-plus.dtb` | MXIII Plus（S812 / meson8m2），电视盒硬件最接近，能启动但外设/时钟可能不匹配 | ✅ 有 |
| 3 | `meson8b-mxq.dtb` | MXQ（S805 / meson8b）电视盒，仅兜底 | ✅ 有 |
| 4 | `meson8b-ec100.dtb` | Endless EC-100（S805），仅兜底 | ✅ 有 |
| 5 | `meson8b-odroidc1.dtb` | ODROID-C1（S805），仅兜底 | ✅ 有 |
| — | `meson8b-mxiii.dtb` / `meson8b-mxiii-plus.dtb` | 老版 balbes150 Aml-s812 镜像的旧命名（S802/S812），老镜像里见到可试 | ❌ 无（主线已改名/移除） |
| — | `meson8m2-b860a.dtb` | 当前镜像默认值（B860A 专用），M10 上仅作对照基线 | ✅ 有（默认） |

**判断 DTB 是否"基本可用"**：

- 串口能看到内核日志持续输出，而不是在 `Starting kernel ...` 后立刻停住
- 能看到 `usb-storage` / `sda`（U 盘）与 `mmcblk0`（eMMC）初始化成功
- 能挂载 rootfs 并出现登录提示/SSH
- 网口灯亮，`ip a` 能看到 `eth0`

**判断 DTB "部分可用"**：

- 能启动但没网口 → 用 USB 有线网卡（RTL8152 等主线支持好的）先跑起来
- 能启动但重启/关机无效 → 用 `reboot -f` 或断电；不影响服务器运行
- WiFi/红外不可用 → 服务器不需要，忽略

**如果所有候选都不行**：

- 确认镜像确实是 S802/S812 的（不是 S905 的）
- 确认 `aml_autoscript` 存在且 u-boot 确实执行了它（串口日志里应能看到脚本输出或 `aml_autoscript` 字样）
- 确认 U 盘 FAT 分区可读（换一个 U 盘、换个 USB 口重写）
- 考虑"先刷社区 root 固件"再试（root 固件通常带可用的本地升级入口，能可靠触发 recovery）
- 仍不行 → 回到 [docs/00](00-可行性与硬件评估.md) 的路线 B（Android root + Linux Deploy），或放弃原生 Linux

---

## 阶段 3：首次登录与基础检查

登录后先做一轮"体检"，把结果记下来（后面排查会用到）：

```bash
uname -a                    # 内核版本与架构，应为 armv7l
cat /etc/os-release         # 发行版与代号
free -m                     # 内存，应约 900+ MB 可用
lsblk                       # 应看到 mmcblk0（eMMC）与 sda（U 盘）
ip a                        # 有线网口是否拿到 IP
dmesg | grep -iE "usb|mmc|eth|wlan|error" | tail -n 40
cat /proc/device-tree/model 2>/dev/null; echo
```

**关键检查**：

- `uname -m` 必须是 `armv7l`（32 位）；如果是 `aarch64` 说明拿错镜像了
- 根文件系统应挂在 U 盘上：`findmnt /` 或 `df -h /` 看设备名（`/dev/sda2` 之类）
- 不要动 `/dev/mmcblk0`（eMMC），也不要随意动 `/dev/sda`（系统 U 盘），除非你已经明确知道自己在做什么
- **根分区没占满 U 盘？**（`df -h /` 的容量明显小于 U 盘标称容量）把 `scripts/08-resize-rootfs.sh` 传上来，先 `bash 08-resize-rootfs.sh --dry-run` 看计划，确认根设备是 `/dev/sdX2` 后再 `bash 08-resize-rootfs.sh`；它会把根分区和文件系统扩到整张 U 盘，默认拒绝 mmcblk（eMMC）设备

**改密码**（如果首次登录没强制）：

```bash
passwd
```

**记录网络信息**，方便以后固定 IP：

```bash
ip -4 addr show scope global
ip route
cat /etc/resolv.conf
```

> 建议在路由器里给盒子做 DHCP 静态绑定（按 MAC），不要直接在盒子里配静态 IP——换网络/换路由器时更不容易失联。

---

## 阶段 4：系统验收（刷机完成的标准）

| 项目 | 验证命令 | 通过标准 |
|---|---|---|
| 启动 | 断电再上电（不按 reset） | 能自动进 Linux；若仍进 Android，说明多启动未持久化，需要重新触发一次或检查 `aml_autoscript` |
| 网络 | `ping -c3 1.1.1.1`、`ping -c3 one.one.one.one` | 网关、外网、DNS 都通 |
| SSH | 从 PC `ssh root@<ip>` | 能登录 |
| 存储 | `df -h /`、`dmesg | grep -iE "usb|mmc"` | 根分区已扩展到整张 U 盘；无 usb-storage / mmc 错误 |
| 温度 | `cat /sys/class/thermal/thermal_zone*/temp` | 空载 < 60°C，负载 < 75°C |
| 重启 | `reboot` | 能重新起来（不行就用 `reboot -f`，记入已知问题） |
| 拔盘回退 | 断电拔盘再上电 | 能回 Android（验证 eMMC 未损坏） |

验收通过后，进入 [03 · Linux 系统初始化](03-Linux-系统初始化.md)。

---

## 故障排查表

| 症状 | 可能原因 | 处理 |
|---|---|---|
| 通电后直接进 Android，U 盘没被理睬 | reset 时机不对 / `aml_autoscript` 缺失 / u-boot 未触发 recovery | 重试 3/5/8 秒；确认 FAT 分区有 `aml_autoscript`；root 下 `reboot update`；换盘重写 |
| 卡在开机 LOGO | DTB 不对 / 内核不兼容 / rootfs 挂载失败 | 换 DTB；换镜像（内核 5.x 的 buster/bullseye 构建优先）；串口看最后输出 |
| 黑屏，网口灯不亮，SSH 不通 | 内核没起来 / 电源不足 / U 盘不兼容 | 换原装电源；换盘；接串口看是否有输出 |
| 串口停在 `Starting kernel ...` | DTB 或内核参数错误 | 换 DTB；检查 `uEnv.ini` 的 `bootargs` 是否被改坏 |
| 能进系统但没有 `eth0` | DTB 的网口节点/PHY 不匹配 | 换 DTB；插 USB 有线网卡；检查 `dmesg | grep -i eth` |
| 能进系统但只有 WiFi 不工作 | SDIO WiFi 驱动/固件缺失 | 服务器用有线；忽略 WiFi |
| SSH 提示 host key 变更 | 重写了 U 盘/换了系统 | `ssh-keygen -R <ip>` 后重连 |
| 启动很慢（>5 分钟） | 杂牌 U 盘 / 首次初始化 / fsck | 等首次完成；换高耐久 U 盘；看 `dmesg` 是否有 usb 超时或重置 |
| 运行一段时间后卡死/掉盘 | 供电不足 / U 盘过热或损坏 / 温度过高 | 换电源、加散热、换盘；`dmesg | grep -iE "usb|sd "` 看错误 |
| `reboot` 后起不来，断电再上电正常 | S8xx 电源管理/看门狗问题 | 用 `reboot -f`；或直接断电重启；在 systemd 里配置 `Reboot` 行为（见 docs/03） |
| 卡在 `random: crng init done` 之前 | 内核熵不足（无 RTC/无硬件随机数） | 等待；安装 `haveged`（若源里有）或使用较新内核 |

---

## 串口调试（强烈建议）

S802 的 u-boot 与内核日志默认从 UART 输出，波特率 **115200 8N1**。M10 主板上有 UART 测试点（需拆机，具体位置查拆机图或用万用表找 GND/TX/RX），接 CH340G 模块：

- 模块 GND ↔ 主板 GND
- 模块 RXD ↔ 主板 TX
- 模块 TXD ↔ 主板 RX
- **不要接 VCC**（板子自己供电）

在 PC 上打开串口（PuTTY / MobaXterm，115200），上电即可看到 u-boot 与内核日志。它能把"猜 DTB"变成"看日志定位"，是这类老盒子折腾里最值的一笔投入。

不想装 PuTTY 的话，仓库自带 PowerShell 串口抓日志脚本（115200 8N1、无流控，自动存到 `reports\serial-<时间>.log`）：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\07-serial-monitor.ps1 -ListPorts
powershell -ExecutionPolicy Bypass -File .\scripts\07-serial-monitor.ps1 -Port COM3
```

先运行它，再给盒子上电；Ctrl+C 结束，日志文件会保留，方便对照排错表或贴到论坛求助。

---

## 这一阶段不要做的事

- ❌ 不要运行 `installtointernal` 或任何写 eMMC 的脚本
- ❌ 不要在 Android 里格式化 U 盘
- ❌ 不要用 `fw_setenv` 乱改 u-boot 环境变量（除非你清楚 `bootcmd`/`bootargs` 的当前值，先 `fw_printenv` 备份）
- ❌ 不要同时改 DTB、`bootargs`、内核三个变量——一次只改一个
- ❌ 不要把 `amlogic-s9xxx` 的镜像写进 U 盘再试

下一步：[03 · Linux 系统初始化](03-Linux-系统初始化.md)
