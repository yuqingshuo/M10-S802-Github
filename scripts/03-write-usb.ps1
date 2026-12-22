#Requires -Version 5.1
<#
.SYNOPSIS
    Safely write a Linux raw image to a USB drive (Windows PC side).

.DESCRIPTION
    DESTRUCTIVE script - it erases the selected removable disk.
    Safety design:
      * refuses system / boot disks;
      * only accepts SD / MMC / USB disks between 2 GB and 256 GB;
      * requires the disk to be selected interactively (or -DiskNumber) and
        confirmed by typing the word ERASE;
      * dry-run by default: nothing is written unless -ConfirmWrite is given;
      * verifies the first 1 MB after writing;
      * supports .img, .img.gz and .img.xz (the latter two need 7-Zip in PATH).

    If writing fails for any reason, use Rufus or balenaEtcher as a fallback.

.PARAMETER ImagePath
    Path to the raw image (.img, .img.gz or .img.xz).

.PARAMETER DiskNumber
    Target physical disk number. If omitted, a candidate list is shown and
    you are asked to type the number.

.PARAMETER ConfirmWrite
    Actually perform the write. Without this switch the script only prints
    what it would do.

.PARAMETER Force
    Skip the interactive "type ERASE" prompt. Intended for scripted lab use
    only - you still must pass -ConfirmWrite and a valid -DiskNumber.

.EXAMPLE
    # Dry run
    powershell -ExecutionPolicy Bypass -File .\scripts\03-write-usb.ps1 -ImagePath D:\images\s802.img

.EXAMPLE
    # Real write (elevated PowerShell)
    powershell -ExecutionPolicy Bypass -File .\scripts\03-write-usb.ps1 -ImagePath D:\images\s802.img -DiskNumber 3 -ConfirmWrite

.NOTES
    Project: M10-S802 Linux toolchain
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ImagePath,

    [int]$DiskNumber = -1,

    [switch]$ConfirmWrite,

    [switch]$Force
)

$ErrorActionPreference = "Stop"

function Get-ToolPath {
    param([string]$Name)
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($null -ne $cmd) { return $cmd.Source }
    return $null
}

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Expand-ImageIfNeeded {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { throw "Image not found: $Path" }

    $ext = [System.IO.Path]::GetExtension($Path).ToLowerInvariant()
    if ($Path.ToLowerInvariant().EndsWith(".tar.xz")) { $ext = ".tar.xz" }
    if ($ext -eq ".img") {
        return @{ Path = $Path; TempDir = $null }
    }
    if ($ext -ne ".gz" -and $ext -ne ".xz" -and $ext -ne ".tar.xz") {
        throw "Unsupported extension '$ext'. Use .img, .img.gz, .img.xz or .img.tar.xz."
    }

    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("m10-flash-" + [Guid]::NewGuid().ToString("N"))
    [void](New-Item -ItemType Directory -Path $tempDir -Force)
    Write-Host "[INFO] Decompressing $Path ..."

    if ($ext -eq ".tar.xz") {
        # Armbian 26.x+ releases ship <name>.img.tar.xz: use Windows' built-in
        # bsdtar when present, else 7-Zip in two passes (.tar.xz -> .tar -> .img).
        $tar = Get-ToolPath "tar"
        if ($null -ne $tar) {
            & $tar -xf $Path -C $tempDir 2>$null
        }
        $imgs = @(Get-ChildItem -LiteralPath $tempDir -Filter "*.img" -File -Recurse)
        if ($imgs.Count -eq 0) {
            $sevenZip = Get-ToolPath "7z"
            if ($null -eq $sevenZip) {
                throw "Extracting .tar.xz needs tar.exe (Windows 10+) or 7z.exe in PATH, or decompress the file manually."
            }
            & $sevenZip x "-o$tempDir" "-y" $Path | Out-Null
            $tarFile = @(Get-ChildItem -LiteralPath $tempDir -Filter "*.tar" -File | Select-Object -First 1)
            if ($tarFile.Count -eq 0) { throw "7-Zip did not produce a .tar file from $Path." }
            & $sevenZip x "-o$tempDir" "-y" $tarFile[0].FullName | Out-Null
            $imgs = @(Get-ChildItem -LiteralPath $tempDir -Filter "*.img" -File -Recurse)
        }
        if ($imgs.Count -eq 0) { throw "No .img file found inside $Path (extracted to $tempDir)." }
        return @{ Path = $imgs[0].FullName; TempDir = $tempDir }
    }

    $sevenZip = Get-ToolPath "7z"
    if ($null -eq $sevenZip) {
        throw "Compressed image needs 7-Zip (7z.exe) in PATH, or decompress the file manually and pass the .img file."
    }

    & $sevenZip x "-o$tempDir" "-y" $Path | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "7-Zip failed with exit code $LASTEXITCODE." }

    $imgs = @(Get-ChildItem -LiteralPath $tempDir -Filter "*.img" -File)
    if ($imgs.Count -eq 0) { throw "No .img file produced by 7-Zip in $tempDir." }
    return @{ Path = $imgs[0].FullName; TempDir = $tempDir }
}

