# assets —— 随工具包附带的小文件

## `aml_autoscript`

- 来源：<https://github.com/jamyu-li/Armbian-on-B860A-S812-TVBOX> 仓库 `aml_autoscript/aml_autoscript`（2026-12-22 下载）。
- 大小：766 字节；SHA256：`81e54dd23d8ab55f582d5ff32c8eb10212343f5e16ac38070f21c5f871a84288`。
- 作用：Amlogic 原厂 U-Boot 在 recovery 模式下执行 `aml_autoscript`，它把 `bootcmd` 改成从 U 盘（`usb 0..3`）加载并执行 `s805_autoscript`，然后 `saveenv; reset`。
- 为什么需要：`jamyu-li` 的 27.02 镜像 FAT 启动分区里只有 `s805_autoscript`、`boot.cmd`、`armbianEnv.txt`，**没有 `aml_autoscript`**（`01b-inspect-image.ps1` 会因此报 FAIL）。
- 怎么用：
  - `03b-set-dtb.ps1 ... -Apply` 会自动把本文件复制到 U 盘 FAT 根目录（若那里没有）；
  - 或手工复制到 U 盘 FAT 分区根目录（与 `s805_autoscript`、`uImage` 同级）。
- 来源脚本 `aml_autoscript_b860a.cmd` 也一并放在这里，仅作对照，不需要拷到 U 盘。
