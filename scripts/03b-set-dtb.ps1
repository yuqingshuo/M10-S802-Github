#Requires -Version 5.1
<#
.SYNOPSIS
    List the DTB candidates on the mounted USB boot partition and switch the
    one the M10 (Amlogic S802) will use - safely (UTF-8 no BOM, LF, with backup).

.DESCRIPTION
    After 03-write-usb.ps1 has written the image, Windows mounts the FAT boot
    partition of the USB drive. This script edits the DTB selection there:

      * uEnv.ini      -> sets  dtb_name=/dtb/<name>
      * uEnv.txt      -> sets  fdtfile=<name>  (keeps a /dtb/ prefix if present)
      * armbianEnv.txt -> sets dtb_file=/dtb/<name>  (Armbian mainline layout,
                          e.g. the jamyu-li Aml-s812-b860a 27.02 images)
      * none of them  -> copies <name> to the root as dtb.img

    With -Apply it also copies assets\aml_autoscript to the FAT root when the
    image does not ship it (Amlogic recovery executes aml_autoscript, which then
    chain-loads s805_autoscript / boot.cmd).

    The original file is kept once as <file>.orig. Output is always written as
    UTF-8 without BOM with LF line endings, so u-boot / Linux can parse it.
    Dry-run is the default: nothing is modified unless -Apply is given.

.PARAMETER Drive
    Drive letter of the USB FAT partition (e.g. X or X:). If omitted, the
    script looks for a removable drive that contains aml_autoscript / uEnv.ini /
    uEnv.txt / dtb and picks it when it is the only candidate.

.PARAMETER Dtb
    DTB file name inside the dtb/ folder (e.g. meson8-minix-neo-x8.dtb), or a full
    path to a .dtb file. Omit it (with -List or alone) to just show candidates.

.PARAMETER List
    Only show the current DTB setting and the available candidates.

.PARAMETER Apply
    Really write the change. Without it the script only shows what it would do.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\scripts\03b-set-dtb.ps1 -List

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\scripts\03b-set-dtb.ps1 -Dtb meson8-minix-neo-x8.dtb -Apply

.NOTES
    Project: M10-S802 Linux toolchain
#>
[CmdletBinding()]
param(
    [string]$Drive = "",
    [string]$Dtb = "",
    [switch]$List,
    [switch]$Apply
)

$ErrorActionPreference = "Stop"

# Order matters: S802 = Meson8, S812 = Meson8m2, S805 = Meson8b.
# meson8-minix-neo-x8 is the only mainline Meson8 (S802) board, so it goes
# first; the meson8b-* files are S805 boards and only a fallback.
$PreferredOrder = @(
    "meson8-minix-neo-x8.dtb",
    "meson8b-mxiii.dtb",
    "meson8m2-mxiii-plus.dtb",
    "meson8b-mxiii-plus.dtb",
    "meson8b-mxq.dtb",
    "meson8b-ec100.dtb",
    "meson8b-odroidc1.dtb"
)
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Test-BootDrive {
    param([string]$Root)
    foreach ($marker in @("aml_autoscript", "aml_autoscript.zip", "uEnv.ini", "uEnv.txt", "armbianEnv.txt", "s805_autoscript", "boot.cmd", "dtb")) {
        if (Test-Path -LiteralPath (Join-Path $Root $marker)) { return $true }
    }
    return $false
}

function Get-BootDriveCandidates {
    $list = @()
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        if (-not $d.IsReady) { continue }
        if ($d.DriveType -ne [System.IO.DriveType]::Removable -and $d.DriveType -ne [System.IO.DriveType]::Fixed) { continue }
        $root = $d.RootDirectory.FullName
        if (Test-BootDrive -Root $root) {
            $list += [pscustomobject]@{
                Letter = $d.Name.TrimEnd('\').TrimEnd(':')
                Root   = $root
                Label  = $d.VolumeLabel
                Type   = [string]$d.DriveType
            }
        }
    }
    return $list
}

