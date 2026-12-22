# 天猫魔盒 M10（Amlogic S802）刷 Linux + Cloudflare Tunnel 完整方案

一套面向 **天猫魔盒 1S+ / M10（Amlogic S802，1GB RAM / 8GB eMMC）** 的刷机与部署工具包：
把盒子从 YunOS 改成 U 盘启动的 Debian/Ubuntu armhf 小服务器，再通过 Cloudflare Tunnel 暴露到公网，不需要公网 IP、不需要路由器端口映射。

> 适用对象：有一定 Linux 和嵌入式折腾经验的人。这不是"一键刷机"软件，而是一套**带检查点、带回退路径的操作程序**——每一步都有验证方法，失败时知道怎么退回去。

---

## 先看结论：能不能做，能做到什么程度

**能做，但有四个硬约束，必须先接受：**

| 约束 | 说明 | 影响 |
|---|---|---|
| **32 位 ARMv7（Cortex-A9）** | Armbian 官方已不支持 S802；社区 ophub 的 `amlogic-s9xxx-armbian` 只支持 S905 及更新芯片，**千万不要用** | 只能用社区遗留镜像（Armbian 5.x/19.x/20.x 的 `Aml-s812` 构建）或自己构建；镜像源大多已下线，需要自备并校验 |
| **没有 SD/TF 卡槽** | M10（1S+）取消了 TF 卡槽，背面只有电源、HDMI、网线、USB×2、Reset、AV；启动介质只能是 **U 盘** | 无法用 SD 卡启动；U 盘启动依赖原厂 u-boot 在 recovery 模式下扫描 USB（需实测）；长期运行要选高耐久 U 盘 |
| **1GB 内存 + 百兆网口 + 8GB eMMC** | 这是 2015 年的电视盒子 | 适合：静态站、反向代理、轻量 API、SQLite、Webhook、CF Tunnel 入口。不适合：数据库、Docker 多容器、Home Assistant 全量、编译、视频转码 |
| **没有 M10 专属 DTB** | 主线/社区内核里没有 `tmall-m10.dtb`，只能用 `meson8b-*`（MXIII 等）近似 | 网口、WiFi、红外、重启/关机可能需要逐个试 DTB，部分功能可能永远不可用；**有线网口是服务器可用性的关键** |

**推荐做法：Linux 只跑在 U 盘上，不动 eMMC。** 原厂 Android 和分区完整保留，拔掉 U 盘就能回到电视盒子；激活多启动只会改写 u-boot 环境变量，最坏情况也能用 USB Burning Tool + 原厂固件救回。

**如果你不想承担刷机风险**：先看 [docs/00](docs/00-可行性与硬件评估.md) 里的"路线 B：root + Linux Deploy/chroot"，不刷 bootloader 也能先把 Cloudflare Tunnel 和站点跑起来验证需求，之后再决定是否上 U 盘原生 Linux。

---

## 交付物