function Get-CandidateDisks {
    $result = @()
    $disks = Get-Disk | Sort-Object Number
    foreach ($d in $disks) {
        $ok = (-not $d.IsSystem) -and (-not $d.IsBoot) -and
              (@("SD", "MMC", "USB") -contains [string]$d.BusType) -and
              ($d.Size -ge 2GB) -and ($d.Size -le 256GB)
        if ($ok) { $result += $d }
    }
    return $result
}

function Show-DiskInfo {
    param([object]$Disk)
    $sizeGB = [math]::Round($Disk.Size / 1GB, 1)
    Write-Host ""
    Write-Host "Target disk:" -ForegroundColor Yellow
    Write-Host ("  Number : {0}" -f $Disk.Number)
    Write-Host ("  Model  : {0}" -f $Disk.FriendlyName)
    Write-Host ("  Bus    : {0}" -f $Disk.BusType)
    Write-Host ("  Size   : {0} GB" -f $sizeGB)
    Write-Host ("  Style  : {0}" -f $Disk.PartitionStyle)
    try {
        $parts = Get-Partition -DiskNumber $Disk.Number -ErrorAction SilentlyContinue
        if ($null -ne $parts) {
            foreach ($p in $parts) {
                $letter = ""
                if ($p.DriveLetter) { $letter = "$($p.DriveLetter):" }
                $pGB = [math]::Round($p.Size / 1GB, 2)
                Write-Host ("  Partition {0}: {1} GB {2}" -f $p.PartitionNumber, $pGB, $letter)
            }
        }
    } catch { }
}

