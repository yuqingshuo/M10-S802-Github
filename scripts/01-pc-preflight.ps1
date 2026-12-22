#Requires -Version 5.1
<#
.SYNOPSIS
    Preflight check (PC side) for flashing Linux onto a Tmall MagicBox M10 (Amlogic S802).

.DESCRIPTION
    READ-ONLY script. It checks the Windows PC environment, installed tools,
    Amlogic USB Burning Tool, attached disks (USB drive candidates) and the Linux
    image file, then writes a plain-text report to .\reports\.

    Exit codes:
        0 = all checks passed
        1 = passed with warnings
        2 = one or more blocking problems found

.PARAMETER ImagePath
    Optional path to the Linux image you plan to write to the USB drive (.img).

.PARAMETER ExpectedSha256
    Optional expected SHA256 hash of the image, if you got one from the vendor.

.PARAMETER ReportDir
    Directory for the report file. Defaults to .\reports next to this script.

.PARAMETER SkipHash
    Skip SHA256 calculation of the image (faster for multi-GB files).

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\scripts\01-pc-preflight.ps1 -ImagePath D:\images\armbian-s802.img

.NOTES
    Project: M10-S802 Linux toolchain
#>
[CmdletBinding()]
param(
    [string]$ImagePath = "",
    [string]$ExpectedSha256 = "",
    [string]$ReportDir = "",
    [switch]$SkipHash
)

$ErrorActionPreference = "Continue"

if ([string]::IsNullOrWhiteSpace($ReportDir)) {
    $ReportDir = Join-Path (Split-Path -Parent $PSScriptRoot) "reports"
}

$script:FailCount = 0
$script:WarnCount = 0
$script:Report = New-Object System.Collections.Generic.List[string]

function Write-Line {
    param(
        [string]$Text = "",
        [ValidateSet("INFO", "OK", "WARN", "FAIL", "TITLE")]
        [string]$Level = "INFO"
    )
    switch ($Level) {
        "OK"    { Write-Host "[ OK ]   $Text" -ForegroundColor Green }
        "WARN"  { Write-Host "[WARN]   $Text" -ForegroundColor Yellow; $script:WarnCount++ }
        "FAIL"  { Write-Host "[FAIL]   $Text" -ForegroundColor Red;    $script:FailCount++ }
        "TITLE" { Write-Host ""; Write-Host "== $Text ==" -ForegroundColor Cyan; $script:Report.Add("") }
        default { Write-Host "[INFO]   $Text" }
    }
    $script:Report.Add("[$Level] $Text")
}

function Test-Tool {
    param([string]$Name)
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($null -ne $cmd) { return $cmd.Source }
    return $null
}

function Find-UsbBurningTool {
    $found = New-Object System.Collections.Generic.List[string]
    $roots = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )
    foreach ($root in $roots) {
        try {
            $items = Get-ItemProperty -Path $root -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -match "Burning|Amlogic" }
            foreach ($item in $items) {
                $found.Add(("{0} {1}" -f $item.DisplayName, $item.DisplayVersion).Trim())
            }
        } catch { }
    }
    $paths = @(
        "C:\Program Files\Amlogic",
        "C:\Program Files (x86)\Amlogic",
        "C:\Program Files\USB_Burning_Tool",
        "C:\Program Files (x86)\USB_Burning_Tool"
    )
    foreach ($p in $paths) {
        if (Test-Path -LiteralPath $p) { $found.Add($p) }
    }
    return ($found | Select-Object -Unique)
}

function Test-AmlogicDriver {
    try {
        $drivers = Get-CimInstance -ClassName Win32_PnPSignedDriver -ErrorAction Stop |
            Where-Object { $_.DeviceName -match "Amlogic|WorldCup|USB Burning" }
        if ($null -ne $drivers) { return $true }
    } catch { }
    return $false
}