```
M10-S802/
├── README.md                      ← 本文件
├── image/                         ← 从 Release 下载后放置的写盘镜像（不提交到 Git）
├── assets/                        ← aml_autoscript（03b -Apply 时自动复制到 U 盘 FAT 根目录）
├── docs/
│   ├── 00-可行性与硬件评估.md     硬件规格、生态现状、三条路线对比、性能预期
│   ├── 01-前置准备与检查清单.md   物料、ADB/root、备份、镜像获取与写盘
│   ├── 02-刷机流程-U盘启动Linux.md  启动原理、DTB 选择、牙签法、首次登录、排错
│   ├── 03-Linux-系统初始化.md     换源、zram、SSH、防火墙、nginx、U 盘寿命
│   ├── 04-Cloudflare-Tunnel-集成.md 创建隧道、Public Hostname、Access、排错
│   ├── 05-风险与救砖恢复.md       风险矩阵、各类失败场景的恢复步骤
│   ├── 06-附录-分区-DTB-命令速查.md
│   ├── 07-准备清单.md             按顺序的物料/账号/公网准备清单（必需/可选标注）
│   └── 08-备选路线B-Linux-Deploy.md 原厂 u-boot 不认 U 盘时的兜底：Android root + chroot 跑 nginx/cloudflared
├── scripts/
│   ├── 00-menu.ps1                PC 端菜单（调用下面各 PC 脚本）
│   ├── 01-pc-preflight.ps1        PC 前置检查（只读，生成报告）
│   ├── 01b-inspect-image.ps1      镜像体检（只读）：分区表、FAT 内容、aml_autoscript、uEnv、DTB 候选
│   ├── 02-device-backup.sh        设备端（Android/root）分区备份
│   ├── 02b-pc-backup.ps1          PC 端备份封装：adb push → su 运行 → pull → 逐项校验 MANIFEST
│   ├── 03-write-usb.ps1           PC 端安全写 U 盘（默认演练，需确认才写）
│   ├── 03b-set-dtb.ps1            PC 端列出/切换 U 盘上的 DTB（UTF-8 无 BOM + LF，自动备份）
│   ├── 04-post-install.sh         设备端 Linux 首次初始化
│   ├── 05-cloudflared-setup.sh    设备端安装/配置 Cloudflare Tunnel
│   ├── 06-healthcheck.sh          设备端健康检查（文本 / JSON）
│   ├── 07-serial-monitor.ps1      PC 端 TTL 串口抓日志（115200 8N1，免装 PuTTY）
│   └── 08-resize-rootfs.sh        设备端把根分区/文件系统扩到整张 U 盘
├── config/
│   ├── cloudflared-config.example.yml  本地管理型隧道配置模板
│   ├── nginx-site.example.conf         nginx 站点模板（仅监听 127.0.0.1:8080）
│   ├── cloudflared-http2.override.conf 强制 HTTP/2 的 systemd drop-in
│   ├── m10-healthcheck.service         健康检查 systemd 服务
│   └── m10-healthcheck.timer           每 15 分钟运行
└── reports/                       脚本生成的检查报告（运行时产生）
```

---

## 镜像下载

