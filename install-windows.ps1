#Requires -Version 7.0
<#
.SYNOPSIS
    Installs posh-codeWrapper for the current user, copied out of this
    coder-container checkout.

.DESCRIPTION
    Copies into the PowerShell 7 CurrentUser module path, so `coder` autoloads
    in every new session and nothing goes in $PROFILE:

        <Documents>\PowerShell\Modules\posh-codeWrapper\<version>\
            posh-codeWrapper.psd1, posh-codeWrapper.psm1, posh-codeWrapper.format.ps1xml
            .env.example
            .coder-install.json       where this copy came from

    Nothing is built: every container runs the prebuilt image
    CODER_IMAGE:CODER_IMAGE_TAG (default docker.io/iflip721/coder:latest),
    which the first `coder` pulls and `coder pull` updates. Everything else in
    the checkout - the other hosts' scripts, lint settings, docker-compose.yml -
    stays behind.

    Settings do NOT live in the module folder. Every run of this script
    replaces that folder wholesale, and Documents is where OneDrive redirects
    the CurrentUser module path, so API keys have no business there. The
    installed module reads %LOCALAPPDATA%\Coder\.env instead, beside
    state.json. This script seeds it from the checkout's .env (or .env.example)
    the first time, and never overwrites it after that.

    Re-running is the upgrade path. The new copy is staged beside the old one
    and swapped in only once it is complete, so a failed run leaves the
    previous install working. Other installed versions are removed: a stale
    higher version would win autoload and quietly shadow this one.

    Windows only for now. -Destination stages a copy anywhere, on any
    platform.

.PARAMETER Destination
    The modules folder to install into. Defaults to the PowerShell 7
    CurrentUser path, [Environment]::GetFolderPath('MyDocuments') +
    \PowerShell\Modules.

.EXAMPLE
    pwsh -File .\install-windows.ps1
    Install, or upgrade in place.

.EXAMPLE
    pwsh -File .\install-windows.ps1 -WhatIf
    Show what would be copied, replaced, removed and seeded, and stop there.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Destination
)

$ErrorActionPreference = 'Stop'

function Say  { param($m) Write-Host "  $m" -ForegroundColor DarkGray }
function Good { param($m) Write-Host "  $m" -ForegroundColor Green }
function Step { param($m) Write-Host "`n$m" -ForegroundColor Cyan }

$repo       = $PSScriptRoot
$moduleName = 'posh-codeWrapper'

# Everything an installed copy needs, as checkout path -> installed path. ONE
# list: the copy loop reads it and nothing else decides what ships.
$payload = @(
    @{ From = "windows/$moduleName/$moduleName.psd1"; To = "$moduleName.psd1" }
    @{ From = "windows/$moduleName/$moduleName.psm1"; To = "$moduleName.psm1" }
    @{ From = "windows/$moduleName/$moduleName.format.ps1xml"; To = "$moduleName.format.ps1xml" }
    @{ From = '.env.example'; To = '.env.example' }
)

# The module's $script:InstallMarker. It is how an installed copy knows it is
# one, and so reads the per-user .env rather than the checkout's.
$marker = '.coder-install.json'

function Copy-PayloadItem {
    param([string]$From, [string]$To)
    $null = New-Item -ItemType Directory -Force -Path (Split-Path $To -Parent)
    Copy-Item -LiteralPath $From -Destination $To
}

# ------------------------------------------------------------------ source --
Step 'source'
foreach ($p in $payload) {
    if (-not (Test-Path -LiteralPath (Join-Path $repo $p.From))) {
        throw "$($p.From) is missing from $repo. Run install-windows.ps1 from a complete checkout."
    }
}
$manifestPath = Join-Path $repo "windows/$moduleName/$moduleName.psd1"
$version = (Test-ModuleManifest -Path $manifestPath).Version.ToString()

$commit = $null
if (Get-Command git -CommandType Application -ErrorAction SilentlyContinue) {
    $sha = & git -C $repo rev-parse --short HEAD 2>$null
    if ($LASTEXITCODE -eq 0 -and $sha) {
        $commit = "$sha".Trim()
        # An install from uncommitted changes says so, or the provenance lies.
        $dirty = & git -C $repo status --porcelain 2>$null
        if ($LASTEXITCODE -eq 0 -and $dirty) { $commit += '+dirty' }
    }
}
Good "$moduleName $version from $repo$(if ($commit) { " @ $commit" })"