function Test-ImageFile {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Line "Image file not found: $Path" "FAIL"
        return
    }
    if ((Get-Item -LiteralPath $Path).PSIsContainer) {
        Write-Line "Image path is a directory, not a file: $Path" "FAIL"
        return
    }

    $fi = Get-Item -LiteralPath $Path
    $sizeMB = [math]::Round($fi.Length / 1MB, 1)
    Write-Line "Image: $($fi.FullName)"
    Write-Line "Size : $sizeMB MB ($($fi.Length) bytes), modified $($fi.LastWriteTime)"

    $magic = New-Object byte[] 16
    $mbr = New-Object byte[] 512
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        [void]$fs.Read($magic, 0, 16)
        [void]$fs.Seek(0, [System.IO.SeekOrigin]::Begin)
        [void]$fs.Read($mbr, 0, 512)
        $fs.Close()
    } catch {
        Write-Line "Cannot read image file: $($_.Exception.Message)" "FAIL"
        return
    }

    $hex = ($magic | ForEach-Object { $_.ToString("X2") }) -join " "
    Write-Line "First 16 bytes: $hex"

    $compressed = $false
    if ($magic[0] -eq 0x1F -and $magic[1] -eq 0x8B) {
        Write-Line "Image is gzip-compressed. Decompress it first, or let 03-write-usb.ps1 handle it (needs 7-Zip)." "WARN"
        $compressed = $true
    }
    if ($magic[0] -eq 0xFD -and $magic[1] -eq 0x37 -and $magic[2] -eq 0x7A -and $magic[3] -eq 0x58 -and $magic[4] -eq 0x5A -and $magic[5] -eq 0x00) {
        Write-Line "Image is xz-compressed. Decompress it first, or let 03-write-usb.ps1 handle it (needs 7-Zip)." "WARN"
        $compressed = $true
    }

    if (-not $compressed) {
        $mbrOk = ($mbr[510] -eq 0x55 -and $mbr[511] -eq 0xAA)
        if ($mbrOk) {
            Write-Line "MBR boot signature 0x55AA found at offset 510 - looks like a raw disk image." "OK"
        } else {
            Write-Line "No MBR signature at offset 510. This may be an Android burning package, a GPT-only image, or not a disk image at all." "WARN"
        }
        if ($fi.Length -lt 200MB) {
            Write-Line "Image is smaller than 200 MB - too small for a usable Linux rootfs. Double-check you did not pick an Android update zip or a partial download." "WARN"
        }
    }

    if ($SkipHash) {
        Write-Line "SHA256 skipped (-SkipHash)." "INFO"
    } else {
        Write-Host "[INFO]   Calculating SHA256 (this can take a while for large images)..."
        try {
            $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
            Write-Line "SHA256: $hash"
            if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
                $expected = $ExpectedSha256.Trim().ToUpperInvariant()
                if ($expected -eq $hash.ToUpperInvariant()) {
                    Write-Line "SHA256 matches the expected value." "OK"
                } else {
                    Write-Line "SHA256 MISMATCH. Expected: $expected" "FAIL"
                }
            } else {
                Write-Line "No expected SHA256 supplied. Record the hash above and compare it with the source page manually." "WARN"
            }
        } catch {
            Write-Line "SHA256 calculation failed: $($_.Exception.Message)" "WARN"
        }
    }
}

# ---------------------------------------------------------------------------
# Header
# ---------------------------------------------------------------------------
Write-Line "M10-S802 preflight check - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" "TITLE"
Write-Line "Computer: $env:COMPUTERNAME, user: $env:USERNAME, OS: $([System.Environment]::OSVersion.VersionString)"

# ---------------------------------------------------------------------------
# 1. Administrator rights
# ---------------------------------------------------------------------------
Write-Line "Privilege" "TITLE"
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($isAdmin) {
    Write-Line "Running as Administrator. Disk access is available." "OK"
} else {
    Write-Line "Not running as Administrator. Reading the disk list may be limited; writing the USB drive WILL require an elevated PowerShell." "WARN"
}

# ---------------------------------------------------------------------------
# 2. Tools
# ---------------------------------------------------------------------------
Write-Line "Tools" "TITLE"
$tools = @(
    @{ Name = "adb";      Required = $false; Hint = "Android Platform Tools - needed for backup over USB and 'adb pull'" },
    @{ Name = "7z";       Required = $false; Hint = "7-Zip - needed to decompress .img.xz / .img.gz" },
    @{ Name = "curl.exe"; Required = $false; Hint = "curl - handy for downloading images and checking hashes" }
)
foreach ($t in $tools) {
    $p = Test-Tool $t.Name
    if ($null -ne $p) {
        Write-Line ("{0} found: {1}" -f $t.Name, $p) "OK"
    } else {
        Write-Line ("{0} not found. {1}" -f $t.Name, $t.Hint) "WARN"
    }
}

