#Requires -Version 5.1
<#
.SYNOPSIS
    PC-side wrapper for 02-device-backup.sh: push -> run as root -> pull -> verify.

.DESCRIPTION
    Automates the manual adb steps from docs/01 section 6:
      1. finds adb (PATH or ANDROID_HOME / ANDROID_SDK_ROOT / %LOCALAPPDATA%\Android\Sdk)
      2. optionally runs 'adb connect <Box>' (network ADB, port 5555)
      3. picks the single connected device (or the one matching -Box)
      4. pushes scripts/02-device-backup.sh to /data/local/tmp/
      5. runs it as root (su -c), streaming the output to console and a log file
      6. pulls the backup folder to the PC
      7. verifies every entry of MANIFEST.txt (SHA256 / md5 / CRC32 + byte size)
         and writes verify-report.txt next to the backup

    READ-ONLY with respect to the box partitions: it only reads them via dd
    inside 02-device-backup.sh. It never writes to eMMC.

.PARAMETER Box
    Optional box address for network ADB, e.g. 192.168.1.50 or 192.168.1.50:5555.

.PARAMETER OutDir
    Local folder for the pulled backup. Default: .\backup\m10-backup-<timestamp>

.PARAMETER UsbOut
    Optional output folder on the box side (e.g. /storage/usbhost0/m10-backup).
    Omit to let the script choose (first writable USB folder, else /sdcard/m10-backup).

.PARAMETER All
    Also back up system + cache (passes --all).

.PARAMETER Data
    Also back up userdata (passes --data; very large, FAT32 cannot hold >4 GB).

.PARAMETER Serial
    Pick a specific device serial from 'adb devices' instead of the only one.

.PARAMETER SkipPull
    Run the backup on the box but do not pull / verify.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\scripts\02b-pc-backup.ps1 -Box 192.168.1.50

.NOTES
    Project: M10-S802 Linux toolchain
#>
[CmdletBinding()]
param(
    [string]$Box = "",
    [string]$OutDir = "",
    [string]$UsbOut = "",
    [switch]$All,
    [switch]$Data,
    [string]$Serial = "",
    [switch]$SkipPull
)

$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$localScript = Join-Path $PSScriptRoot "02-device-backup.sh"
$remoteScript = "/data/local/tmp/02-device-backup.sh"

function Find-Adb {
    $cmd = Get-Command "adb" -ErrorAction SilentlyContinue
    if ($null -ne $cmd) { return $cmd.Source }
    $candidates = @()
    if ($env:ANDROID_HOME) { $candidates += (Join-Path $env:ANDROID_HOME "platform-tools\adb.exe") }
    if ($env:ANDROID_SDK_ROOT) { $candidates += (Join-Path $env:ANDROID_SDK_ROOT "platform-tools\adb.exe") }
    if ($env:LOCALAPPDATA) { $candidates += (Join-Path $env:LOCALAPPDATA "Android\Sdk\platform-tools\adb.exe") }
    $candidates += "C:\platform-tools\adb.exe"
    $candidates += "C:\adb\adb.exe"
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    return $null
}

$crcTable = $null
function Get-Crc32 {
    param([byte[]]$Bytes)
    if ($null -eq $script:crcTable) {
        $t = New-Object 'uint32[]' 256
        [uint32]$poly = [Convert]::ToUInt32("EDB88320", 16)
        for ($i = 0; $i -lt 256; $i++) {
            [uint32]$c = [uint32]$i
            for ($k = 0; $k -lt 8; $k++) {
                if (($c -band 1) -ne 0) { $c = [uint32]($poly -bxor ($c -shr 1)) } else { $c = [uint32]($c -shr 1) }
            }
            $t[$i] = $c
        }
        $script:crcTable = $t
    }
    [uint32]$crc = [uint32]::MaxValue
    foreach ($b in $Bytes) {
        $idx = [int](($crc -bxor [uint32]$b) -band [uint32]255)
        $crc = [uint32]($script:crcTable[$idx] -bxor ($crc -shr 8))
    }
    return [uint32]($crc -bxor [uint32]::MaxValue)
}

