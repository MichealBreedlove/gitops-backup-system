#Requires -Version 5.1
<#
.SYNOPSIS
    GitOps backup collector for Windows nodes (Jasper/GamingPC).

.DESCRIPTION
    Collects the operational state of a Windows homelab node and writes
    structured JSON/text output to a staging directory for sanitization
    and git commit.

    Captures: installed software, running services, scheduled tasks,
    network config, WSL state, Docker Desktop state, and system hardware info.

.PARAMETER NodeName
    Name of this node. Defaults to $env:COMPUTERNAME.

.PARAMETER StagingDir
    Path for staging output. Defaults to $env:TEMP\lab-backup-staging.

.EXAMPLE
    .\LabBackup.ps1 -NodeName jasper
    .\LabBackup.ps1 -NodeName jasper -StagingDir C:\Temp\backup

.NOTES
    Author: Micheal Breedlove
    Run as Administrator for full hardware and service access.
#>

[CmdletBinding()]
param(
    [string]$NodeName   = $env:COMPUTERNAME.ToLower(),
    [string]$StagingDir = (Join-Path $env:TEMP 'lab-backup-staging')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'    # Log errors but don't abort entire backup

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------
$Timestamp  = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ssZ')
$BackupDir  = Join-Path $StagingDir $NodeName
$LogFile    = Join-Path $StagingDir 'backup.log'

$Subdirs = @('services','software','network','tasks','docker','wsl','configs','hardware')
foreach ($sub in $Subdirs) {
    New-Item -ItemType Directory -Path (Join-Path $BackupDir $sub) -Force | Out-Null
}
New-Item -ItemType File -Path $LogFile -Force | Out-Null

function Write-Log {
    param([string]$Level, [string]$Message)
    $entry = "[$Timestamp] [$Level] $Message"
    Write-Host $entry
    Add-Content -Path $LogFile -Value $entry
}

function Write-Info  { param([string]$m) Write-Log 'INFO ' $m }
function Write-Warn  { param([string]$m) Write-Log 'WARN ' $m }
function Write-Error { param([string]$m) Write-Log 'ERROR' $m }

# ---------------------------------------------------------------------------
# Metadata
# ---------------------------------------------------------------------------
function Collect-Metadata {
    Write-Info "Collecting node metadata..."

    $osInfo   = Get-CimInstance Win32_OperatingSystem
    $cpuInfo  = Get-CimInstance Win32_Processor | Select-Object -First 1

    $meta = [ordered]@{
        node                 = $NodeName
        hostname             = $env:COMPUTERNAME
        timestamp            = $Timestamp
        os_caption           = $osInfo.Caption
        os_version           = $osInfo.Version
        os_build             = $osInfo.BuildNumber
        cpu                  = $cpuInfo.Name
        uptime_hours         = [math]::Round(($osInfo.LocalDateTime - $osInfo.LastBootUpTime).TotalHours, 2)
        backup_script_version = '1.0.0'
    }

    $meta | ConvertTo-Json -Depth 3 | Out-File (Join-Path $BackupDir 'metadata.json') -Encoding UTF8
    Write-Info "Metadata written."
}

# ---------------------------------------------------------------------------
# Windows Services
# ---------------------------------------------------------------------------
function Collect-Services {
    Write-Info "Collecting Windows service state..."

    # All automatic-start services
    Get-Service | Where-Object { $_.StartType -eq 'Automatic' } |
        Select-Object Name, DisplayName, Status, StartType |
        ConvertTo-Json -Depth 2 |
        Out-File (Join-Path $BackupDir 'services\automatic-services.json') -Encoding UTF8

    # Currently running services
    Get-Service | Where-Object { $_.Status -eq 'Running' } |
        Select-Object Name, DisplayName, Status |
        ConvertTo-Json -Depth 2 |
        Out-File (Join-Path $BackupDir 'services\running-services.json') -Encoding UTF8

    # Stopped services that should be running
    Get-Service | Where-Object { $_.StartType -eq 'Automatic' -and $_.Status -ne 'Running' } |
        Select-Object Name, DisplayName, Status |
        ConvertTo-Json -Depth 2 |
        Out-File (Join-Path $BackupDir 'services\stopped-auto-services.json') -Encoding UTF8

    Write-Info "Service state collected."
}

# ---------------------------------------------------------------------------
# Installed Software
# ---------------------------------------------------------------------------
function Collect-Software {
    Write-Info "Collecting installed software..."

    # Uninstall registry — most installed apps
    $regPaths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )

    $apps = foreach ($path in $regPaths) {
        try {
            Get-ItemProperty $path -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName } |
                Select-Object DisplayName, DisplayVersion, Publisher, InstallDate
        } catch { }
    }

    $apps | Sort-Object DisplayName -Unique |
        ConvertTo-Json -Depth 2 |
        Out-File (Join-Path $BackupDir 'software\installed-apps.json') -Encoding UTF8

    # Winget packages (if available)
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        try {
            winget list --source winget 2>$null |
                Out-File (Join-Path $BackupDir 'software\winget-packages.txt') -Encoding UTF8
        } catch {
            Write-Warn "winget list failed: $_"
        }
    }

    # Chocolatey (if available)
    if (Get-Command choco -ErrorAction SilentlyContinue) {
        try {
            choco list --local-only 2>$null |
                Out-File (Join-Path $BackupDir 'software\choco-packages.txt') -Encoding UTF8
        } catch {
            Write-Warn "choco list failed: $_"
        }
    }

    # Scoop (if available)
    if (Get-Command scoop -ErrorAction SilentlyContinue) {
        try {
            scoop list 2>$null |
                Out-File (Join-Path $BackupDir 'software\scoop-packages.txt') -Encoding UTF8
        } catch {
            Write-Warn "scoop list failed: $_"
        }
    }

    Write-Info "Software inventory collected."
}