function Resolve-Root {
    param([string]$DriveSpec)

    if (-not [string]::IsNullOrWhiteSpace($DriveSpec)) {
        $letter = $DriveSpec.Trim().TrimEnd('\').TrimEnd(':')
        if ($letter.Length -ne 1) { throw "Invalid -Drive '$DriveSpec'. Use a single drive letter such as X or X:." }
        $root = "${letter}:\"
        if (-not (Test-Path -LiteralPath $root)) { throw "Drive $root does not exist." }
        return $root
    }

    $cands = @(Get-BootDriveCandidates)
    if ($cands.Count -eq 0) {
        throw "No mounted drive with aml_autoscript / uEnv.ini / uEnv.txt / armbianEnv.txt / dtb found. Plug in the USB drive; if Windows shows 'You need to format the disk', click Cancel and assign a drive letter in Disk Management (do NOT format)."
    }
    if ($cands.Count -gt 1) {
        $desc = ($cands | ForEach-Object { "$($_.Letter): ($($_.Label))" }) -join ", "
        throw "Several candidate drives found: $desc. Pick one with -Drive X."
    }
    return $cands[0].Root
}

function Get-DtbDir {
    param([string]$Root)
    foreach ($n in @("dtb", "dtbs")) {
        $p = Join-Path $Root $n
        if (Test-Path -LiteralPath $p -PathType Container) { return $p }
    }
    return $null
}

function Get-DtbFiles {
    param([string]$Root)
    $dir = Get-DtbDir -Root $Root
    if ($null -eq $dir) { return @() }
    return @(Get-ChildItem -LiteralPath $dir -Filter "*.dtb" -File -ErrorAction SilentlyContinue | Sort-Object Name)
}

function Get-DtbRank {
    param([string]$Name)
    $idx = [Array]::IndexOf($PreferredOrder, $Name.ToLowerInvariant())
    if ($idx -ge 0) { return $idx }
    if ($Name -match '^meson8b-') { return 90 }
    if ($Name -match '^meson8') { return 91 }
    return 99
}

function Read-TextFile {
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = $Utf8NoBom.GetString($bytes)
    if ($hasBom) { $text = $text.TrimStart([char]0xFEFF) }
    return [pscustomobject]@{ Text = $text; HasBom = $hasBom; Bytes = $bytes }
}

function Get-ConfigLine {
    param([string]$Text, [string[]]$Keys)
    foreach ($ln in ($Text -split "`r?`n")) {
        foreach ($k in $Keys) {
            if ($ln -match ("^\s*" + [regex]::Escape($k) + "\s*=")) {
                return [pscustomobject]@{ Key = $k; Line = $ln; Value = (($ln -replace ("^\s*" + [regex]::Escape($k) + "\s*=\s*"), "").Trim().Trim('"')) }
            }
        }
    }
    return $null
}

function Write-TextLfNoBom {
    param([string]$Path, [string]$Text)
    $clean = $Text.TrimStart([char]0xFEFF) -replace "`r`n", "`n" -replace "`r", "`n"
    if (-not $clean.EndsWith("`n")) { $clean += "`n" }
    [System.IO.File]::WriteAllBytes($Path, $Utf8NoBom.GetBytes($clean))
}

function Show-Candidates {
    param([string]$Root, [object[]]$Files, [string]$CurrentValue)

    $currentLeaf = ""
    if ($CurrentValue) { $currentLeaf = ($CurrentValue -split '[\\/]')[-1] }

    if ($Files.Count -eq 0) {
        Write-Host "No dtb/ directory with .dtb files found on $Root" -ForegroundColor Yellow
        $hasDtbImg = Test-Path -LiteralPath (Join-Path $Root "dtb.img")
        if ($hasDtbImg) { Write-Host "Root dtb.img exists - this image uses the dtb.img method (pass -Dtb with a full path to a .dtb file)." -ForegroundColor Cyan }
        return
    }

    $rows = @($Files | Sort-Object @{ Expression = { Get-DtbRank $_.Name } }, Name | ForEach-Object {
        $rank = Get-DtbRank $_.Name
        $note = ""
        if ($_.Name -ieq "meson8-minix-neo-x8.dtb") { $note = "PREFERRED: only mainline S802 (meson8) board" }
        elseif ($_.Name -ieq "meson8b-mxiii.dtb") { $note = "S802 (old Aml-s812 naming)" }
        elseif ($_.Name -ieq "meson8b-mxiii-plus.dtb") { $note = "MXIII Plus (old naming)" }
        elseif ($_.Name -ieq "meson8m2-mxiii-plus.dtb") { $note = "S812 TV box - 2nd try" }
        elseif ($_.Name -ieq "meson8b-mxq.dtb") { $note = "S805 TV box - fallback" }
        elseif ($_.Name -ieq "meson8b-ec100.dtb" -or $_.Name -ieq "meson8b-odroidc1.dtb") { $note = "S805 SBC - fallback" }
        elseif ($rank -eq 90) { $note = "meson8b family" }
        elseif ($rank -eq 91) { $note = "older meson8 naming" }
        $cur = if ($_.Name -ieq $currentLeaf) { "<== CURRENT" } else { "" }
        [pscustomobject]@{
            Order = $(if ($rank -lt 90) { $rank + 1 } else { "-" })
            Name  = $_.Name
            Size  = ("{0:N0} B" -f $_.Length)
            Note  = $note
            Now   = $cur
        }
    })
    $rows | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
}

# ---------------------------------------------------------------------------
$root = Resolve-Root -DriveSpec $Drive
Write-Host "[INFO] Boot partition: $root"

$dtbDir = Get-DtbDir -Root $root
$dtbFiles = @(Get-DtbFiles -Root $root)
$iniPath = Join-Path $root "uEnv.ini"
$txtPath = Join-Path $root "uEnv.txt"
$armbianEnvPath = Join-Path $root "armbianEnv.txt"
$dtbImgPath = Join-Path $root "dtb.img"
$hasIni = Test-Path -LiteralPath $iniPath -PathType Leaf
$hasTxt = Test-Path -LiteralPath $txtPath -PathType Leaf
$hasArmbianEnv = Test-Path -LiteralPath $armbianEnvPath -PathType Leaf

$currentValue = ""
$cfgKind = ""      # ini | txt | armbian | dtbimg | none
$cfgPath = $null
$cfg = $null
$r = $null
if ($hasIni) {
    $cfgKind = "ini"; $cfgPath = $iniPath
    $r = Read-TextFile -Path $iniPath
    $cfg = Get-ConfigLine -Text $r.Text -Keys @("dtb_name")
    if ($null -ne $cfg) { $currentValue = $cfg.Value }
    Write-Host "[INFO] Config file : uEnv.ini (dtb_name = $($cfg.Value))"
    if ($r.HasBom) { Write-Host "[WARN] uEnv.ini has a UTF-8 BOM - it will be removed on write." -ForegroundColor Yellow }
    if ($r.Text.Contains("`r`n")) { Write-Host "[WARN] uEnv.ini has CRLF line endings - it will be converted to LF on write." -ForegroundColor Yellow }
} elseif ($hasTxt) {
    $cfgKind = "txt"; $cfgPath = $txtPath
    $r = Read-TextFile -Path $txtPath
    $cfg = Get-ConfigLine -Text $r.Text -Keys @("fdtfile", "dtb_name", "dtb_file", "dbt_file")
    if ($null -ne $cfg) { $currentValue = $cfg.Value }
    Write-Host "[INFO] Config file : uEnv.txt ($($cfg.Key) = $($cfg.Value))"
    if ($r.HasBom) { Write-Host "[WARN] uEnv.txt has a UTF-8 BOM - it will be removed on write." -ForegroundColor Yellow }
    if ($r.Text.Contains("`r`n")) { Write-Host "[WARN] uEnv.txt has CRLF line endings - it will be converted to LF on write." -ForegroundColor Yellow }
} elseif ($hasArmbianEnv) {
    $cfgKind = "armbian"; $cfgPath = $armbianEnvPath
    $r = Read-TextFile -Path $armbianEnvPath
    $cfg = Get-ConfigLine -Text $r.Text -Keys @("dtb_file", "dbt_file", "fdtfile")
    if ($null -ne $cfg) { $currentValue = $cfg.Value }
    Write-Host "[INFO] Config file : armbianEnv.txt ($($cfg.Key) = $($cfg.Value))"
    if ($r.HasBom) { Write-Host "[WARN] armbianEnv.txt has a UTF-8 BOM - it will be removed on write." -ForegroundColor Yellow }
    if ($r.Text.Contains("`r`n")) { Write-Host "[WARN] armbianEnv.txt has CRLF line endings - it will be converted to LF on write." -ForegroundColor Yellow }
} elseif (Test-Path -LiteralPath $dtbImgPath) {
    $cfgKind = "dtbimg"
    Write-Host "[INFO] Config file : none - using root dtb.img ($((Get-Item -LiteralPath $dtbImgPath).Length) bytes)"
} else {
    $cfgKind = "none"
    Write-Host "[WARN] No uEnv.ini, uEnv.txt, armbianEnv.txt or dtb.img found in $root. This may not be an Amlogic boot partition." -ForegroundColor Yellow
}

Show-Candidates -Root $root -Files $dtbFiles -CurrentValue $currentValue

$autoscriptPath = Join-Path $root "aml_autoscript"
$assetPath = Join-Path (Split-Path -Parent $PSScriptRoot) "assets\aml_autoscript"
if (Test-Path -LiteralPath $autoscriptPath -PathType Leaf) {
    Write-Host "[ OK ] aml_autoscript present on the drive ($((Get-Item -LiteralPath $autoscriptPath).Length) bytes)"
} elseif (Test-Path -LiteralPath $assetPath -PathType Leaf) {
    Write-Host "[WARN] aml_autoscript missing on the drive - reset-button boot needs it. Run with -Apply to copy assets\aml_autoscript." -ForegroundColor Yellow
} else {
    Write-Host "[WARN] aml_autoscript missing on the drive and assets\aml_autoscript was not found next to the scripts. Copy it from the release page." -ForegroundColor Yellow
}

if ($List -or [string]::IsNullOrWhiteSpace($Dtb)) {
    if (-not $List) {
        Write-Host "Show only. Usage: 03b-set-dtb.ps1 -Dtb <name> [-Apply]   (without -Apply it is a dry run)" -ForegroundColor Cyan
    }
    exit 0
}

# --- resolve the requested DTB -------------------------------------------------
$dtbName = $Dtb.Trim().Trim('"')
$sourcePath = $null
if (Test-Path -LiteralPath $dtbName -PathType Leaf) {
    $sourcePath = (Resolve-Path -LiteralPath $dtbName).Path
    $dtbName = [System.IO.Path]::GetFileName($sourcePath)
} else {
    if ($null -eq $dtbDir) { throw "No dtb/ directory on $root and '$Dtb' is not a file path." }
    $match = $dtbFiles | Where-Object { $_.Name -ieq $dtbName -or $_.Name -ieq "$dtbName.dtb" } | Select-Object -First 1
    if ($null -eq $match) {
        throw "DTB '$Dtb' not found in $dtbDir. Available: $(($dtbFiles | ForEach-Object { $_.Name }) -join ', ')"
    }
    $sourcePath = $match.FullName
    $dtbName = $match.Name
}
Write-Host ""
Write-Host "[INFO] Requested DTB: $dtbName  ($sourcePath)"

# --- apply ----------------------------------------------------------------------
if ($hasIni) {
    $newValue = "/dtb/$dtbName"
    $lines = New-Object System.Collections.Generic.List[string]
    $replaced = $false
    foreach ($ln in ($r.Text.TrimStart([char]0xFEFF) -split "`r?`n")) {
        if ($ln -match '^\s*dtb_name\s*=') {
            if (-not $replaced) { $lines.Add("dtb_name=$newValue"); $replaced = $true }
            continue
        }
        $lines.Add($ln)
    }
    if (-not $replaced) {
        # put dtb_name first, where u-boot expects it
        $lines.Insert(0, "dtb_name=$newValue")
    }
    # drop trailing empty lines, re-add exactly one newline on write
    while ($lines.Count -gt 0 -and [string]::IsNullOrWhiteSpace($lines[$lines.Count - 1])) { $lines.RemoveAt($lines.Count - 1) }
    $newText = ($lines -join "`n")

    Write-Host "[PLAN] uEnv.ini: dtb_name -> $newValue (UTF-8 no BOM, LF)"
    if (-not $Apply) {
        Write-Host "DRY RUN: nothing written. Re-run with -Apply to write the change." -ForegroundColor Cyan
        exit 0
    }
    $orig = "$iniPath.orig"
    if (-not (Test-Path -LiteralPath $orig)) { Copy-Item -LiteralPath $iniPath -Destination $orig; Write-Host "[INFO] Original saved as uEnv.ini.orig" }
    Write-TextLfNoBom -Path $iniPath -Text $newText

    # verify
    $chk = [System.IO.File]::ReadAllBytes($iniPath)
    $bom = ($chk.Length -ge 3 -and $chk[0] -eq 0xEF -and $chk[1] -eq 0xBB -and $chk[2] -eq 0xBF)
    $crlf = ([System.Text.Encoding]::ASCII.GetString($chk)).Contains("`r`n")
    $back = Read-TextFile -Path $iniPath
    $now = Get-ConfigLine -Text $back.Text -Keys @("dtb_name")
    if ($bom -or $crlf -or $null -eq $now -or $now.Value -ne $newValue) { throw "Verification failed after writing uEnv.ini (BOM=$bom CRLF=$crlf value=$($now.Value))." }
    Write-Host "[ OK ] uEnv.ini updated: dtb_name=$($now.Value)  (no BOM, LF)" -ForegroundColor Green
}
elseif (($cfgKind -eq "txt" -and $null -ne $cfg) -or $cfgKind -eq "armbian") {
    # uEnv.txt (fdtfile=...) or armbianEnv.txt (dtb_file=/dtb/...)
    $isArmbian = ($cfgKind -eq "armbian")
    $fileLabel = if ($isArmbian) { "armbianEnv.txt" } else { "uEnv.txt" }
    $key = if ($isArmbian) { "dtb_file" } else { $cfg.Key }
    $prefix = ""
    if ($isArmbian) {
        if ($null -eq $cfg -or $cfg.Value -match '^/?dtb/') { $prefix = "/dtb/" }
    } elseif ($cfg.Value -match '^/?dtb/') {
        $prefix = "/dtb/"
    }
    $newValue = "$prefix$dtbName"
    $lines = New-Object System.Collections.Generic.List[string]
    $replaced = $false
    foreach ($ln in ($r.Text.TrimStart([char]0xFEFF) -split "`r?`n")) {
        if ($ln -match ("^\s*" + [regex]::Escape($key) + "\s*=")) {
            if (-not $replaced) { $lines.Add("$key=$newValue"); $replaced = $true }
            continue
        }
        $lines.Add($ln)
    }
    if (-not $replaced) { $lines.Add("$key=$newValue") }
    while ($lines.Count -gt 0 -and [string]::IsNullOrWhiteSpace($lines[$lines.Count - 1])) { $lines.RemoveAt($lines.Count - 1) }
    $newText = ($lines -join "`n")

    Write-Host "[PLAN] ${fileLabel}: $key -> $newValue (UTF-8 no BOM, LF)"
    if (-not $Apply) {
        Write-Host "DRY RUN: nothing written. Re-run with -Apply to write the change." -ForegroundColor Cyan
        exit 0
    }
    $orig = "$cfgPath.orig"
    if (-not (Test-Path -LiteralPath $orig)) { Copy-Item -LiteralPath $cfgPath -Destination $orig; Write-Host "[INFO] Original saved as $fileLabel.orig" }
    Write-TextLfNoBom -Path $cfgPath -Text $newText

    # verify
    $chk = [System.IO.File]::ReadAllBytes($cfgPath)
    $bom = ($chk.Length -ge 3 -and $chk[0] -eq 0xEF -and $chk[1] -eq 0xBB -and $chk[2] -eq 0xBF)
    $crlf = ([System.Text.Encoding]::ASCII.GetString($chk)).Contains("`r`n")
    $back = Read-TextFile -Path $cfgPath
    $now = Get-ConfigLine -Text $back.Text -Keys @($key)
    if ($bom -or $crlf -or $null -eq $now -or $now.Value -ne $newValue) { throw "Verification failed after writing $fileLabel (BOM=$bom CRLF=$crlf value=$($now.Value))." }
    Write-Host "[ OK ] ${fileLabel} updated: $key=$($now.Value)  (no BOM, LF)" -ForegroundColor Green
}
else {
    # dtb.img method (older images, or uEnv.txt without fdtfile)
    if ($null -eq $sourcePath) { throw "Cannot use dtb.img method: no source .dtb file." }
    Write-Host "[PLAN] Copy $sourcePath -> $dtbImgPath (dtb.img method)"
    if (-not $Apply) {
        Write-Host "DRY RUN: nothing written. Re-run with -Apply to write the change." -ForegroundColor Cyan
        exit 0
    }
    $orig = "$dtbImgPath.orig"
    if ((Test-Path -LiteralPath $dtbImgPath) -and -not (Test-Path -LiteralPath $orig)) {
        Copy-Item -LiteralPath $dtbImgPath -Destination $orig
        Write-Host "[INFO] Original dtb.img saved as dtb.img.orig"
    }
    Copy-Item -LiteralPath $sourcePath -Destination $dtbImgPath -Force
    $a = (Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash
    $b = (Get-FileHash -LiteralPath $dtbImgPath -Algorithm SHA256).Hash
    if ($a -ne $b) { throw "dtb.img verification failed (hash mismatch)." }
    Write-Host "[ OK ] dtb.img written and verified ($dtbName)" -ForegroundColor Green
}

# --- ensure aml_autoscript is present (Amlogic recovery executes it) ----------
if (-not (Test-Path -LiteralPath $autoscriptPath -PathType Leaf)) {
    if (-not (Test-Path -LiteralPath $assetPath -PathType Leaf)) {
        Write-Host "[WARN] aml_autoscript missing and assets\aml_autoscript not found - the reset-button method will not work." -ForegroundColor Yellow
    } else {
        Copy-Item -LiteralPath $assetPath -Destination $autoscriptPath -Force
        $ha = (Get-FileHash -LiteralPath $assetPath -Algorithm SHA256).Hash
        $hb = (Get-FileHash -LiteralPath $autoscriptPath -Algorithm SHA256).Hash
        if ($ha -ne $hb) { throw "aml_autoscript copy verification failed (hash mismatch)." }
        Write-Host "[ OK ] aml_autoscript copied to the FAT root and verified" -ForegroundColor Green
    }
}

Write-Host ""
Write-Host "Next: safely eject the USB drive, plug it into the M10, then trigger the USB boot"
Write-Host "      (hold reset while powering on 5-7 s, or 'adb shell su -c reboot update')."