# ------------------------------------------------------------- destination --
if (-not $Destination) {
    if (-not $IsWindows) {
        throw 'install-windows.ps1 installs on Windows only for now. Pass -Destination to stage a copy somewhere else.'
    }
    $docs = [Environment]::GetFolderPath('MyDocuments')
    if (-not $docs) { throw 'Cannot resolve the Documents folder. Pass -Destination explicitly.' }
    $Destination = Join-Path $docs 'PowerShell\Modules'
}
# PowerShell's location, not the process's: GetFullPath would resolve a
# relative -Destination against wherever pwsh happened to start.
$Destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
$moduleRoot  = Join-Path $Destination $moduleName
$target      = Join-Path $moduleRoot $version

# ----------------------------------------------------------------- install --
Step 'install'
if (Test-Path -LiteralPath $moduleRoot) {
    # Leftovers from a run that died between staging and swapping.
    foreach ($d in Get-ChildItem -LiteralPath $moduleRoot -Directory -Force |
                   Where-Object { $_.Name -like '.staging-*' -or $_.Name -like '.old-*' }) {
        if ($PSCmdlet.ShouldProcess($d.FullName, 'Remove leftover from an interrupted install')) {
            Remove-Item -LiteralPath $d.FullName -Recurse -Force
        }
    }
}

if ($PSCmdlet.ShouldProcess($target, "Install $moduleName $version")) {
    $id      = [guid]::NewGuid().ToString('N')
    $staging = Join-Path $moduleRoot ".staging-$id"
    $old     = $null
    try {
        $null = New-Item -ItemType Directory -Force -Path $staging
        foreach ($p in $payload) {
            Copy-PayloadItem -From (Join-Path $repo $p.From) -To (Join-Path $staging $p.To)
        }
        [ordered]@{
            source      = $repo
            commit      = $commit
            version     = $version
            installedAt = (Get-Date).ToString('o')
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $staging $marker) -Encoding utf8

        # A ZIP download carries Mark-of-the-Web on every file, and under the
        # RemoteSigned policy that makes the module refuse to import.
        if ($IsWindows) { Get-ChildItem -LiteralPath $staging -Recurse -File | Unblock-File }

        $null = Test-ModuleManifest -Path (Join-Path $staging "$moduleName.psd1")

        # Swap, keeping the previous copy until the new one is in place: a
        # rename is what fails when something holds a file open, and failing
        # there costs nothing.
        $verb = 'installed'
        if (Test-Path -LiteralPath $target) {
            $old = Join-Path $moduleRoot ".old-$id"
            Move-Item -LiteralPath $target -Destination $old
            $verb = 'replaced'
        }
        try {
            Move-Item -LiteralPath $staging -Destination $target
        } catch {
            if ($old) { Move-Item -LiteralPath $old -Destination $target }
            throw
        }
        Good "$verb $target"
        if ($old) {
            # The new copy is already live, so a failure here is housekeeping,
            # not a failed install. The next run sweeps it up.
            try { Remove-Item -LiteralPath $old -Recurse -Force }
            catch { Write-Warning "could not remove the previous copy at $old : $($_.Exception.Message)" }
        }
    } catch {
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
        throw
    }
}

# Autoload takes the highest version it finds, so an older checkout installed
# over a newer one would otherwise never be the copy that runs.
if (Test-Path -LiteralPath $moduleRoot) {
    foreach ($d in Get-ChildItem -LiteralPath $moduleRoot -Directory) {
        $v = $null
        if ($d.Name -eq $version -or -not [version]::TryParse($d.Name, [ref]$v)) { continue }
        if (-not (Test-Path -LiteralPath (Join-Path $d.FullName "$moduleName.psd1"))) { continue }
        if ($PSCmdlet.ShouldProcess($d.FullName, 'Remove other installed version')) {
            Remove-Item -LiteralPath $d.FullName -Recurse -Force
            Say "removed version $($d.Name)"
        }
    }
    if (Test-Path -LiteralPath (Join-Path $moduleRoot "$moduleName.psd1")) {
        Write-Warning "an unversioned copy sits directly in $moduleRoot and may load instead of $version. Delete the loose files there."
    }
}