# ---------------------------------------------------------------------------
# Network Configuration
# ---------------------------------------------------------------------------
function Collect-Network {
    Write-Info "Collecting network configuration..."

    # Network adapters
    Get-NetAdapter |
        Select-Object Name, InterfaceDescription, Status, MacAddress, LinkSpeed |
        ConvertTo-Json -Depth 2 |
        Out-File (Join-Path $BackupDir 'network\adapters.json') -Encoding UTF8

    # IP addresses (sanitized by Sanitize.ps1)
    Get-NetIPAddress |
        Select-Object InterfaceAlias, AddressFamily, IPAddress, PrefixLength |
        ConvertTo-Json -Depth 2 |
        Out-File (Join-Path $BackupDir 'network\ip-addresses.json') -Encoding UTF8

    # Routes
    Get-NetRoute |
        Select-Object DestinationPrefix, NextHop, InterfaceAlias, RouteMetric |
        ConvertTo-Json -Depth 2 |
        Out-File (Join-Path $BackupDir 'network\routes.json') -Encoding UTF8

    # DNS settings
    Get-DnsClientServerAddress |
        Select-Object InterfaceAlias, AddressFamily, ServerAddresses |
        ConvertTo-Json -Depth 2 |
        Out-File (Join-Path $BackupDir 'network\dns.json') -Encoding UTF8

    # Firewall profile state
    Get-NetFirewallProfile |
        Select-Object Name, Enabled, DefaultInboundAction, DefaultOutboundAction |
        ConvertTo-Json -Depth 2 |
        Out-File (Join-Path $BackupDir 'network\firewall-profiles.json') -Encoding UTF8

    # Firewall rules (custom only — exclude built-in)
    Get-NetFirewallRule |
        Where-Object { $_.Owner -ne 'System' -or $_.DisplayName -notmatch '^@' } |
        Select-Object DisplayName, Direction, Action, Protocol, Enabled, Profile |
        ConvertTo-Json -Depth 2 |
        Out-File (Join-Path $BackupDir 'network\firewall-rules.json') -Encoding UTF8

    Write-Info "Network configuration collected."
}

# ---------------------------------------------------------------------------
# Scheduled Tasks
# ---------------------------------------------------------------------------
function Collect-ScheduledTasks {
    Write-Info "Collecting scheduled tasks..."

    # User-created tasks (exclude Microsoft built-ins)
    try {
        Get-ScheduledTask |
            Where-Object { $_.TaskPath -notmatch '\\Microsoft\\' } |
            Select-Object TaskName, TaskPath, State,
                @{N='Execute'; E={$_.Actions | ForEach-Object { $_.Execute } | Select-Object -First 1}},
                @{N='Triggers'; E={$_.Triggers | ForEach-Object { $_.CimClass.CimClassName }}} |
            ConvertTo-Json -Depth 3 |
            Out-File (Join-Path $BackupDir 'tasks\custom-scheduled-tasks.json') -Encoding UTF8
    } catch {
        Write-Warn "Scheduled task collection failed: $_"
    }

    Write-Info "Scheduled tasks collected."
}

# ---------------------------------------------------------------------------
# Docker Desktop
# ---------------------------------------------------------------------------
function Collect-Docker {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        Write-Info "Docker not found on $NodeName, skipping."
        'docker_not_installed' | Out-File (Join-Path $BackupDir 'docker\status.txt') -Encoding UTF8
        return
    }

    Write-Info "Collecting Docker Desktop state..."

    try {
        docker ps --format '{{json .}}' 2>$null |
            Out-File (Join-Path $BackupDir 'docker\running-containers.json') -Encoding UTF8

        docker ps -a --format '{{json .}}' 2>$null |
            Out-File (Join-Path $BackupDir 'docker\all-containers.json') -Encoding UTF8

        docker images --format '{{json .}}' 2>$null |
            Out-File (Join-Path $BackupDir 'docker\images.json') -Encoding UTF8

        docker volume ls --format '{{json .}}' 2>$null |
            Out-File (Join-Path $BackupDir 'docker\volumes.json') -Encoding UTF8
    } catch {
        Write-Warn "Docker collection partially failed: $_"
    }

    Write-Info "Docker state collected."
}