# ---------------------------------------------------------------------------
# 3. Amlogic USB Burning Tool + driver (only needed for rescue / unbrick)
# ---------------------------------------------------------------------------
Write-Line "Amlogic rescue tooling (USB Burning Tool)" "TITLE"
$burning = @(Find-UsbBurningTool)
if ($burning.Count -gt 0) {
    foreach ($b in $burning) { Write-Line "Found: $b" "OK" }
} else {
    Write-Line "USB Burning Tool not found. It is NOT needed for a normal USB boot, but you should install it BEFORE flashing so you can unbrick the box." "WARN"
}
if (Test-AmlogicDriver) {
    Write-Line "Amlogic / WorldCup USB driver appears to be installed." "OK"
} else {
    Write-Line "Amlogic USB driver not detected. The Burning Tool installer usually installs it; verify in Device Manager when the box is in MaskROM mode." "WARN"
}

# ---------------------------------------------------------------------------
# 4. Disks
# ---------------------------------------------------------------------------
Write-Line "Disks" "TITLE"
$disks = @()
try {
    # Wrap in @() so a single disk still exposes .Count (CimInstance does not).
    $disks = @(Get-Disk | Sort-Object Number)
} catch {
    Write-Line "Get-Disk failed: $($_.Exception.Message)" "FAIL"
}

$candidates = @()
if ($disks.Count -gt 0) {
    $rows = @(foreach ($d in $disks) {
        $sizeGB = [math]::Round($d.Size / 1GB, 1)
        $letters = ""
        try {
            $letters = (Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue |
                Where-Object { $_.DriveLetter } |
                ForEach-Object { "$($_.DriveLetter):" }) -join ","
        } catch { }
        $isCandidate = (-not $d.IsSystem) -and (-not $d.IsBoot) -and
                       (@("SD", "MMC", "USB") -contains [string]$d.BusType) -and
                       ($d.Size -ge 2GB) -and ($d.Size -le 256GB)
        if ($isCandidate) { $candidates += $d }
        [pscustomobject]@{
            Disk     = $d.Number
            Bus      = $d.BusType
            SizeGB   = $sizeGB
            Style    = $d.PartitionStyle
            System   = $d.IsSystem
            Letters  = $letters
            Model    = $d.FriendlyName
            USB_OK  = $(if ($isCandidate) { "YES" } else { "" })
        }
    })
    $rows | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
    foreach ($r in $rows) {
        $script:Report.Add(("DISK {0}: {1} | {2} GB | bus={3} | style={4} | system={5} | letters={6} | usb_candidate={7}" -f `
            $r.Disk, $r.Model, $r.SizeGB, $r.Bus, $r.Style, $r.System, $r.Letters, $r.USB_OK))
    }
    if ($candidates.Count -eq 0) {
        Write-Line "No removable USB/SD disk candidate found. Insert the USB drive into a USB port and run this check again." "WARN"
    } else {
        Write-Line ("{0} removable disk candidate(s) found. In 03-write-usb.ps1 you will pick one by Disk number." -f $candidates.Count) "OK"
    }
}

# ---------------------------------------------------------------------------
# 5. Image
# ---------------------------------------------------------------------------
Write-Line "Image file" "TITLE"
if ([string]::IsNullOrWhiteSpace($ImagePath)) {
    Write-Line "No -ImagePath supplied. Skipping image checks. Re-run with -ImagePath <file.img> before writing." "WARN"
} else {
    Test-ImageFile -Path $ImagePath
    Write-Line "Tip: run 01b-inspect-image.ps1 -ImagePath <img> to check partitions, FAT contents, aml_autoscript, uEnv.ini and the DTB candidates BEFORE writing." "INFO"
}

# ---------------------------------------------------------------------------
# 6. Summary + report
# ---------------------------------------------------------------------------
Write-Line "Summary" "TITLE"
Write-Line ("Blocking failures: {0}; warnings: {1}" -f $script:FailCount, $script:WarnCount) $(if ($script:FailCount -gt 0) { "FAIL" } elseif ($script:WarnCount -gt 0) { "WARN" } else { "OK" })

try {
    if (-not (Test-Path -LiteralPath $ReportDir)) {
        [void](New-Item -ItemType Directory -Path $ReportDir -Force)
    }
    $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $reportFile = Join-Path $ReportDir "preflight-$stamp.txt"
    $script:Report | Out-File -FilePath $reportFile -Encoding UTF8
    Write-Host ""
    Write-Host "Report saved to: $reportFile" -ForegroundColor Cyan
} catch {
    Write-Host "Could not write report: $($_.Exception.Message)" -ForegroundColor Yellow
}

if ($script:FailCount -gt 0) { exit 2 }
if ($script:WarnCount -gt 0) { exit 1 }
exit 0