本仓库的 [v1.0.0 Release](https://github.com/yuqingshuo/M10-S802-Github/releases/tag/v1.0.0) 提供以下附件：

- `Armbian-unofficial_27.02.0-trunk_Aml-s812-b860a_bookworm_current_6.12.28_minimal.img`（1.7 GB）
- 同名的 `.sha` 校验文件
- 同名的 `.txt` 镜像说明文件

下载后请把三个文件放到仓库目录下的 `image\` 文件夹。镜像 SHA256：

```text
b1a929b679c9901444705a5f9418f4254d5561cfa1360d88074cefd7b0219fda
```

镜像超过 GitHub 普通仓库单文件 100 MB 的限制，因此作为 Release 附件发布。下载后请先核对 SHA256，再执行 `scripts/01b-inspect-image.ps1` 检查镜像。

---

## 快速开始（按顺序）

```text
阶段 0  评估       读 docs/00，确认走哪条路线（B 路线兜底见 docs/08）
阶段 1  PC 检查    powershell -ExecutionPolicy Bypass -File .\scripts\01-pc-preflight.ps1 -ImagePath <你的镜像.img>
                    powershell -ExecutionPolicy Bypass -File .\scripts\01b-inspect-image.ps1 -ImagePath <镜像>   # 只读体检：分区/FAT/aml_autoscript/DTB
阶段 2  设备备份    powershell -ExecutionPolicy Bypass -File .\scripts\02b-pc-backup.ps1 -Box <盒子IP>
                    （等价手工：adb push scripts/02-device-backup.sh /data/local/tmp/ → adb shell su -c "sh ..." → adb pull）
阶段 3  写 U 盘    【推荐】balenaEtcher：Flash from file 选 image\...minimal.img → 选 U 盘 → Flash（自动 Validate）
                   【备用】powershell -ExecutionPolicy Bypass -File .\scripts\03-write-usb.ps1 -ImagePath <镜像>
                           （默认演练；确认后加 -ConfirmWrite，按提示输入 ERASE）
阶段 4  改 DTB     powershell -ExecutionPolicy Bypass -File .\scripts\03b-set-dtb.ps1 -List
                   powershell -ExecutionPolicy Bypass -File .\scripts\03b-set-dtb.ps1 -Dtb meson8-minix-neo-x8.dtb -Apply
                   （优先 meson8-minix-neo-x8 → meson8m2-mxiii-plus → meson8b-* 兜底；安全改写 armbianEnv.txt/uEnv.ini/uEnv.txt 或复制 dtb.img，UTF-8 无 BOM + LF，并保留 .orig；-Apply 时自动补 aml_autoscript）
阶段 5  牙签启动   断电 → 插盘 → 顶住 reset 孔 → 通电 → 5~7 秒后松开；看不清日志就接 TTL：
                   powershell -ExecutionPolicy Bypass -File .\scripts\07-serial-monitor.ps1 -Port COM3
阶段 6  首次登录   ssh root@<盒子IP>（默认密码 1234，首次强制改密）
阶段 7  系统初始化  scp scripts/04-post-install.sh scripts/05-cloudflared-setup.sh scripts/06-healthcheck.sh scripts/08-resize-rootfs.sh root@<IP>:/root/
                    ssh root@<IP> "bash /root/04-post-install.sh --with-nginx --ssh-key 'ssh-ed25519 AAAA...'"
                    ssh root@<IP> "bash /root/08-resize-rootfs.sh --dry-run && bash /root/08-resize-rootfs.sh"   # 根分区扩到整张 U 盘
阶段 8  CF Tunnel  在 Zero Trust 建隧道拿 token → 写入 /root/cf-token → bash 05-cloudflared-setup.sh --token-file /root/cf-token
阶段 9  验收        bash 06-healthcheck.sh；浏览器打开 https://你的域名
```

**出问题先做这件事**：拔掉 U 盘重新上电。如果能回到 Android，说明 eMMC 没坏，只是 U 盘上的系统没起来——按 [docs/02](docs/02-刷机流程-U盘启动Linux.md) 的排错表处理。如果拔盘也不开机，按 [docs/05](docs/05-风险与救砖恢复.md) 走恢复流程。

---

## 关键提醒（请务必读完）

1. **备份优先于一切**。没有 `02-device-backup.sh` 的分区备份，不要碰 bootloader 或 u-boot 环境。
2. **不要执行 `installtointernal`，不要 dd 写 eMMC**。Amlogic 的私有分区布局在新内核里不可识别，写 eMMC 是变砖的主要来源。
3. **不要下载 ophub / `amlogic-s9xxx-armbian` 的镜像**。它们面向 S905 及更新的 64 位芯片，刷到 S802 上不会启动。
4. **镜像来源要自己校验**。社区镜像、第三方固件多来自网盘，先核对 SHA256，尽量在虚拟机或沙箱里检查后再用。
5. **老内核有安全代价**。S802 能跑的 Linux 内核多是 3.10/4.x/5.x，早已没有安全更新。因此：防火墙默认拒绝入站、SSH 只允许密钥、管理面只走 Cloudflare Access，不要把 22/80/443 直接映射到公网。
6. **合规**。家宽对外提供服务可能违反运营商条款；面向公众的网站服务在中国大陆涉及 ICP 备案等要求；Cloudflare 免费版无 SLA。请只用于个人学习、测试或合规的自有服务，不要托管违法内容。

---

## 环境与验证说明

- PC 端脚本面向 **Windows 10/11 + PowerShell 5.1**；Linux/macOS 用户可直接用 `dd` 写盘并手动执行 `.sh` 脚本。
- 设备端脚本面向 **Debian/Ubuntu armhf**（兼容 2016–2020 年的老镜像），需要 systemd。
- 本仓库的脚本经过语法检查与本地冒烟测试；**刷机流程本身无法在没有真机的情况下端到端验证**，文档中凡属"需要实测确认"的项（u-boot 是否扫描 USB 并执行 `aml_autoscript`、DTB、网口 PHY、WiFi）都已明确标注。请按阶段逐项验证，不要跳步。
- 参考信息来源：Armbian 社区论坛 S805/S802/S812 主题、LibreELEC Amlogic 文档、Cloudflare One 文档与 `pkg.cloudflare.com`、`cloudflared` GitHub Releases、ZNDS 天猫魔盒 M10 评测与刷机帖（2025-11 仍可查）。详见 [docs/06](docs/06-附录-分区-DTB-命令速查.md)。

---

## 免责声明

刷机有风险，可能导致设备无法启动、数据丢失或保修失效。本方案提供的脚本和步骤按"现状"提供，不构成对任何设备一定成功的保证。请在充分理解每一步的前提下操作，并自行承担后果。