function Get-FileHashAny {
    param([string]$Path, [string]$Spec)
    if ($Spec -match '^md5:([0-9a-fA-F]{32})$') {
        return (Get-FileHash -LiteralPath $Path -Algorithm MD5).Hash.ToLowerInvariant()
    }
    if ($Spec -match '^crc:(.+)$') {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        return ("{0}" -f (Get-Crc32 -Bytes $bytes))
    }
    if ($Spec -match '^[0-9a-fA-F]{64}$') {
        return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    return $null
}

# ---------------------------------------------------------------------------
$adb = Find-Adb
if ($null -eq $adb) {
    throw "adb not found. Install Android Platform Tools and add it to PATH (or set ANDROID_HOME)."
}
Write-Host "[INFO] adb: $adb"

if (-not (Test-Path -LiteralPath $localScript)) { throw "Missing $localScript" }

if (-not [string]::IsNullOrWhiteSpace($Box)) {
    $boxAddr = $Box.Trim()
    if ($boxAddr -notmatch ':\d+$') { $boxAddr = "${boxAddr}:5555" }
    Write-Host "[INFO] Connecting to $boxAddr ..."
    & $adb connect $boxAddr | ForEach-Object { Write-Host "       $_" }
    Start-Sleep -Seconds 2
}

# --- pick device -------------------------------------------------------------
$devOut = @(& $adb devices)
$devices = @()
foreach ($line in $devOut) {
    if ($line -match '^(\S+)\s+(\S+)\s*$' -and $line -notmatch '^List of devices') {
        $devices += [pscustomobject]@{ Serial = $Matches[1]; State = $Matches[2] }
    }
}
if (-not [string]::IsNullOrWhiteSpace($Serial)) {
    $devices = @($devices | Where-Object { $_.Serial -eq $Serial })
}
$ready = @($devices | Where-Object { $_.State -eq "device" })
if ($ready.Count -eq 0) {
    $detail = if ($devices.Count -gt 0) { ($devices | ForEach-Object { "$($_.Serial)=$($_.State)" }) -join ", " } else { "none" }
    throw "No usable adb device (devices: $detail). Check USB debugging / 'adb connect <box>:5555' and authorize the PC on the box."
}
if ($ready.Count -gt 1) {
    throw "More than one adb device connected ($(($ready | ForEach-Object { $_.Serial }) -join ', ')). Pass -Serial <serial>."
}
$dev = $ready[0].Serial
Write-Host "[INFO] Device: $dev"

# --- push + run --------------------------------------------------------------
Write-Host "[INFO] Pushing backup script ..."
& $adb -s $dev push $localScript $remoteScript | ForEach-Object { Write-Host "       $_" }
if ($LASTEXITCODE -ne 0) { throw "adb push failed." }

$remoteArgs = ""
if (-not [string]::IsNullOrWhiteSpace($UsbOut)) { $remoteArgs += " " + $UsbOut.Trim() }
if ($All)  { $remoteArgs += " --all" }
if ($Data) { $remoteArgs += " --data" }
$remoteCmd = "su -c 'sh $remoteScript$remoteArgs'"

if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $root ("backup\m10-backup-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
}

Write-Host "[INFO] Running on box: $remoteCmd"
Write-Host "------------------------------------------------------------"
$logLines = New-Object System.Collections.Generic.List[string]
$remoteOut = ""
$done = $false
$errorsLine = ""
& $adb -s $dev shell $remoteCmd 2>&1 | ForEach-Object {
    $s = [string]$_
    Write-Host $s
    $logLines.Add($s)
    if ($s -match '^Output:\s*(.+?)\s*$') { $remoteOut = $Matches[1] }
    if ($s -match '^Errors\s*:\s*(\d+)') { $errorsLine = $Matches[1] }
    if ($s -match '^=== done ===') { $done = $true }
}
Write-Host "------------------------------------------------------------"

if (-not $done) {
    Write-Host "[FAIL] The backup script did not finish (no '=== done ==='). Common causes:" -ForegroundColor Red
    Write-Host "       * 'su' not available or permission denied -> root the box first (docs/01 section 5.2)" -ForegroundColor Yellow
    Write-Host "       * 'no by-name partition directory found' -> see partition-table.txt, do not guess partitions" -ForegroundColor Yellow
    exit 2
}
if ([string]::IsNullOrWhiteSpace($remoteOut)) { $remoteOut = "/sdcard/m10-backup" }
Write-Host "[INFO] Backup folder on box: $remoteOut"
if ($errorsLine -and $errorsLine -ne "0") {
    Write-Host "[WARN] The script reported $errorsLine partition error(s). Review the output above before relying on this backup." -ForegroundColor Yellow
}

# --- pull --------------------------------------------------------------------
if ($SkipPull) {
    Write-Host "[INFO] -SkipPull given. Pull manually with:  adb -s $dev pull $remoteOut `"$OutDir`""
    exit 0
}

$outParent = Split-Path -Parent $OutDir
if ($outParent -and -not (Test-Path -LiteralPath $outParent)) { [void](New-Item -ItemType Directory -Path $outParent -Force) }
if (Test-Path -LiteralPath $OutDir) {
    $existing = @(Get-ChildItem -LiteralPath $OutDir -Force)
    if ($existing.Count -gt 0) { throw "Local OutDir already exists and is not empty: $OutDir. Choose another -OutDir." }
}

Write-Host "[INFO] Pulling to $OutDir ..."
& $adb -s $dev pull $remoteOut $OutDir | ForEach-Object { Write-Host "       $_" }
if ($LASTEXITCODE -ne 0) { throw "adb pull failed." }

$dataDir = $OutDir
if (-not (Test-Path -LiteralPath (Join-Path $dataDir "MANIFEST.txt"))) {
    $sub = Join-Path $OutDir (Split-Path -Leaf $remoteOut)
    if (Test-Path -LiteralPath (Join-Path $sub "MANIFEST.txt")) { $dataDir = $sub }
}

$logFile = Join-Path $dataDir "backup-run.log"
$logLines | Out-File -FilePath $logFile -Encoding UTF8

$manifest = Join-Path $dataDir "MANIFEST.txt"
if (-not (Test-Path -LiteralPath $manifest)) {
    Write-Host "[FAIL] MANIFEST.txt not found in $dataDir - the pull may be incomplete." -ForegroundColor Red
    exit 2
}

# --- verify ------------------------------------------------------------------
Write-Host ""
Write-Host "Verifying MANIFEST.txt ..." -ForegroundColor Cyan
$report = New-Object System.Collections.Generic.List[string]
$okCount = 0; $badCount = 0; $missCount = 0; $skipCount = 0
foreach ($line in (Get-Content -LiteralPath $manifest -Encoding UTF8)) {
    $t = $line.Trim()
    if ([string]::IsNullOrWhiteSpace($t) -or $t.StartsWith("#")) { continue }
    $parts = $t -split '\s+', 3
    if ($parts.Count -lt 3) { $report.Add("SKIP  (unparsable line) $t"); $skipCount++; continue }
    $spec = $parts[0]; $size = 0L; [void][int64]::TryParse($parts[1], [ref]$size); $name = $parts[2]
    $file = Join-Path $dataDir "$name.img"
    if (-not (Test-Path -LiteralPath $file)) {
        Write-Host ("[MISS] {0,-14} {1}" -f $name, "(file not found)") -ForegroundColor Red
        $report.Add("MISS  $name  file-not-found"); $missCount++; continue
    }
    $actualSize = (Get-Item -LiteralPath $file).Length
    $expectedHash = Get-FileHashAny -Path $file -Spec $spec
    if ($null -eq $expectedHash) {
        Write-Host ("[SKIP] {0,-14} size {1} B (no usable hash in manifest: '{2}')" -f $name, $actualSize, $spec) -ForegroundColor Yellow
        $report.Add("SKIP  $name  size=$actualSize  hash-spec=$spec"); $skipCount++; continue
    }
    $sizeOk = ($actualSize -eq $size)
    $hashOk = ($expectedHash.ToLowerInvariant() -eq ($spec -replace '^(md5|crc):', '').ToLowerInvariant())
    if ($sizeOk -and $hashOk) {
        Write-Host ("[ OK ] {0,-14} {1,10} B  {2}" -f $name, $actualSize, $expectedHash) -ForegroundColor Green
        $report.Add("OK    $name  size=$actualSize  hash=$expectedHash"); $okCount++
    } else {
        Write-Host ("[FAIL] {0,-14} size {1} (expected {2}) hash {3} (expected {4})" -f $name, $actualSize, $size, $expectedHash, $spec) -ForegroundColor Red
        $report.Add("FAIL  $name  size=$actualSize expected=$size  hash=$expectedHash expected=$spec"); $badCount++
    }
}
$summary = ("verified OK: {0}, mismatched: {1}, missing: {2}, skipped: {3}" -f $okCount, $badCount, $missCount, $skipCount)
$report.Add("")
$report.Add("Summary: $summary")
$report.Add("Verified: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  Device: $dev")
$report | Out-File -FilePath (Join-Path $dataDir "verify-report.txt") -Encoding UTF8

Write-Host ""
Write-Host "[INFO] $summary"
Write-Host "[INFO] Backup folder : $dataDir"
Write-Host "[INFO] Verify report : $(Join-Path $dataDir 'verify-report.txt')"
Write-Host "       Keep at least TWO copies (PC + external disk). The copy on the box is not a backup."

if ($badCount -gt 0 -or $missCount -gt 0 -or $okCount -eq 0) { exit 2 }
exit 0