# -------------------------------------------------------------------- .env --
Step '.env'
# The same resolution as $script:StateDir in the module: a seed the module
# never reads is worse than none.
$homeDir  = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$localApp = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { Join-Path $homeDir '.local' }
$envFile  = Join-Path (Join-Path $localApp 'Coder') '.env'
$cloneEnv = Join-Path $repo '.env'

if (-not (Test-Path -LiteralPath $envFile)) {
    $seed = if (Test-Path -LiteralPath $cloneEnv) { $cloneEnv } else { Join-Path $repo '.env.example' }
    if ($PSCmdlet.ShouldProcess($envFile, "Seed from $seed")) {
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $envFile -Parent)
        Copy-Item -LiteralPath $seed -Destination $envFile
        Good "seeded $envFile from $(Split-Path $seed -Leaf)"
        if ($seed -ne $cloneEnv) {
            Say 'it is the example file: fill in your provider key before the agent will work'
        }
    }
} else {
    Good "$envFile already exists - left as it is"
    if ((Test-Path -LiteralPath $cloneEnv) -and
        (Get-FileHash -LiteralPath $cloneEnv).Hash -ne (Get-FileHash -LiteralPath $envFile).Hash) {
        # Never merged and never overwritten: either file may be the one that
        # is right. Saying so is the whole fix for "my .env edit did nothing".
        Write-Warning "$cloneEnv differs from $envFile, and the installed module reads the second one."
        Say 'To make the checkout copy the live one:'
        Say "    Copy-Item '$cloneEnv' '$envFile'"
    }
}

# ------------------------------------------------------------------ checks --
Step 'checks'
$clean = $true

$onPath = @($env:PSModulePath -split [IO.Path]::PathSeparator |
            Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\', '/') })
if ($onPath -notcontains $Destination.TrimEnd('\', '/')) {
    $clean = $false
    Write-Warning "$Destination is not on `$env:PSModulePath, so the module will not autoload."
    Say "Import it by path, or add that folder to PSModulePath. A powershell.config.json"
    Say 'with its own PSModulePath is the usual cause on a managed machine.'
}

# The old instructions put an Import-Module by path in $PROFILE. That path
# points into the old repository layout, and would fail on every new session.
$profiles = @()
if ($PROFILE) { $profiles = @($PROFILE.CurrentUserAllHosts, $PROFILE.CurrentUserCurrentHost) | Select-Object -Unique }
foreach ($p in $profiles) {
    if (-not $p -or -not (Test-Path -LiteralPath $p)) { continue }
    foreach ($hit in Select-String -LiteralPath $p -Pattern 'Import-Module\s+\S*posh-codeWrapper\.psd1') {
        $clean = $false
        Write-Warning "$($p):$($hit.LineNumber) imports the module by path: $($hit.Line.Trim())"
        Say 'The installed module autoloads, so that line can simply go.'
    }
}

if (Get-Module $moduleName) {
    $clean = $false
    Write-Warning 'this session already has the module loaded, so it is still running the old code. To load the new one:'
    Say "    Remove-Module $moduleName; Import-Module $moduleName"
}

if (-not (Get-Command docker -CommandType Application -ErrorAction SilentlyContinue)) {
    $clean = $false
    Write-Warning 'docker is not on PATH. Install Docker Desktop before running coder.'
}

if ($clean) { Good 'nothing to report' }

# -------------------------------------------------------------------- next --
if (-not $WhatIfPreference) {
    Step 'next'
    Write-Host @"
  In a NEW PowerShell 7 session - the module autoloads:

      notepad $envFile     # image, provider key and settings
      cd <your project>
      coder                # first run pulls the image; starts this folder's container and opens a shell
      coder pull           # later: fetch the newest image (alias: coder update)

  If the image repository is private, sign in once first: docker login
  Re-run install-windows.ps1 after updating this checkout. $envFile is never overwritten.
"@ -ForegroundColor Gray
}
