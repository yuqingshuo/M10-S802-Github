#Requires -Version 5.1
<#
.SYNOPSIS
    Inspect an Amlogic S802/S812 (Aml-s812) Linux image BEFORE writing it to a USB drive.

.DESCRIPTION
    READ-ONLY script. It opens the raw disk image (never writes to it), walks the
    MBR/GPT partition table, locates the FAT boot partition and reports what is
    inside it:
      * aml_autoscript / aml_autoscript.zip (needed for the reset-button boot)
      * uEnv.ini / uEnv.txt (DTB selection + kernel arguments), including a
        preview and a UTF-8 BOM / CRLF check
      * dtb/ directory (all *.dtb files, highlighting the meson8b candidates)
        or a root dtb.img
      * kernel / initrd / boot.scr presence
      * ext2/3/4 rootfs partition

    .img.gz and .img.xz are decompressed with 7-Zip into a temporary folder
    first (7z.exe must be in PATH).

    Exit codes:
        0 = image looks usable for the M10 (S802)
        1 = usable but with warnings (missing optional pieces, suspicious name...)
        2 = blocking problem (not a disk image, no FAT boot partition, no
            aml_autoscript and no dtb, or the file looks like an S905+ image)

.PARAMETER ImagePath
    Path to the image (.img, .img.gz or .img.xz).

.PARAMETER ReportDir
    Directory for the report file. Defaults to .\reports next to this script.

.PARAMETER SkipHash
    Skip SHA256 calculation (faster for multi-GB files).

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\scripts\01b-inspect-image.ps1 -ImagePath D:\images\armbian-s812.img

.NOTES
    Project: M10-S802 Linux toolchain
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ImagePath,

    [string]$ReportDir = "",

    [switch]$SkipHash
)

$ErrorActionPreference = "Stop"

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

function Get-ToolPath {
    param([string]$Name)
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($null -ne $cmd) { return $cmd.Source }
    return $null
}