$tempDirToClean = $null
try {
    # -----------------------------------------------------------------------
    # 0. Admin + image
    # -----------------------------------------------------------------------
    if (-not (Test-IsAdmin)) {
        throw "Administrator rights are required to write a physical disk. Open PowerShell as Administrator and re-run."
    }

    $expanded = Expand-ImageIfNeeded -Path $ImagePath
    $imageFile = $expanded.Path
    $tempDirToClean = $expanded.TempDir

    $image = Get-Item -LiteralPath $imageFile
    $imageMB = [math]::Round($image.Length / 1MB, 1)
    Write-Host ("[INFO] Image: {0} ({1} MB)" -f $image.FullName, $imageMB)

    # Basic image sanity: MBR signature
    $mbr = New-Object byte[] 512
    $fsCheck = [System.IO.File]::OpenRead($imageFile)
    [void]$fsCheck.Read($mbr, 0, 512)
    $fsCheck.Close()
    if (-not ($mbr[510] -eq 0x55 -and $mbr[511] -eq 0xAA)) {
        Write-Warning "No 0x55AA MBR signature found. This may not be a bootable disk image."
        if (-not $Force) {
            $ans = Read-Host "Type YES to continue anyway"
            if ($ans -cne "YES") { throw "Aborted: image does not look like a raw disk image." }
        }
    }

    # -----------------------------------------------------------------------
    # 1. Choose the disk
    # -----------------------------------------------------------------------
    $candidates = @(Get-CandidateDisks)
    if ($candidates.Count -eq 0) {
        throw "No removable USB/SD disk found. Insert the USB drive into a USB port."
    }

    if ($DiskNumber -lt 0) {
        Write-Host ""
        Write-Host "Removable disk candidates:" -ForegroundColor Cyan
        $candidates | ForEach-Object {
            [pscustomobject]@{
                Disk   = $_.Number
                Bus    = $_.BusType
                SizeGB = [math]::Round($_.Size / 1GB, 1)
                Model  = $_.FriendlyName
            }
        } | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
        $raw = Read-Host "Enter the Disk number to write (or press Enter to cancel)"
        if ([string]::IsNullOrWhiteSpace($raw)) { throw "Cancelled." }
        $parsed = 0
        if (-not [int]::TryParse($raw.Trim(), [ref]$parsed)) { throw "Invalid disk number: $raw" }
        $DiskNumber = $parsed
    }

    $disk = $null
    foreach ($c in $candidates) {
        if ($c.Number -eq $DiskNumber) { $disk = $c; break }
    }
    if ($null -eq $disk) {
        throw "Disk $DiskNumber is not an allowed removable SD/USB disk. Refusing to touch it."
    }

    Show-DiskInfo -Disk $disk

    if ($disk.Size -lt $image.Length) {
        throw ("Target disk ({0} GB) is smaller than the image ({1} MB)." -f [math]::Round($disk.Size / 1GB, 1), $imageMB)
    }

    # -----------------------------------------------------------------------
    # 2. Confirmation
    # -----------------------------------------------------------------------
    Write-Host ""
    Write-Host "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" -ForegroundColor Red
    Write-Host " WARNING: EVERYTHING ON DISK $DiskNumber ($($disk.FriendlyName)) WILL BE ERASED." -ForegroundColor Red
    Write-Host "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" -ForegroundColor Red

    if (-not $ConfirmWrite) {
        Write-Host ""
        Write-Host "DRY RUN: nothing was written. Re-run with -ConfirmWrite to perform the write." -ForegroundColor Cyan
        exit 0
    }

    if (-not $Force) {
        $answer = Read-Host "Type ERASE (upper case) to permanently wipe disk $DiskNumber"
        if ($answer -cne "ERASE") { throw "Aborted by user." }
    }

    # -----------------------------------------------------------------------
    # 3. Dismount volumes and clear the partition table
    # -----------------------------------------------------------------------
    Write-Host "[INFO] Dismounting volumes on disk $DiskNumber ..."
    try {
        $parts = Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue
        foreach ($p in $parts) {
            if ($p.DriveLetter) {
                try {
                    $vol = Get-WmiObject -Class Win32_Volume -Filter "DriveLetter='$($p.DriveLetter):'" -ErrorAction Stop
                    if ($null -ne $vol) { [void]$vol.Dismount($false, $false) }
                } catch {
                    Write-Warning "Could not dismount $($p.DriveLetter): - $($_.Exception.Message)"
                }
            }
        }
    } catch {
        Write-Warning "Volume enumeration failed: $($_.Exception.Message)"
    }

    Write-Host "[INFO] Clearing partition table ..."
    try {
        Clear-Disk -Number $DiskNumber -RemoveData -RemoveOEM -Confirm:$false -ErrorAction Stop | Out-Null
    } catch {
        Write-Warning "Clear-Disk failed ($($_.Exception.Message)). Continuing with raw overwrite."
    }
    Start-Sleep -Seconds 1

    # -----------------------------------------------------------------------
    # 4. Raw write
    # -----------------------------------------------------------------------
    $script:WriteStarted = $false
    $target = "\\.\PhysicalDrive$DiskNumber"
    $bufferSize = 4MB
    $buffer = New-Object byte[] $bufferSize
    $total = $image.Length
    $written = 0
    $lastPercent = -1

    Write-Host "[INFO] Writing image to $target ..."
    $script:WriteStarted = $true
    $src = [System.IO.File]::OpenRead($image.FullName)
    try {
        $dst = [System.IO.File]::Open(
            $target,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::ReadWrite
        )
        try {
            while (($read = $src.Read($buffer, 0, $buffer.Length)) -gt 0) {
                $dst.Write($buffer, 0, $read)
                $written += $read
                $percent = [int](($written * 100) / $total)
                if ($percent -ne $lastPercent -and ($percent % 5) -eq 0) {
                    $lastPercent = $percent
                    Write-Progress -Activity "Writing USB drive" -Status "$percent% ($([math]::Round($written / 1MB, 1)) / $imageMB MB)" -PercentComplete $percent
                }
            }
            $dst.Flush()
        } finally {
            $dst.Close()
        }
    } finally {
        $src.Close()
    }
    Write-Progress -Activity "Writing USB drive" -Completed

    # -----------------------------------------------------------------------
    # 5. Verify the first 1 MB
    # -----------------------------------------------------------------------
    Write-Host "[INFO] Verifying first 1 MB ..."
    Start-Sleep -Seconds 1
    $verifyLen = [int][math]::Min([int64](1MB), $total)
    $srcBuf = New-Object byte[] $verifyLen
    $dstBuf = New-Object byte[] $verifyLen

    $s = [System.IO.File]::OpenRead($image.FullName)
    [void]$s.Read($srcBuf, 0, $verifyLen)
    $s.Close()

    $d = [System.IO.File]::Open(
        $target,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::ReadWrite
    )
    [void]$d.Read($dstBuf, 0, $verifyLen)
    $d.Close()

    $sha = [System.Security.Cryptography.SHA256]::Create()
    $h1 = [BitConverter]::ToString($sha.ComputeHash($srcBuf)).Replace("-", "")
    $h2 = [BitConverter]::ToString($sha.ComputeHash($dstBuf)).Replace("-", "")
    if ($h1 -ne $h2) {
        throw "Verification FAILED: first 1 MB on the card does not match the image. Re-write with Rufus/balenaEtcher."
    }

    Write-Host ""
    Write-Host "[ OK ] Write complete and first 1 MB verified." -ForegroundColor Green
    Write-Host "       You can now safely remove the USB drive (use 'Safely Remove Hardware')." -ForegroundColor Green
    exit 0
}
catch {
    Write-Host ""
    Write-Host "[FAIL] $($_.Exception.Message)" -ForegroundColor Red
    if ($script:WriteStarted) {
        Write-Host "       The write was interrupted, so the card is in an undefined state - rewrite it with Rufus or balenaEtcher before use." -ForegroundColor Yellow
    } else {
        Write-Host "       No data was written to the card." -ForegroundColor Yellow
    }
    exit 2
}
finally {
    if ($null -ne $tempDirToClean -and (Test-Path -LiteralPath $tempDirToClean)) {
        try { Remove-Item -LiteralPath $tempDirToClean -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}
