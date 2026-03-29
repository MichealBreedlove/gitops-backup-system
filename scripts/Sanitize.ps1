#Requires -Version 5.1
<#
.SYNOPSIS
    Credential and secret sanitizer for Windows backup staging directories.

.DESCRIPTION
    Strips credentials, API keys, tokens, private keys, passwords, and other
    sensitive data from backup output BEFORE it is committed to git.

    Applies 11 pattern-based redaction rules matching the CI secret-scan gate,
    plus Windows-specific patterns (registry passwords, DPAPI blobs, etc.).

    Must run between LabBackup.ps1 and the git commit step.

.PARAMETER StagingDir
    Path to the staging directory created by LabBackup.ps1.

.PARAMETER NodeName
    Node identifier. Defaults to $env:COMPUTERNAME.

.PARAMETER RedactIPs
    If specified, also redacts RFC 1918 IP addresses.

.EXAMPLE
    .\Sanitize.ps1 -StagingDir $env:TEMP\lab-backup-staging -NodeName jasper

.NOTES
    Author: Micheal Breedlove
#>

[CmdletBinding()]
param(
    [string]$StagingDir = (Join-Path $env:TEMP 'lab-backup-staging'),
    [string]$NodeName   = $env:COMPUTERNAME.ToLower(),
    [switch]$RedactIPs
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------
$Timestamp    = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ssZ')
$BackupDir    = Join-Path $StagingDir $NodeName
$SanitizeLog  = Join-Path $StagingDir 'sanitize.log'
$Marker       = '[REDACTED]'
$RedactionCount = 0

New-Item -ItemType File -Path $SanitizeLog -Force | Out-Null

function Write-Log {
    param([string]$Level, [string]$Message)
    $entry = "[$Timestamp] [$Level] $Message"
    Write-Host $entry
    Add-Content -Path $SanitizeLog -Value $entry
}
function Write-Info  { param([string]$m) Write-Log 'INFO ' $m }
function Write-Warn  { param([string]$m) Write-Log 'WARN ' $m }
function Write-SError { param([string]$m) Write-Log 'ERROR' $m }

# ---------------------------------------------------------------------------
# Redaction Patterns (11 + Windows-specific)
# Aligned with .github/workflows/secret-scan.yml
# ---------------------------------------------------------------------------
$Patterns = @(
    # 1. AWS Access Key IDs
    @{ Name = 'AWS_ACCESS_KEY';    Regex = 'AKIA[0-9A-Z]{16}';                          Replace = "$Marker-AWS-KEYID"   }

    # 2. AWS Secret Access Keys
    @{ Name = 'AWS_SECRET_KEY';    Regex = '(?i)aws_secret_access_key\s*[=:]\s*\S{40}'; Replace = "$Marker-AWS-SECRET"  }

    # 3. GitHub Personal Access Tokens (classic)
    @{ Name = 'GITHUB_PAT';        Regex = 'ghp_[a-zA-Z0-9]{36}';                       Replace = "$Marker-GITHUB-PAT"  }

    # 4. GitHub Fine-grained PATs
    @{ Name = 'GITHUB_FGPAT';      Regex = 'github_pat_[a-zA-Z0-9_]{82}';               Replace = "$Marker-GITHUB-FGPAT" }

    # 5. OpenAI API keys
    @{ Name = 'OPENAI_KEY';        Regex = 'sk-[a-zA-Z0-9]{48}';                        Replace = "$Marker-OPENAI-KEY"  }

    # 6. Generic bearer / auth tokens
    @{ Name = 'GENERIC_TOKEN';     Regex = '(?i)token\s*[=:]\s*[a-f0-9]{32,}';          Replace = "$Marker-TOKEN"       }

    # 7. Database connection URIs
    @{ Name = 'DB_URI';            Regex = '[a-z]+://[^\s]+:[^@\s]+@[^\s]+';            Replace = "$Marker-DB-URI"      }

    # 8. Slack tokens
    @{ Name = 'SLACK_TOKEN';       Regex = 'xox[baprs]-[0-9A-Za-z\-]{10,}';            Replace = "$Marker-SLACK-TOKEN" }

    # 9. Private key headers
    @{ Name = 'PRIVATE_KEY';       Regex = '-----BEGIN\s+(RSA\s+|EC\s+|DSA\s+|OPENSSH\s+)?PRIVATE KEY-----'; Replace = "$Marker-PRIVATE-KEY-BLOCK" }

    # 10. Password assignments
    @{ Name = 'PASSWORD_FIELD';    Regex = '(?i)password\s*[=:]\s*\S{6,}';              Replace = "$Marker-PASSWORD"    }

    # 11. Generic API key assignments
    @{ Name = 'GENERIC_API_KEY';   Regex = '(?i)api_?key\s*[=:]\s*[A-Za-z0-9_\-]{16,}'; Replace = "$Marker-API-KEY"    }

    # Windows-specific patterns
    @{ Name = 'WINDOWS_PASSWORD';  Regex = '(?i)"Password"\s*:\s*"[^"]{6,}"';           Replace = "`"Password`": `"$Marker-PASSWORD`"" }
    @{ Name = 'CONN_STRING';       Regex = '(?i)(ConnectionString|connstr)\s*[=:]\s*"[^"]{20,}"'; Replace = "$Marker-CONN-STRING" }
    @{ Name = 'CERT_THUMBPRINT';   Regex = '[A-F0-9]{40}(?![A-F0-9])';                  Replace = "$Marker-CERT-THUMB"  }
)

# ---------------------------------------------------------------------------
# File exclusions — remove these entirely from staging
# ---------------------------------------------------------------------------
$ExcludedPatterns = @(
    '*.pfx', '*.p12', '*.cer', '*.pem', '*.key', '*.jks',
    '*.token', '*secret*', '*credential*', '*password*',
    '.env', '.env.*', 'id_rsa', 'id_ed25519'
)

# ---------------------------------------------------------------------------
# Helper: sanitize a single text file
# ---------------------------------------------------------------------------
function Invoke-SanitizeFile {
    param([string]$FilePath)

    # Skip non-text files
    $extension = [System.IO.Path]::GetExtension($FilePath).ToLower()
    $binaryExts = @('.exe','.dll','.bin','.zip','.gz','.tar','.png','.jpg','.ico','.db')
    if ($binaryExts -contains $extension) { return }

    # Skip empty files
    if ((Get-Item $FilePath).Length -eq 0) { return }

    try {
        $content = Get-Content -Path $FilePath -Raw -Encoding UTF8 -ErrorAction Stop
    } catch {
        Write-Warn "Could not read: $FilePath — $_"
        return
    }

    $original = $content
    $fileChanges = 0

    foreach ($pattern in $Patterns) {
        $matches = [regex]::Matches($content, $pattern.Regex)
        if ($matches.Count -gt 0) {
            $content = [regex]::Replace($content, $pattern.Regex, $pattern.Replace)
            Write-Info "  [$($pattern.Name)] Redacted $($matches.Count) match(es) in $(Split-Path $FilePath -Leaf)"
            $fileChanges += $matches.Count
            $script:RedactionCount += $matches.Count
        }
    }

    if ($fileChanges -gt 0) {
        Set-Content -Path $FilePath -Value $content -Encoding UTF8 -NoNewline
    }
}

# ---------------------------------------------------------------------------
# Remove excluded sensitive file types
# ---------------------------------------------------------------------------
function Remove-ExcludedFiles {
    Write-Info "Removing excluded sensitive file types..."

    foreach ($pattern in $ExcludedPatterns) {
        $found = Get-ChildItem -Path $BackupDir -Recurse -Filter $pattern -ErrorAction SilentlyContinue
        foreach ($f in $found) {
            Write-Warn "Removing excluded file: $($f.FullName)"
            Remove-Item -Path $f.FullName -Force
        }
    }
}

# ---------------------------------------------------------------------------
# Sanitize environment variables — remove known sensitive keys
# ---------------------------------------------------------------------------
function Sanitize-EnvVars {
    $envFile = Join-Path $BackupDir 'configs\user-env-vars.json'
    if (-not (Test-Path $envFile)) { return }

    Write-Info "Sanitizing environment variables..."

    $sensitiveKeys = @(
        'PASSWORD', 'SECRET', 'TOKEN', 'KEY', 'CREDENTIAL', 'PAT',
        'API_KEY', 'AUTH', 'PASS', 'PRIVATE', 'SIGNING_KEY', 'CERT'
    )

    try {
        $envVars = Get-Content $envFile -Raw | ConvertFrom-Json -ErrorAction Stop
        $sanitized = @{}

        foreach ($prop in $envVars.PSObject.Properties) {
            $isSecret = $false
            foreach ($keyword in $sensitiveKeys) {
                if ($prop.Name -match $keyword) { $isSecret = $true; break }
            }
            $sanitized[$prop.Name] = if ($isSecret) { "$Marker-ENV-VAR" } else { $prop.Value }
        }

        $sanitized | ConvertTo-Json -Depth 2 |
            Out-File $envFile -Encoding UTF8
        Write-Info "Environment variables sanitized."
    } catch {
        Write-Warn "Could not sanitize env vars: $_"
    }
}

# ---------------------------------------------------------------------------
# Redact IPs (optional)
# ---------------------------------------------------------------------------
function Sanitize-IPs {
    if (-not $RedactIPs) {
        Write-Info "IP sanitization disabled (use -RedactIPs to enable)."
        return
    }

    Write-Info "Sanitizing RFC 1918 IP addresses..."
    $ipPattern = '\b(10\.\d{1,3}\.\d{1,3}\.\d{1,3}|172\.(1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3})\b'

    Get-ChildItem -Path $BackupDir -Recurse -File | ForEach-Object {
        $ext = $_.Extension.ToLower()
        if ($ext -notin @('.exe','.dll','.bin','.zip')) {
            try {
                $content = Get-Content $_.FullName -Raw -Encoding UTF8 -ErrorAction Stop
                if ($content -match $ipPattern) {
                    $content = [regex]::Replace($content, $ipPattern, '[IP_REDACTED]')
                    Set-Content $_.FullName -Value $content -Encoding UTF8 -NoNewline
                }
            } catch { }
        }
    }
}

# ---------------------------------------------------------------------------
# Scan all files for credential leakage
# ---------------------------------------------------------------------------
function Invoke-SanitizeAll {
    Write-Info "Running pattern-based sanitization across all backup files..."

    Get-ChildItem -Path $BackupDir -Recurse -File | ForEach-Object {
        Invoke-SanitizeFile -FilePath $_.FullName
    }
}

# ---------------------------------------------------------------------------
# Write sanitization report
# ---------------------------------------------------------------------------
function Write-SanitizeReport {
    $report = @{
        node             = $NodeName
        timestamp        = $Timestamp
        total_redactions = $RedactionCount
        patterns_applied = $Patterns.Count
        ips_redacted     = $RedactIPs.IsPresent
        status           = 'complete'
    }

    $report | ConvertTo-Json -Depth 2 |
        Out-File (Join-Path $BackupDir 'sanitize-report.json') -Encoding UTF8

    Write-Info "Sanitization report written."
    Write-Info "Total redactions applied: $RedactionCount"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
Write-Info "=== Sanitization Starting: $NodeName ==="

if (-not (Test-Path $BackupDir)) {
    Write-SError "Backup directory not found: $BackupDir"
    Write-SError "Run LabBackup.ps1 first."
    exit 1
}

Remove-ExcludedFiles
Sanitize-EnvVars
Sanitize-IPs
Invoke-SanitizeAll
Write-SanitizeReport

Write-Info "=== Sanitization Complete: $RedactionCount redaction(s) applied ==="
