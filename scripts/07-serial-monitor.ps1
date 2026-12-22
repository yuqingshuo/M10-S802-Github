#Requires -Version 5.1
<#
.SYNOPSIS
    Read the TTL/UART debug console of the M10 (Amlogic S802) on Windows and
    save everything to a log file. No PuTTY/MobaXterm needed.

.DESCRIPTION
    Opens a COM port at 115200 8N1 (no flow control) and prints whatever the
    box outputs: u-boot banner, aml_autoscript, kernel log, login prompt.
    Press Ctrl+C to stop; the log file is flushed continuously and kept.

    Wiring reminder (CH340G / CP2102 module set to 3.3V):
        module GND <-> board GND
        module RXD <-> board TX
        module TXD <-> board RX
        do NOT connect VCC

.PARAMETER Port
    COM port name, e.g. COM3. Omit (with -ListPorts) to just list ports.

.PARAMETER Baud
    Baud rate. Default 115200 (8N1, no flow control).

.PARAMETER LogPath
    Log file. Default: .\reports\serial-<timestamp>.log

.PARAMETER Seconds
    Stop automatically after N seconds (0 = run until Ctrl+C).

.PARAMETER ListPorts
    List available COM ports and exit.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\scripts\07-serial-monitor.ps1 -ListPorts

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\scripts\07-serial-monitor.ps1 -Port COM3

.NOTES
    Project: M10-S802 Linux toolchain
#>
[CmdletBinding()]
param(
    [string]$Port = "",
    [int]$Baud = 115200,
    [string]$LogPath = "",
    [int]$Seconds = 0,
    [switch]$ListPorts
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot

function Show-Ports {
    $names = @([System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object -Unique)
    $friendly = @{}
    try {
        Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '\((COM\d+)\)' } |
            ForEach-Object { $friendly[$Matches[1]] = $_.Name }
    } catch { }
    if ($names.Count -eq 0) {
        Write-Host "No COM ports found. Plug in the USB-TTL adapter and check Device Manager (drivers for CH340/CP2102)." -ForegroundColor Yellow
        return
    }
    Write-Host "Available COM ports:" -ForegroundColor Cyan
    foreach ($n in $names) {
        $desc = if ($friendly.ContainsKey($n)) { $friendly[$n] } else { "" }
        Write-Host ("  {0,-8} {1}" -f $n, $desc)
    }
}

if ($ListPorts -or [string]::IsNullOrWhiteSpace($Port)) {
    Show-Ports
    if ([string]::IsNullOrWhiteSpace($Port)) {
        Write-Host ""
        Write-Host "Usage: 07-serial-monitor.ps1 -Port COM3 [-Baud 115200] [-Seconds 0] [-LogPath <file>]" -ForegroundColor Cyan
    }
    exit 0
}

if ($Port -match '^\d+$') { $Port = "COM$Port" }
if ([string]::IsNullOrWhiteSpace($LogPath)) {
    $LogPath = Join-Path $root ("reports\serial-" + (Get-Date -Format "yyyyMMdd-HHmmss") + ".log")
}
$logDir = Split-Path -Parent $LogPath
if ($logDir -and -not (Test-Path -LiteralPath $logDir)) { [void](New-Item -ItemType Directory -Path $logDir -Force) }

$sp = New-Object System.IO.Ports.SerialPort
$sp.PortName = $Port
$sp.BaudRate = $Baud
$sp.DataBits = 8
$sp.Parity = [System.IO.Ports.Parity]::None
$sp.StopBits = [System.IO.Ports.StopBits]::One
$sp.Handshake = [System.IO.Ports.Handshake]::None
$sp.ReadTimeout = 500
$sp.WriteTimeout = 500
$sp.Encoding = [System.Text.Encoding]::ASCII

$writer = New-Object System.IO.StreamWriter($LogPath, $true, (New-Object System.Text.UTF8Encoding($false)))
$writer.AutoFlush = $true

Write-Host "[INFO] Opening $Port at $Baud 8N1 (no flow control) ..." -ForegroundColor Cyan
Write-Host "[INFO] Log file: $LogPath"
Write-Host "[INFO] Press Ctrl+C to stop. Power-cycle the box now to capture u-boot." -ForegroundColor Cyan
Write-Host ""

$start = Get-Date
try {
    $sp.Open()
    $writer.WriteLine("# serial capture started $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') port=$Port baud=$Baud")
    while ($true) {
        try {
            $chunk = $sp.ReadExisting()
            if ($chunk -and $chunk.Length -gt 0) {
                Write-Host -NoNewline $chunk
                $writer.Write($chunk)
            }
        } catch [System.TimeoutException] {
            # normal: no data within ReadTimeout
        }
        if ($Seconds -gt 0 -and ((Get-Date) - $start).TotalSeconds -ge $Seconds) {
            Write-Host ""
            Write-Host "[INFO] Reached -Seconds $Seconds, stopping." -ForegroundColor Cyan
            break
        }
        Start-Sleep -Milliseconds 30
    }
}
catch [System.UnauthorizedAccessException] {
    Write-Host "[FAIL] $Port is in use by another program (close PuTTY / MobaXterm / Arduino IDE and retry)." -ForegroundColor Red
    exit 2
}
catch [System.IO.IOException] {
    Write-Host "[FAIL] Cannot open ${Port}: $($_.Exception.Message). Check the port name with -ListPorts." -ForegroundColor Red
    exit 2
}
finally {
    try { if ($sp.IsOpen) { $sp.Close() } } catch { }
    try { $writer.WriteLine(""); $writer.WriteLine("# serial capture ended $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"); $writer.Close() } catch { }
    $sp.Dispose()
}

Write-Host "[INFO] Log saved: $LogPath" -ForegroundColor Cyan
exit 0
