#Requires -Version 5.1
<#
.SYNOPSIS
    Simple menu launcher for the M10-S802 Windows-side scripts.

.DESCRIPTION
    Wraps the PC-side scripts (preflight, image inspection, USB writer, DTB
    switcher, adb backup wrapper, serial monitor) in a small console menu.
    Run from an elevated PowerShell for USB drive writing.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\scripts\00-menu.ps1
#>
[CmdletBinding()]
param()

$root = Split-Path -Parent $PSScriptRoot
$preflight  = Join-Path $PSScriptRoot "01-pc-preflight.ps1"
$inspector  = Join-Path $PSScriptRoot "01b-inspect-image.ps1"
$backup     = Join-Path $PSScriptRoot "02b-pc-backup.ps1"
$writer     = Join-Path $PSScriptRoot "03-write-usb.ps1"
$dtbTool    = Join-Path $PSScriptRoot "03b-set-dtb.ps1"
$serial     = Join-Path $PSScriptRoot "07-serial-monitor.ps1"
$reports    = Join-Path $root "reports"

function Pause-Menu {
    Write-Host ""
    [void](Read-Host "Press Enter to return to the menu")
}

while ($true) {
    Write-Host ""
    Write-Host "==============================================" -ForegroundColor Cyan
    Write-Host " M10-S802 (Amlogic S802) Linux flashing menu" -ForegroundColor Cyan
    Write-Host "==============================================" -ForegroundColor Cyan
    Write-Host "  1  Run PC preflight check (read-only)"
    Write-Host "  2  Inspect Linux image (partitions / FAT / DTB, read-only)"
    Write-Host "  3  Write Linux image to USB drive (DESTRUCTIVE; or use balenaEtcher instead)"
    Write-Host "  4  List / switch DTB on the mounted USB boot partition"
    Write-Host "  5  Backup box partitions over adb (push / run / pull / verify)"
    Write-Host "  6  Serial monitor (TTL 115200 8N1, log to reports\)"
    Write-Host "  7  List saved reports"
    Write-Host "  8  Open project folder"
    Write-Host "  0  Exit"
    Write-Host ""
    $choice = Read-Host "Select"

    if ($choice -eq "0") { break }

    switch ($choice) {
        "1" {
            $img = Read-Host "Image path (press Enter to skip image check)"
            if ([string]::IsNullOrWhiteSpace($img)) {
                & $preflight
            } else {
                & $preflight -ImagePath $img.Trim('"')
            }
            Pause-Menu
        }
        "2" {
            $img = Read-Host "Image path (.img / .img.gz / .img.xz)"
            if ([string]::IsNullOrWhiteSpace($img)) {
                Write-Host "No image given." -ForegroundColor Yellow
            } else {
                & $inspector -ImagePath $img.Trim('"')
            }
            Pause-Menu
        }
        "3" {
            $img = Read-Host "Image path (.img / .img.gz / .img.xz)"
            if ([string]::IsNullOrWhiteSpace($img)) {
                Write-Host "No image given." -ForegroundColor Yellow
            } else {
                & $writer -ImagePath $img.Trim('"')
            }
            Pause-Menu
        }
        "4" {
            $dtb = Read-Host "DTB file name (press Enter to only list candidates and current setting)"
            if ([string]::IsNullOrWhiteSpace($dtb)) {
                & $dtbTool -List
            } else {
                & $dtbTool -Dtb $dtb.Trim('"')
                $go = Read-Host "Apply this change? Type YES"
                if ($go -ceq "YES") { & $dtbTool -Dtb $dtb.Trim('"') -Apply }
            }
            Pause-Menu
        }
        "5" {
            $box = Read-Host "Box IP for network adb (press Enter to use the single USB-connected device)"
            if ([string]::IsNullOrWhiteSpace($box)) {
                & $backup
            } else {
                & $backup -Box $box.Trim()
            }
            Pause-Menu
        }
        "6" {
            & $serial -ListPorts
            $port = Read-Host "COM port (e.g. COM3, press Enter to cancel)"
            if (-not [string]::IsNullOrWhiteSpace($port)) {
                & $serial -Port $port.Trim()
            }
            Pause-Menu
        }
        "7" {
            if (Test-Path -LiteralPath $reports) {
                Get-ChildItem -LiteralPath $reports -File | Sort-Object LastWriteTime -Descending |
                    Select-Object Name, Length, LastWriteTime | Format-Table -AutoSize
            } else {
                Write-Host "No reports directory yet." -ForegroundColor Yellow
            }
            Pause-Menu
        }
        "8" {
            Start-Process explorer.exe -ArgumentList $root
        }
        default {
            Write-Host "Unknown choice: $choice" -ForegroundColor Yellow
        }
    }
}