function Expand-ImageIfNeeded {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { throw "Image not found: $Path" }
    if ((Get-Item -LiteralPath $Path).PSIsContainer) { throw "Image path is a directory, not a file: $Path" }

    $ext = [System.IO.Path]::GetExtension($Path).ToLowerInvariant()
    if ($Path.ToLowerInvariant().EndsWith(".tar.xz")) { $ext = ".tar.xz" }
    if ($ext -eq ".img") {
        return @{ Path = $Path; TempDir = $null }
    }
    if ($ext -ne ".gz" -and $ext -ne ".xz" -and $ext -ne ".tar.xz") {
        throw "Unsupported extension '$ext'. Use .img, .img.gz, .img.xz or .img.tar.xz."
    }

    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("m10-inspect-" + [Guid]::NewGuid().ToString("N"))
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

# ---------------------------------------------------------------------------
# Low-level helpers
# ---------------------------------------------------------------------------
function Read-At {
    param([System.IO.FileStream]$Fs, [long]$Offset, [int]$Count)
    if ($Offset -lt 0 -or ($Offset + $Count) -gt $Fs.Length) { return $null }
    [void]$Fs.Seek($Offset, [System.IO.SeekOrigin]::Begin)
    $buf = New-Object byte[] $Count
    $read = 0
    while ($read -lt $Count) {
        $n = $Fs.Read($buf, $read, $Count - $read)
        if ($n -le 0) { break }
        $read += $n
    }
    if ($read -lt $Count) { return $null }
    return $buf
}

function Get-U16 { param([byte[]]$B, [int]$O) return [int][BitConverter]::ToUInt16($B, $O) }
function Get-U32 { param([byte[]]$B, [int]$O) return [long][BitConverter]::ToUInt32($B, $O) }
function Get-U64 { param([byte[]]$B, [int]$O) return [long][BitConverter]::ToUInt64($B, $O) }

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return ("{0:N2} GB" -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ("{0:N1} MB" -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ("{0:N1} KB" -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Get-AsciiZ {
    param([byte[]]$B, [int]$Offset, [int]$MaxLen)
    $end = $Offset
    $limit = [Math]::Min($B.Length, $Offset + $MaxLen)
    while ($end -lt $limit -and $B[$end] -ne 0) { $end++ }
    return [System.Text.Encoding]::ASCII.GetString($B, $Offset, $end - $Offset)
}

function Get-PartitionList {
    param([System.IO.FileStream]$Fs, [byte[]]$Sector0)

    $parts = New-Object System.Collections.Generic.List[object]
    $mbrSigOk = ($Sector0[510] -eq 0x55 -and $Sector0[511] -eq 0xAA)
    if (-not $mbrSigOk) { return $parts }

    $isProtective = ($Sector0[446 + 4] -eq 0xEE)
    $isGpt = $false
    $gpt = $null
    if ($isProtective) {
        $gpt = Read-At -Fs $Fs -Offset 512 -Count 512
        if ($null -ne $gpt -and [System.Text.Encoding]::ASCII.GetString($gpt, 0, 8) -eq "EFI PART") {
            $isGpt = $true
        }
    }

    if ($isGpt) {
        $entryLba = Get-U64 $gpt 72
        $entryCount = [int](Get-U32 $gpt 80)
        $entrySize = [int](Get-U32 $gpt 84)
        if ($entrySize -lt 128 -or $entrySize -gt 1024 -or $entryCount -gt 256) {
            return $parts
        }
        $tableBytes = $entryCount * $entrySize
        $table = Read-At -Fs $Fs -Offset ($entryLba * 512) -Count $tableBytes
        if ($null -eq $table) { return $parts }
        for ($i = 0; $i -lt $entryCount; $i++) {
            $o = $i * $entrySize
            $typeGuid = New-Object byte[] 16
            [Array]::Copy($table, $o, $typeGuid, 0, 16)
            $allZero = $true
            foreach ($b in $typeGuid) { if ($b -ne 0) { $allZero = $false; break } }
            if ($allZero) { continue }
            $firstLba = Get-U64 $table ($o + 32)
            $lastLba = Get-U64 $table ($o + 40)
            $nameLen = [Math]::Min(72, $entrySize - 56)
            $name = [System.Text.Encoding]::Unicode.GetString($table, $o + 56, $nameLen).TrimEnd([char]0)
            $parts.Add([pscustomobject]@{
                Index     = $parts.Count + 1
                Scheme    = "GPT"
                Type      = ("GUID {0}" -f (($typeGuid[0..3] | ForEach-Object { $_.ToString("x2") }) -join ""))
                Offset    = $firstLba * 512
                SizeBytes = ($lastLba - $firstLba + 1) * 512
                Name      = $name
                MbrType   = 0
            })
        }
        return $parts
    }

    for ($i = 0; $i -lt 4; $i++) {
        $o = 446 + $i * 16
        $type = [int]$Sector0[$o + 4]
        if ($type -eq 0) { continue }
        $startLba = Get-U32 $Sector0 ($o + 8)
        $sectors = Get-U32 $Sector0 ($o + 12)
        if ($sectors -le 0) { continue }
        $parts.Add([pscustomobject]@{
            Index     = $parts.Count + 1
            Scheme    = "MBR"
            Type      = ("0x{0:X2}" -f $type)
            Offset    = $startLba * 512
            SizeBytes = $sectors * 512
            Name      = ""
            MbrType   = $type
        })
    }
    return $parts
}

# ---------------------------------------------------------------------------
# FAT12/16/32 reader (read-only, enough to list files and read small text)
# ---------------------------------------------------------------------------
function Get-FatInfo {
    param([System.IO.FileStream]$Fs, [long]$PartOffset, [long]$PartSize)

    $bs = Read-At -Fs $Fs -Offset $PartOffset -Count 512
    if ($null -eq $bs) { return $null }
    if (-not ($bs[510] -eq 0x55 -and $bs[511] -eq 0xAA)) { return $null }

    $bps = Get-U16 $bs 11
    $spc = [int]$bs[13]
    $reserved = Get-U16 $bs 14
    $numFats = [int]$bs[16]
    $rootEntries = Get-U16 $bs 17
    $total16 = Get-U16 $bs 19
    $fatSize16 = Get-U16 $bs 22
    $total32 = Get-U32 $bs 32
    $fatSize32 = Get-U32 $bs 36

    $validBps = @(512, 1024, 2048, 4096)
    if (($validBps -notcontains $bps) -or $spc -lt 1 -or ($spc -band ($spc - 1)) -ne 0 -or $numFats -lt 1 -or $numFats -gt 4 -or $reserved -lt 1) {
        return $null
    }
    if ($fatSize16 -eq 0 -and $fatSize32 -eq 0) { return $null }

    $fatSize = if ($fatSize16 -ne 0) { $fatSize16 } else { $fatSize32 }
    $totalSectors = if ($total16 -ne 0) { $total16 } else { $total32 }
    $rootDirSectors = [int][Math]::Floor(($rootEntries * 32 + $bps - 1) / $bps)
    $dataStart = $reserved + ($numFats * $fatSize) + $rootDirSectors
    if ($dataStart -ge $totalSectors) { return $null }

    $dataSectors = $totalSectors - $dataStart
    $clusterCount = [int]([Math]::Floor($dataSectors / $spc))
    $fatType = 12
    if ($clusterCount -ge 65525) { $fatType = 32 } elseif ($clusterCount -ge 4085) { $fatType = 16 }

    $rootCluster = 0
    if ($fatType -eq 32) {
        $rootCluster = Get-U32 $bs 44
        if ($rootCluster -lt 2) { return $null }
    }

    # FAT table (first copy). Guard against absurd sizes.
    $fatBytesLen = $fatSize * $bps
    if ($fatBytesLen -gt 64MB) { return $null }
    $fat = Read-At -Fs $Fs -Offset ($PartOffset + $reserved * $bps) -Count ([int]$fatBytesLen)
    if ($null -eq $fat) { return $null }

    return [pscustomobject]@{
        Bps           = $bps
        Spc           = $spc
        Reserved      = $reserved
        NumFats       = $numFats
        RootEntries   = $rootEntries
        FatSize       = $fatSize
        TotalSectors  = $totalSectors
        RootDirSectors = $rootDirSectors
        DataStart     = $dataStart
        ClusterCount  = $clusterCount
        FatType       = $fatType
        RootCluster   = $rootCluster
        Fat           = $fat
        PartOffset    = $PartOffset
    }
}

function Get-FatChain {
    param($Info, [int]$StartCluster, [int]$Limit)

    $chain = New-Object System.Collections.Generic.List[int]
    if ($StartCluster -lt 2) { return $chain }
    $fat = $Info.Fat
    $maxCluster = $Info.ClusterCount + 2
    $c = $StartCluster
    while ($c -ge 2 -and $c -lt $maxCluster -and $chain.Count -lt $Limit) {
        $chain.Add($c)
        $next = 0
        if ($Info.FatType -eq 32) {
            $idx = $c * 4
            if ($idx + 4 -gt $fat.Length) { break }
            $next = [int](([BitConverter]::ToUInt32($fat, $idx)) -band 0x0FFFFFFF)
            if ($next -ge 0x0FFFFFF8) { break }
        } elseif ($Info.FatType -eq 16) {
            $idx = $c * 2
            if ($idx + 2 -gt $fat.Length) { break }
            $next = [int]([BitConverter]::ToUInt16($fat, $idx))
            if ($next -ge 0xFFF8) { break }
        } else {
            # FAT12
            $idx = [int]([Math]::Floor($c * 3 / 2))
            if ($idx + 1 -ge $fat.Length) { break }
            $val = [int]$fat[$idx] -bor ([int]$fat[$idx + 1] -shl 8)
            if ($c -band 1) { $next = $val -shr 4 } else { $next = $val -band 0x0FFF }
            if ($next -ge 0x0FF8) { break }
        }
        if ($next -lt 2 -or $next -eq $c) { break }
        $c = $next
    }
    return $chain
}

function Read-FatClusterData {
    param($Info, $Fs, [int]$Cluster)
    $bytesPerCluster = $Info.Bps * $Info.Spc
    $offset = $Info.PartOffset + (($Info.DataStart + ($Cluster - 2) * $Info.Spc) * $Info.Bps)
    return Read-At -Fs $Fs -Offset $offset -Count $bytesPerCluster
}

function Get-FatDirEntries {
    param($Info, [System.IO.FileStream]$Fs, [int]$DirCluster, [bool]$IsRoot)

    $entries = New-Object System.Collections.Generic.List[object]
    $chunks = New-Object System.Collections.Generic.List[byte[]]

    if ($IsRoot -and $Info.FatType -ne 32) {
        $rootOffset = $Info.PartOffset + (($Info.Reserved + $Info.NumFats * $Info.FatSize) * $Info.Bps)
        $rootLen = $Info.RootEntries * 32
        if ($rootLen -gt 0) {
            $buf = Read-At -Fs $Fs -Offset $rootOffset -Count ([int]$rootLen)
            if ($null -ne $buf) { $chunks.Add($buf) }
        }
    } else {
        $start = if ($IsRoot) { $Info.RootCluster } else { $DirCluster }
        $chain = Get-FatChain -Info $Info -StartCluster $start -Limit 512
        foreach ($c in $chain) {
            $buf = Read-FatClusterData -Info $Info -Fs $Fs -Cluster $c
            if ($null -eq $buf) { break }
            $chunks.Add($buf)
        }
    }

    $done = $false
    $lfnParts = @{}
    foreach ($chunk in $chunks) {
        if ($done) { break }
        for ($o = 0; $o + 32 -le $chunk.Length; $o += 32) {
            $first = $chunk[$o]
            if ($first -eq 0x00) { $done = $true; break }
            if ($first -eq 0xE5) { $lfnParts = @{}; continue }
            $attr = [int]$chunk[$o + 11]
            if (($attr -band 0x3F) -eq 0x0F) {
                # Long file name entry: 13 UTF-16 characters, stored in reverse order.
                $seq = $first -band 0x1F
                if ($seq -ge 1 -and $seq -le 20) {
                    $chars = New-Object char[] 13
                    for ($k = 0; $k -lt 5; $k++)  { $chars[$k]      = [BitConverter]::ToUInt16($chunk, $o + 1 + $k * 2) }
                    for ($k = 0; $k -lt 6; $k++)  { $chars[5 + $k]  = [BitConverter]::ToUInt16($chunk, $o + 14 + $k * 2) }
                    for ($k = 0; $k -lt 2; $k++)  { $chars[11 + $k] = [BitConverter]::ToUInt16($chunk, $o + 28 + $k * 2) }
                    $lfnParts[$seq] = -join $chars
                }
                continue
            }
            if (($attr -band 0x08) -ne 0) { $lfnParts = @{}; continue }   # volume label

            $base = [System.Text.Encoding]::ASCII.GetString($chunk, $o, 8).TrimEnd([char[]]@([char]0, [char]32))
            $ext = [System.Text.Encoding]::ASCII.GetString($chunk, $o + 8, 3).TrimEnd([char[]]@([char]0, [char]32))
            if ($base.Length -gt 0 -and $chunk[$o] -eq 0x05) { $base = [string][char]0xE5 + $base.Substring(1) }
            $name = if ($ext.Length -gt 0) { "$base.$ext" } else { $base }

            if ($lfnParts.Count -gt 0) {
                $lfn = ""
                for ($s = 1; $s -le 20; $s++) { if ($lfnParts.ContainsKey($s)) { $lfn += $lfnParts[$s] } }
                $nul = $lfn.IndexOf([char]0)
                if ($nul -ge 0) { $lfn = $lfn.Substring(0, $nul) }
                if ($lfn.Length -gt 0) { $name = $lfn }
                $lfnParts = @{}
            }
            if ([string]::IsNullOrWhiteSpace($name)) { continue }

            $clusterLow = Get-U16 $chunk ($o + 26)
            $clusterHigh = 0
            if ($Info.FatType -eq 32) { $clusterHigh = Get-U16 $chunk ($o + 20) }
            $cluster = ($clusterHigh -shl 16) -bor $clusterLow
            $size = Get-U32 $chunk ($o + 28)

            $entries.Add([pscustomobject]@{
                Name    = $name
                IsDir   = (($attr -band 0x10) -ne 0)
                Cluster = [int]$cluster
                Size    = $size
            })
            if ($entries.Count -ge 600) { $done = $true; break }
        }
    }
    return $entries
}

function Read-FatFileText {
    param($Info, [System.IO.FileStream]$Fs, [int]$Cluster, [long]$Size, [int]$MaxBytes)
    if ($Size -le 0 -or $Cluster -lt 2) { return "" }
    $toRead = [long][Math]::Min($Size, $MaxBytes)
    $chain = Get-FatChain -Info $Info -StartCluster $Cluster -Limit 64
    $ms = New-Object System.IO.MemoryStream
    foreach ($c in $chain) {
        $buf = Read-FatClusterData -Info $Info -Fs $Fs -Cluster $c
        if ($null -eq $buf) { break }
        $take = [int][Math]::Min([long]$buf.Length, ($toRead - $ms.Length))
        if ($take -gt 0) { $ms.Write($buf, 0, $take) }
        if ($ms.Length -ge $toRead) { break }
    }
    return [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
}

function Test-NameInList {
    param([string]$Name, [string[]]$List)
    foreach ($n in $List) { if ($Name -ieq $n) { return $true } }
    return $false
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
$tempDirToClean = $null
try {
    Write-Line "M10-S802 image inspection - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" "TITLE"
    Write-Line "Input: $ImagePath"

    $expanded = Expand-ImageIfNeeded -Path $ImagePath
    $imgPath = $expanded.Path
    $tempDirToClean = $expanded.TempDir

    $fi = Get-Item -LiteralPath $imgPath
    Write-Line ("Image file: {0} ({1:N1} MB, modified {2})" -f $fi.FullName, ($fi.Length / 1MB), $fi.LastWriteTime)

    $fs = [System.IO.File]::Open($imgPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        # --- file name sanity -------------------------------------------------
        $baseName = [System.IO.Path]::GetFileName($ImagePath)
        if ($baseName -match 's9xxx|s905|s912|s922|s905x|s905w|s905l|rockchip|rk33') {
            Write-Line "File name '$baseName' looks like an S905+/Rockchip image. Those do NOT boot on S802 (32-bit ARMv7)." "FAIL"
        } elseif ($baseName -match 's812|s802|mxiii|meson8') {
            Write-Line "File name matches Aml-s812 / S802 / MXIII family: $baseName" "OK"
        } else {
            Write-Line "File name does not mention Aml-s812 / S802 / MXIII. Make sure it is a 32-bit S802/S812 build (not S905+, not x86/arm64)." "WARN"
        }

        # --- basic facts ------------------------------------------------------
        $sizeMB = [Math]::Round($fi.Length / 1MB, 1)
        if ($fi.Length -lt 200MB) {
            Write-Line "Image is only $sizeMB MB - too small for a usable Linux rootfs. Partial download or Android update zip?" "FAIL"
        } else {
            Write-Line "Size: $sizeMB MB" "OK"
        }

        if (-not $SkipHash) {
            Write-Host "[INFO]   Calculating SHA256 (this can take a while for large images)..."
            $hash = (Get-FileHash -LiteralPath $imgPath -Algorithm SHA256).Hash
            Write-Line "SHA256: $hash"
        } else {
            Write-Line "SHA256 skipped (-SkipHash)." "INFO"
        }

        $sector0 = Read-At -Fs $fs -Offset 0 -Count 512
        if ($null -eq $sector0 -or -not ($sector0[510] -eq 0x55 -and $sector0[511] -eq 0xAA)) {
            Write-Line "No 0x55AA MBR signature at offset 510. Not a raw disk image (Android burning package? archive? wrong file?)." "FAIL"
            throw "__ABORT__"
        }
        Write-Line "MBR boot signature 0x55AA found - raw disk image." "OK"

        # --- partitions -------------------------------------------------------
        Write-Line "Partition table" "TITLE"
        $parts = @(Get-PartitionList -Fs $fs -Sector0 $sector0)
        if ($parts.Count -eq 0) {
            Write-Line "No usable MBR/GPT partitions found." "FAIL"
            throw "__ABORT__"
        }

        $bootPart = $null
        $bootFat = $null
        $extParts = @()
        foreach ($p in $parts) {
            $first = Read-At -Fs $fs -Offset $p.Offset -Count 2048
            $kind = "unknown"
            if ($null -ne $first) {
                $sigOk = ($first[510] -eq 0x55 -and $first[511] -eq 0xAA)
                $fatLabel = ""
                if ($first.Length -ge 90) {
                    $l1 = [System.Text.Encoding]::ASCII.GetString($first, 54, 8)
                    $l2 = [System.Text.Encoding]::ASCII.GetString($first, 82, 8)
                    $l3 = [System.Text.Encoding]::ASCII.GetString($first, 36, 8)
                    if ($l1 -match '^FAT') { $fatLabel = $l1.Trim() }
                    elseif ($l2 -match '^FAT') { $fatLabel = $l2.Trim() }
                    elseif ($l3 -match '^FAT') { $fatLabel = $l3.Trim() }
                }
                if ($sigOk -and $fatLabel -ne "") {
                    $kind = "FAT ($fatLabel)"
                } elseif ($first.Length -ge 1082) {
                    $magic = [BitConverter]::ToUInt16($first, 1024 + 56)
                    if ($magic -eq 0xEF53) { $kind = "ext2/3/4" }
                }
                if ($kind -eq "unknown") {
                    $txt = [System.Text.Encoding]::ASCII.GetString($first, 0, [Math]::Min(256, $first.Length))
                    if ($txt -match 'AML|amlogic|LOGO|logo|dtb|boot') { $kind = "Amlogic raw (?)" }
                }
            }
            $label = ("p{0} [{1}{2}] {3} @ offset {4:N0}, {5}" -f $p.Index, $p.Type, $(if ($p.Name) { " '$($p.Name)'" } else { "" }), $kind, $p.Offset, (Format-Size $p.SizeBytes))
            Write-Line $label

            if ($kind -like "FAT*" -and $null -eq $bootFat) {
                $info = Get-FatInfo -Fs $fs -PartOffset $p.Offset -PartSize $p.SizeBytes
                if ($null -ne $info) {
                    $bootFat = $info
                    $bootPart = $p
                    Write-Line ("  -> FAT{0} boot partition: {1} bytes/sector, {2} sectors/cluster, {3} clusters" -f $info.FatType, $info.Bps, $info.Spc, $info.ClusterCount) "OK"
                }
            }
            if ($kind -eq "ext2/3/4") { $extParts += $p }
        }

        if ($null -eq $bootFat) {
            Write-Line "No FAT boot partition found. Amlogic u-boot needs a FAT partition with aml_autoscript + kernel + dtb." "FAIL"
            throw "__ABORT__"
        }
        if ($extParts.Count -eq 0) {
            Write-Line "No ext2/3/4 rootfs partition found. The image may not be a full Linux disk image." "WARN"
        } else {
            Write-Line ("Root filesystem partition(s): {0}" -f (($extParts | ForEach-Object { "p$($_.Index)" }) -join ", ")) "OK"
        }

        # --- FAT contents -----------------------------------------------------
        Write-Line "FAT boot partition contents" "TITLE"
        $rootEntries = @(Get-FatDirEntries -Info $bootFat -Fs $fs -DirCluster 0 -IsRoot $true)
        $names = @($rootEntries | ForEach-Object { $_.Name })
        Write-Line ("Root entries ({0}): {1}" -f $rootEntries.Count, (($rootEntries | Select-Object -First 60 | ForEach-Object { if ($_.IsDir) { "$($_.Name)/" } else { $_.Name } }) -join ", "))

        $hasAutoscript = (Test-NameInList "aml_autoscript" $names)
        $hasAutoscriptZip = (Test-NameInList "aml_autoscript.zip" $names)
        $hasUEnvIni = (Test-NameInList "uEnv.ini" $names)
        $hasUEnvTxt = (Test-NameInList "uEnv.txt" $names)
        $hasArmbianEnv = (Test-NameInList "armbianEnv.txt" $names)
        $hasDtbImg = (Test-NameInList "dtb.img" $names)
        $dtbDir = $rootEntries | Where-Object { $_.IsDir -and ($_.Name -ieq "dtb" -or $_.Name -ieq "dtbs") } | Select-Object -First 1
        $kernelNames = @("zImage", "Image", "uImage", "vmlinuz", "initrd.img", "uInitrd", "boot.scr", "boot.ini", "emmc_autoscript", "s805_autoscript")
        $foundKernel = @($names | Where-Object { Test-NameInList $_ $kernelNames })

        if ($hasAutoscript) {
            $entry = $rootEntries | Where-Object { $_.Name -ieq "aml_autoscript" } | Select-Object -First 1
            Write-Line ("aml_autoscript present ({0}) - u-boot recovery can run it." -f (Format-Size $entry.Size)) "OK"
        } elseif ($hasAutoscriptZip) {
            Write-Line "aml_autoscript.zip present (no plain aml_autoscript). Usable via Android 'local update', or extract it next to the zip." "WARN"
        } elseif (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) "assets\aml_autoscript") -PathType Leaf) {
            $hasS805 = (Test-NameInList "s805_autoscript" $names)
            if ($hasS805) {
                Write-Line "aml_autoscript NOT in the image (normal for B860A 27.02 builds) - reset-button boot needs it, but assets\aml_autoscript ships with this toolkit and 03b-set-dtb.ps1 -Apply copies it to the FAT root after writing." "WARN"
            } else {
                Write-Line "aml_autoscript NOT found in the FAT root and neither is s805_autoscript - this image may not be bootable via the reset-button method." "FAIL"
            }
        } else {
            Write-Line "aml_autoscript NOT found in the FAT root. The reset-button method will not work without it (copy it from the image archive / release page)." "FAIL"
        }
        if ($hasUEnvIni) { Write-Line "uEnv.ini present." "OK" }
        if ($hasUEnvTxt) { Write-Line "uEnv.txt present." "OK" }
        if ($hasArmbianEnv) { Write-Line "armbianEnv.txt present (Armbian mainline layout; DTB is selected by dtb_file=/dtb/<name>.dtb)." "OK" }
        if (-not $hasUEnvIni -and -not $hasUEnvTxt -and -not $hasArmbianEnv) { Write-Line "No uEnv.ini, uEnv.txt or armbianEnv.txt present - check how this image selects its DTB (dtb.img?)." "WARN" }
        if ($foundKernel.Count -gt 0) {
            Write-Line ("Kernel/boot files: {0}" -f ($foundKernel -join ", ")) "OK"
        } else {
            Write-Line "No kernel / initrd / boot.scr files found in the FAT root. Is this really a bootable Linux image?" "WARN"
        }

        # --- uEnv / armbianEnv preview ----------------------------------------
        foreach ($cfgName in @("uEnv.ini", "uEnv.txt", "armbianEnv.txt")) {
            $cfg = $rootEntries | Where-Object { $_.Name -ieq $cfgName } | Select-Object -First 1
            if ($null -eq $cfg) { continue }
            $text = Read-FatFileText -Info $bootFat -Fs $fs -Cluster $cfg.Cluster -Size $cfg.Size -MaxBytes 8192
            $raw = [System.Text.Encoding]::UTF8.GetBytes($text)
            Write-Line "--- $cfgName ($($cfg.Size) bytes) ---"
            $hasBom = ($text.Length -gt 0 -and [int]$text[0] -eq 0xFEFF)
            $hasCrlf = $text.Contains("`r`n")
            if ($hasBom) { Write-Line "$cfgName starts with a UTF-8 BOM - some u-boot builds fail to parse the first line. Re-save as UTF-8 without BOM." "WARN" }
            if ($hasCrlf) { Write-Line "$cfgName uses CRLF line endings - u-boot/Linux may keep a trailing CR in values. Prefer LF (03b-set-dtb.ps1 rewrites it correctly)." "WARN" }
            $lines = $text -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -First 25
            foreach ($ln in $lines) {
                $show = $ln
                if ($show.Length -gt 160) { $show = $show.Substring(0, 157) + "..." }
                Write-Line ("  | " + $show)
            }
            $dtbLine = $text -split "`r?`n" | Where-Object { $_ -match '^\s*(dtb_name|fdtfile|dtb_file|dbt_file)\s*=' } | Select-Object -First 1
            if ($dtbLine) {
                $val = ($dtbLine -replace '^\s*(dtb_name|fdtfile|dtb_file|dbt_file)\s*=\s*', '').Trim().Trim('"')
                Write-Line ("  selected DTB: {0}" -f $val) "INFO"
            }
        }

        # --- DTB files --------------------------------------------------------
        $preferred = @("meson8-minix-neo-x8.dtb", "meson8b-mxiii.dtb", "meson8m2-mxiii-plus.dtb", "meson8b-mxiii-plus.dtb", "meson8b-mxq.dtb", "meson8b-ec100.dtb", "meson8b-odroidc1.dtb")
        if ($null -ne $dtbDir) {
            $dtbEntries = @(Get-FatDirEntries -Info $bootFat -Fs $fs -DirCluster $dtbDir.Cluster -IsRoot $false)
            $dtbs = @($dtbEntries | Where-Object { -not $_.IsDir -and $_.Name -match '\.dtb$' })
            if ($dtbs.Count -eq 0) {
                Write-Line "Directory '$($dtbDir.Name)/' exists but contains no .dtb files." "FAIL"
            } else {
                Write-Line ("DTB directory '$($dtbDir.Name)/' contains {0} .dtb file(s):" -f $dtbs.Count) "OK"
                foreach ($d in ($dtbs | Sort-Object Name)) {
                    $mark = ""
                    if ($d.Name -ieq "meson8-minix-neo-x8.dtb") { $mark = "  <== PREFERRED (only mainline S802/meson8 board)" }
                    elseif ($preferred -contains $d.Name.ToLowerInvariant()) { $mark = "  <== candidate" }
                    elseif ($d.Name -match '^meson8') { $mark = "  <== meson8 family" }
                    Write-Line ("  {0} ({1}){2}" -f $d.Name, (Format-Size $d.Size), $mark)
                }
                $hasPreferredDtb = @($dtbs | Where-Object { $_.Name -ieq "meson8-minix-neo-x8.dtb" }).Count -gt 0
                if (-not $hasPreferredDtb) {
                    Write-Line "meson8-minix-neo-x8.dtb (only mainline S802/meson8 board) is not in this image - for the B860A images try meson8m2-mxiii-plus.dtb (S812) first, then meson8b-mxq.dtb (S805 fallback); 03b-set-dtb.ps1 ranks them." "WARN"
                }
            }
        } elseif ($hasDtbImg) {
            $entry = $rootEntries | Where-Object { $_.Name -ieq "dtb.img" } | Select-Object -First 1
            Write-Line ("dtb.img present in root ({0}) - this image selects its DTB via dtb.img (03b-set-dtb.ps1 copies the chosen dtb there)." -f (Format-Size $entry.Size)) "OK"
        } else {
            Write-Line "Neither a dtb/ directory nor a root dtb.img found - cannot select a DTB." "FAIL"
        }
    } finally {
        $fs.Close()
    }
}
catch {
    if ($_.Exception.Message -ne "__ABORT__") {
        Write-Line "Inspection error: $($_.Exception.Message)" "FAIL"
    }
}
finally {
    if ($null -ne $tempDirToClean -and (Test-Path -LiteralPath $tempDirToClean)) {
        try { Remove-Item -LiteralPath $tempDirToClean -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

# ---------------------------------------------------------------------------
# Summary + report
# ---------------------------------------------------------------------------
Write-Line "Summary" "TITLE"
if ($script:FailCount -gt 0) {
    Write-Line ("Verdict: NOT READY ({0} blocking, {1} warnings) - do NOT write this image yet." -f $script:FailCount, $script:WarnCount) "FAIL"
} elseif ($script:WarnCount -gt 0) {
    Write-Line ("Verdict: USABLE WITH CAVEATS ({0} warnings). Review the warnings above before writing." -f $script:WarnCount) "WARN"
} else {
    Write-Line "Verdict: image looks ready for the M10 (S802)." "OK"
}

try {
    if (-not (Test-Path -LiteralPath $ReportDir)) {
        [void](New-Item -ItemType Directory -Path $ReportDir -Force)
    }
    $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $reportFile = Join-Path $ReportDir "inspect-$stamp.txt"
    $script:Report | Out-File -FilePath $reportFile -Encoding UTF8
    Write-Host ""
    Write-Host "Report saved to: $reportFile" -ForegroundColor Cyan
} catch {
    Write-Host "Could not write report: $($_.Exception.Message)" -ForegroundColor Yellow
}

if ($script:FailCount -gt 0) { exit 2 }
if ($script:WarnCount -gt 0) { exit 1 }
exit 0