# ---------------------------------------------------------------------------
# WSL (Windows Subsystem for Linux)
# ---------------------------------------------------------------------------
function Collect-WSL {
    if (-not (Get-Command wsl -ErrorAction SilentlyContinue)) {
        Write-Info "WSL not found, skipping."
        return
    }

    Write-Info "Collecting WSL distribution state..."

    try {
        wsl --list --verbose 2>$null |
            Out-File (Join-Path $BackupDir 'wsl\distributions.txt') -Encoding UTF8
    } catch {
        Write-Warn "WSL list failed: $_"
    }

    Write-Info "WSL state collected."
}

# ---------------------------------------------------------------------------
# Hardware / System Info
# ---------------------------------------------------------------------------
function Collect-Hardware {
    Write-Info "Collecting hardware information..."

    $hw = [ordered]@{
        cpu = @(Get-CimInstance Win32_Processor |
            Select-Object Name, NumberOfCores, NumberOfLogicalProcessors, MaxClockSpeed)
        memory_gb = [math]::Round(
            (Get-CimInstance Win32_PhysicalMemory | Measure-Object -Property Capacity -Sum).Sum / 1GB, 2)
        disks = @(Get-CimInstance Win32_DiskDrive |
            Select-Object Model, MediaType,
                @{N='Size_GB'; E={[math]::Round($_.Size/1GB,2)}})
        gpus = @(Get-CimInstance Win32_VideoController |
            Select-Object Name, DriverVersion,
                @{N='VRAM_GB'; E={[math]::Round($_.AdapterRAM/1GB,2)}})
        motherboard = (Get-CimInstance Win32_BaseBoard |
            Select-Object -First 1 Manufacturer, Product, SerialNumber)
    }

    $hw | ConvertTo-Json -Depth 4 |
        Out-File (Join-Path $BackupDir 'hardware\hardware-info.json') -Encoding UTF8

    Write-Info "Hardware info collected."
}

# ---------------------------------------------------------------------------
# Key Config Files
# ---------------------------------------------------------------------------
function Collect-Configs {
    Write-Info "Collecting key configuration files..."

    # Environment variables (user-level, sanitized by Sanitize.ps1)
    [System.Environment]::GetEnvironmentVariables([System.EnvironmentVariableTarget]::User) |
        ConvertTo-Json -Depth 2 |
        Out-File (Join-Path $BackupDir 'configs\user-env-vars.json') -Encoding UTF8

    # Windows features enabled
    try {
        Get-WindowsOptionalFeature -Online 2>$null |
            Where-Object { $_.State -eq 'Enabled' } |
            Select-Object FeatureName, State |
            ConvertTo-Json -Depth 2 |
            Out-File (Join-Path $BackupDir 'configs\windows-features.json') -Encoding UTF8
    } catch {
        Write-Warn "Windows features collection failed (may need elevation): $_"
    }

    # PowerShell profile paths (not content — may contain credentials)
    @{
        CurrentUserCurrentHost = $PROFILE.CurrentUserCurrentHost
        AllUsersAllHosts       = $PROFILE.AllUsersAllHosts
    } | ConvertTo-Json |
        Out-File (Join-Path $BackupDir 'configs\powershell-profile-paths.json') -Encoding UTF8

    Write-Info "Configuration collected."
}

# ---------------------------------------------------------------------------
# Manifest
# ---------------------------------------------------------------------------
function Write-Manifest {
    Write-Info "Writing backup manifest..."
    $files = Get-ChildItem -Path $BackupDir -Recurse -File |
        Select-Object -ExpandProperty FullName |
        Sort-Object

    $files | Out-File (Join-Path $BackupDir 'MANIFEST.txt') -Encoding UTF8
    Add-Content -Path (Join-Path $BackupDir 'MANIFEST.txt') -Value "Total files: $($files.Count)"
    Write-Info "Manifest written: $($files.Count) files."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
Write-Info "=== Lab Backup Starting: $NodeName ==="

Collect-Metadata
Collect-Services
Collect-Software
Collect-Network
Collect-ScheduledTasks
Collect-Docker
Collect-WSL
Collect-Hardware
Collect-Configs
Write-Manifest

Write-Info "=== Lab Backup Complete: $BackupDir ==="
Write-Output $BackupDir
