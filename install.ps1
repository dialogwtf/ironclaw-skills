<#
    Install agent-wallet-audit into the local IronClaw Reborn runtime.

    There is no CLI path for installing a custom skill -- `ironclaw skills` only lists,
    and `extension install` wants a registry package. The working route is the WebUI
    API, which needs the token at ~/.ironclaw/reborn/webui-token.

    Usage:
        powershell -ExecutionPolicy Bypass -File .\install.ps1
        powershell -ExecutionPolicy Bypass -File .\install.ps1 -Uninstall
#>

[CmdletBinding()]
param(
    [string]$IronClawHome = (Join-Path $env:USERPROFILE '.ironclaw'),
    [string]$BaseUrl      = 'http://127.0.0.1:3000',
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$skillName = 'agent-wallet-audit'
$srcRoot   = Join-Path $PSScriptRoot "skills\$skillName"
$tokenPath = Join-Path $IronClawHome 'reborn\webui-token'

if (-not (Test-Path $tokenPath)) {
    throw "WebUI token not found at $tokenPath. Is IronClaw Reborn installed and has it been started at least once?"
}
$token   = (Get-Content $tokenPath -Raw).Trim()
$headers = @{ Authorization = "Bearer $token" }

function Invoke-Api {
    param([string]$Method, [string]$Path, [hashtable]$Body)
    $args = @{ Method = $Method; Uri = "$BaseUrl$Path"; Headers = $headers; TimeoutSec = 30 }
    if ($Body) {
        # PowerShell 5.1 wraps some strings as objects; force plain values, and send
        # UTF-8 bytes so the runtime does not receive mojibake.
        $json = (New-Object psobject -Property $Body) | ConvertTo-Json -Depth 3
        $args['Body']        = [Text.Encoding]::UTF8.GetBytes($json)
        $args['ContentType'] = 'application/json; charset=utf-8'
    }
    Invoke-RestMethod @args
}

if ($Uninstall) {
    try {
        Invoke-Api -Method Delete -Path "/api/webchat/v2/skills/$skillName" | Out-Null
        Write-Host "Removed skill '$skillName' from the runtime." -ForegroundColor Green
    } catch {
        Write-Host "Could not remove skill (it may not be installed): $($_.Exception.Message)" -ForegroundColor Yellow
    }
    $dst = Join-Path $IronClawHome "skills\$skillName"
    if (Test-Path $dst) { Remove-Item $dst -Recurse -Force; Write-Host "Removed $dst" -ForegroundColor Green }
    return
}

# ---- 1. collector on disk --------------------------------------------------
#
# The skill drives the collector through builtin.shell by absolute path, so the script
# has to live where SKILL.md says it does.

$dstScripts = Join-Path $IronClawHome "skills\$skillName\scripts"
New-Item -ItemType Directory -Path $dstScripts -Force | Out-Null
Copy-Item (Join-Path $srcRoot 'scripts\audit.ps1') $dstScripts -Force
Write-Host "Collector installed to $dstScripts\audit.ps1" -ForegroundColor Cyan

# ---- 2. register the skill -------------------------------------------------

$content = [System.IO.File]::ReadAllText((Join-Path $srcRoot 'SKILL.md'))

# SKILL.md drives the collector by absolute path, and cross-skill/relative resolution
# is not available to a user-installed skill -- so the path has to be baked in. Rewrite
# the authoring machine's paths to this machine's before registering, otherwise the
# skill runs fine for its author and fails for everyone else.
$scriptPath = Join-Path $dstScripts 'audit.ps1'
$content = $content -replace [regex]::Escape('C:\Users\Zver\.ironclaw\skills\agent-wallet-audit\scripts\audit.ps1'), $scriptPath.Replace('$', '$$')
$content = $content -replace [regex]::Escape('C:\Users\Zver'), $env:USERPROFILE.Replace('$', '$$')

# On the authoring machine the rewritten path is identical, so only a leftover path on
# a *different* machine indicates a substitution that did not take.
if ($env:USERPROFILE -ne 'C:\Users\Zver' -and $content -match 'C:\\Users\\Zver') {
    Write-Warning "SKILL.md still references the authoring machine's paths; the skill may not run here."
}

# Re-installing an existing name returns HTTP 400, so update instead of failing.
$installed = @()
try { $installed = (Invoke-Api -Method Get -Path '/api/webchat/v2/skills').skills | ForEach-Object { $_.name } } catch {}

if ($installed -contains $skillName) {
    Invoke-Api -Method Put -Path "/api/webchat/v2/skills/$skillName" -Body @{ name = $skillName; content = $content } | Out-Null
    Write-Host "Skill '$skillName' updated." -ForegroundColor Green
} else {
    Invoke-Api -Method Post -Path '/api/webchat/v2/skills/install' -Body @{ name = $skillName; content = $content } | Out-Null
    Write-Host "Skill '$skillName' installed." -ForegroundColor Green
}

# ---- 3. verify -------------------------------------------------------------

$now = (Invoke-Api -Method Get -Path '/api/webchat/v2/skills').skills | Where-Object { $_.name -eq $skillName }
if (-not $now) { throw "Skill did not appear in the runtime's skill list." }

Write-Host ""
Write-Host ("  name        : {0}" -f $now.name)
Write-Host ("  version     : {0}" -f $now.version)
Write-Host ("  auto-activate: {0}" -f $now.auto_activate)
Write-Host ""
Write-Host "Invoke it in IronClaw chat with:" -ForegroundColor Cyan
Write-Host "  `$$skillName  audit <near-account>"
Write-Host ""
Write-Host "Or run the collector directly, no runtime needed:" -ForegroundColor Cyan
Write-Host "  .\skills\$skillName\scripts\audit.ps1 -Account <near-account>"
