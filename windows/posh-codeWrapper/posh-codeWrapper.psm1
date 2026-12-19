Set-StrictMode -Version Latest

$script:HomeDir   = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$script:LocalApp  = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { Join-Path $script:HomeDir '.local' }
$script:Manifest  = Join-Path $PSScriptRoot 'posh-codeWrapper.psd1'
$script:StateDir  = Join-Path $script:LocalApp 'Coder'
$script:StateFile = Join-Path $script:StateDir 'state.json'
$script:KnownHosts= Join-Path $script:StateDir 'known_hosts'
$script:KeyPath   = Join-Path (Join-Path $script:HomeDir '.ssh') 'id_coder'
$script:AgentHome = Join-Path $script:HomeDir '.coder'
# Every container runs the prebuilt image CODER_IMAGE:CODER_IMAGE_TAG, which the
# image workflow in the coder repository publishes; Resolve-CoderImage reads the
# two settings. Nothing is built here: `coder pull` fetches a newer image, and a
# container moves onto it when it is recreated.
$script:ImageRepoDefault = 'docker.io/iflip721/coder'
$script:ImageTagDefault  = 'latest'
$script:PortBase  = 22000
$script:PortSpan  = 2000
# Disjoint from the SSH range, and offset by the same key hash.
$script:VisionPortBase = 24000
$script:VisionPortSpan = 2000
$script:HarnessPortBase = 26000
$script:HarnessPortSpan = 2000

function Resolve-CoderBinary {
    param([string[]]$Candidates, [string[]]$ProbeArgs)
    foreach ($c in $Candidates) {
        if (-not (Test-Path -LiteralPath $c)) { continue }
        try {
            $null = & $c @ProbeArgs 2>&1
            return $c
        } catch {
            continue   # blocked by policy, or not executable - try the next
        }
    }
    return $null
}

function Get-CoderSshCandidate {
    param([string]$Exe)
    $out = @()
    foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ($root) { $out += (Join-Path $root "Git\usr\bin\$Exe") }
    }
    if ($env:WINDIR) { $out += (Join-Path $env:WINDIR "System32\OpenSSH\$Exe") }
    # POSIX hosts, and Windows with ssh already on PATH.
    $onPath = (Get-Command ($Exe -replace '\.exe$','') -CommandType Application -ErrorAction SilentlyContinue |
               Select-Object -First 1).Source
    if ($onPath) { $out += $onPath }
    return $out
}

$script:SshExe    = Resolve-CoderBinary -ProbeArgs @('-V') -Candidates (Get-CoderSshCandidate 'ssh.exe')
$script:KeygenExe = Resolve-CoderBinary -ProbeArgs @('-A') -Candidates (Get-CoderSshCandidate 'ssh-keygen.exe')

function Assert-CoderSsh {
    if ($script:SshExe -and $script:KeygenExe) { return }
    throw @"
No usable ssh.exe found.

On this machine C:\Windows\System32\OpenSSH\ssh.exe is blocked by group policy,
so Coder depends on the OpenSSH that ships with Git for Windows:
    $($env:ProgramFiles)\Git\usr\bin\ssh.exe

Install Git for Windows, or ask your administrator to allow an ssh client.
This is a hard dependency: the entire Power Platform sign-in flow relies on
`ssh -L` port forwarding.
"@
}

# ------------------------------------------------------------------- state --
function Get-CoderState {
    if (-not (Test-Path $script:StateDir)) { New-Item -ItemType Directory -Force $script:StateDir | Out-Null }
    if (Test-Path $script:StateFile) {
        try { return Get-Content $script:StateFile -Raw | ConvertFrom-Json } catch { }
    }
    [pscustomobject]@{ version = 1; projects = [pscustomobject]@{} }
}

function Save-CoderState {
    param($State)
    if (-not (Test-Path $script:StateDir)) { New-Item -ItemType Directory -Force $script:StateDir | Out-Null }
    $State | ConvertTo-Json -Depth 8 | Set-Content $script:StateFile -Encoding UTF8
}

# ----------------------------------------------------------- configuration --
# The host-side environment layer. The coder repository's AGENTS.md documents three layers INSIDE the
# image; this is the one outside it, and it is the only thing that decides what
# a container is BORN with.
#
# docker-compose reads .env by itself. `coder start` is a plain `docker run`, so
# it has to do the same reading - otherwise the two entry points disagree about
# configuration, and a .env edit reaches one of them and silently not the other.
#
# Test-CoderInstalledRoot is defined further down. PowerShell binds function
# calls at invocation, so the forward reference is fine; the section sits here
# because configuration is read before anything else uses it.

# Every variable a container may be created with. ONE list, because
# New-CoderContainer passes it and Compare-CoderEnvDrift compares it, and two
# copies would diverge the first time somebody adds a provider.
$script:PassThroughVars = @(
    'CODER_POSH_THEME',
    # The endpoints as parallel comma lists - a fixed set of names however
    # many endpoints there are. _KEYS puts the keys under SecretVarPattern.
    'CODER_LLM_NAMES','CODER_LLM_URLS','CODER_LLM_KEYS','CODER_LLM_MODEL',
    'HTTP_PROXY','HTTPS_PROXY','NO_PROXY','NODE_EXTRA_CA_CERTS',
    # Matches $script:SecretVarPattern below, so the value is never echoed -
    # the staleness diff in `coder start` reports it as a name only.
    'GIT_PERSONAL_ACCESS_TOKEN',
    # Copilot CLI reads COPILOT_GITHUB_TOKEN, then GH_TOKEN, then GITHUB_TOKEN.
    # The specific name is deliberate: the other two are conventional names that
    # gh, act and CI tooling also read, and this container mounts the user's
    # project, where a script may already export one for something else. The
    # Copilot-specific name cannot collide and has the highest precedence.
    # _TOKEN also puts it under SecretVarPattern. COPILOT_MODEL is the
    # counterpart of CODER_LLM_MODEL and is not a secret.
    # See docs/tool-copilot.md in the coder repository.
    'COPILOT_GITHUB_TOKEN','COPILOT_MODEL',
    # Antigravity's headless/API-key path: GEMINI_API_KEY is what lets `agy`
    # run without an interactive sign-in, and GOOGLE_GEMINI_BASE_URL points it
    # at a gateway instead of the public endpoint - a base URL, like the
    # CODER_LLM_URLS entries above. _KEY puts the first under SecretVarPattern, so the
    # staleness diff in `coder start` reports it as a name only.
    # See docs/tool-antigravity.md in the coder repository.
    'GEMINI_API_KEY','GOOGLE_GEMINI_BASE_URL',
    # Vision's demo switch: `unrecognized` opens the Initiate page on the seeded sources.
    'VISION_DEMO_WORKSPACE'
)

# Matched against the NAME. Values behind these are never echoed, not even in a
# diagnostic the user asked for.
$script:SecretVarPattern = '(_KEYS?|_SECRET|_TOKEN|_PASSWORD)$'

# The named volumes every container mounts, and where. ONE list again, for the
# same reason as $script:PassThroughVars: New-CoderContainer mounts them and
# Remove-Coder deletes them, and two copies would mean a nuke that misses a
# volume added a year later - the one case where the leftover is a stale
# credential store.
#
# docker-compose.yml declares the same five. It has to: Compose reads no
# PowerShell.
$script:SharedVolumes = [ordered]@{
    'coder-config'  = '/home/coder/.config'
    # One mount covers pac auth profiles AND the gnome-keyring token cache.
    # Persisting only the profiles leaves credentials that cannot authenticate.
    'coder-secrets' = '/home/coder/.local/share'
    'coder-npm'     = '/home/coder/.npm'
    'coder-nuget'   = '/home/coder/.nuget'
    'coder-sshkeys' = '/etc/ssh/keys'
}

# Each agent CLI's own config dir, bind-mounted from a folder under
# $script:AgentHome, as '<level>:<path>'. The level is the lowest agent
# harness level (the image's coder.harness label) that mounts the entry.
# linux/bin/coder and macos/bin/coder keep the same list as AGENT_MOUNTS.
# cdh is deliberately absent: its .credentials.yaml must be mode 600, and a
# Docker Desktop bind mount reports 755 whatever chmod says, so cdh web refuses
# every browser login. It stays in coder-config, which nukecoder keeps unless
# given -RemoveConfig.
$script:AgentMounts = [ordered]@{
    'cdx' = '1:/home/coder/.codex'
    'agents' = '1:/home/coder/.agents'
    'cop' = '2:/home/coder/.copilot'
    'agy' = '3:/home/coder/.gemini'
    'cld' = '4:/home/coder/.claude'
}

# Vision's data dir, in the AgentMounts spelling: <folder under $script:AgentHome>:path. Not an
# AgentMounts entry, which carries a harness level; every container gets this one. The host
# side is <folder>/<container name>, one folder per project, and docker-compose.yml mounts
# <folder>/<its container name>. linux/bin/coder and macos/bin/coder keep the same value as VISION_MOUNT.
$script:VisionMount = 'vision:/data/vision'

function ConvertFrom-CoderDotEnv {
    <#
    .SYNOPSIS
        Parses .env lines into a hashtable, the way docker-compose does.
    .DESCRIPTION
        Deliberately PURE, over an array of lines rather than a path: every
        interesting case here is string handling, and leaving the file I/O to
        the caller is what makes those cases testable without a temp directory.

        Compose-compatible for everything .env.example uses - comments, blank
        lines, an optional `export ` prefix, matched surrounding quotes, and a
        trailing ` #` comment on an UNQUOTED value. Last assignment wins.

        Two documented divergences, both YAGNI rather than oversight:
          - no ${VAR} interpolation. Nothing in .env.example uses it, and a
            half-implemented expansion is worse than an absent one.
          - no multi-line values. Same reason.
        Add either only together with a test that pins its behaviour.
    #>
    param([string[]]$Line)

    $out = @{}
    foreach ($raw in $Line) {
        if ($null -eq $raw) { continue }
        $t = $raw.Trim()
        if (-not $t -or $t.StartsWith('#')) { continue }
        if ($t -match '^export\s+(.*)$') { $t = $Matches[1].Trim() }

        # -lt 1 rather than -lt 0: index 0 means a line starting with '=',
        # which has no name and is not an assignment.
        $eq = $t.IndexOf('=')
        if ($eq -lt 1) { continue }

        $name = $t.Substring(0, $eq).Trim()
        if ($name -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { continue }

        $val = $t.Substring($eq + 1).Trim()
        if ($val.Length -ge 2 -and
            (($val.StartsWith('"') -and $val.EndsWith('"')) -or
             ($val.StartsWith("'") -and $val.EndsWith("'")))) {
            $val = $val.Substring(1, $val.Length - 2)
        } else {
            # An unquoted ' #' opens a comment, as in compose. A value that
            # genuinely contains a hash is spelled with quotes.
            $hash = $val.IndexOf(' #')
            if ($hash -ge 0) { $val = $val.Substring(0, $hash).TrimEnd() }
        }
        $out[$name] = $val
    }
    $out
}

function Get-CoderDotEnvPath {
    <#
    .SYNOPSIS
        Names the .env file a new container's settings come from.
    .DESCRIPTION
        In order:

          - $env:CODER_ENV_FILE, outright.
          - a coder-container CHECKOUT keeps its .env at its root, two folders
            above this module (windows/posh-codeWrapper/), beside .env.example.
            That is also the file docker-compose reads.
          - an INSTALLED copy has no .env of its own. install-windows.ps1
            replaces the module folder wholesale on every run, and Documents is
            where OneDrive redirects PowerShell's CurrentUser module path, so a
            file holding API keys does not belong there. The installed copy's
            .env is therefore the per-user one beside state.json, and
            install-windows.ps1 seeds it once and never overwrites it.
          - anything else (a module copied somewhere on its own) falls back to
            that same per-user file.

        Explicitly NOT the project folder's .env. `coder` runs in any folder on
        the machine, and a Node or Vite project keeps its own .env there -
        reading that one would quietly push an application's secrets into the
        container under names that happen to collide.
    #>
    param()

    if ($env:CODER_ENV_FILE) { return $env:CODER_ENV_FILE }
    $checkout = Join-Path (Join-Path $PSScriptRoot '..') '..'
    if (-not (Test-CoderInstalledRoot $PSScriptRoot) -and
        (Test-Path -LiteralPath (Join-Path $checkout '.env.example'))) {
        return (Join-Path (Resolve-Path -LiteralPath $checkout).ProviderPath '.env')
    }
    Join-Path $script:StateDir '.env'
}

function Get-CoderDotEnv {
    <#
    .SYNOPSIS
        Reads the .env Get-CoderDotEnvPath names, or returns an empty table.
    .DESCRIPTION
        A missing file and an unreadable file both mean "no settings", never an
        error: a module with no .env anywhere must still be able to start a
        container from the session environment alone.
    #>
    param()

    $file = Get-CoderDotEnvPath
    if (-not (Test-Path -LiteralPath $file)) { return @{} }
    try {
        return ConvertFrom-CoderDotEnv -Line (Get-Content -LiteralPath $file -ErrorAction Stop)
    } catch {
        Write-Warning "could not read $file : $($_.Exception.Message)"
        return @{}
    }
}

function Get-CoderContainerEnv {
    <#
    .SYNOPSIS
        Resolves every pass-through variable to the value a NEW container gets.
    .DESCRIPTION
        The .env WINS over the session environment. That is a
        deliberate divergence from docker-compose, which resolves `${VAR:-}`
        the other way round, and it is the one thing the two entry points do
        not agree about.

        MEASURED, and the reason it is this way round: a host session still
        holding CODER_POSH_THEME=powerline silently beat a .env that said
        `powerline`, across a new image AND a freshly created container,
        and nothing anywhere reported it. Show-CoderEnvDrift could not - it
        compares an existing container against THIS function's output, so the
        override was already the "wanted" value and there was no drift to
        report, and Invoke-Coder skips it entirely for a container that was
        just created. The stale variable is invisible from both ends, and the
        only symptom is a setting that refuses to take however many times you
        delete the container. The file you can read and edit therefore beats
        the variable you cannot see.

        The cost, accepted knowingly: `$env:CODER_POSH_THEME = 'tokyo';
        coder start` no longer overrides a .env that names a theme. Edit .env,
        or comment the line out. A session variable still decides everything
        .env does not set, which is the whole story on a machine with no .env
        at all - Get-CoderDotEnv returns an empty table there rather than
        failing.

        `docker compose up` still prefers the shell environment: Compose's
        substitution engine is not ours to change. README.md documents that
        divergence rather than pretending the two are identical.

        Absent means ABSENT. A variable nobody set is left out of the result
        rather than passed as an empty string, because `docker run -e X=` sets X
        to the empty string IN the container and masks the image's own ENV. That
        distinction is load-bearing for the prompt: an empty CODER_POSH_THEME is
        what every user who never set it sends, and coder-posh-theme reads it as
        "use the default" precisely so that it cannot turn the prompt off.
    #>
    param($DotEnv)

    if ($null -eq $DotEnv) { $DotEnv = Get-CoderDotEnv }

    $out = [ordered]@{}
    foreach ($name in $script:PassThroughVars) {
        # .env first, session environment as the fallback. An EMPTY .env entry
        # (`PA_CLI_USE_SP_AUTH=`) is not a value and falls through to the
        # session, which is the same "empty means unset" rule the final `if`
        # applies - .env.example ships several of those blank on purpose.
        $val = if ($DotEnv.Contains($name)) { $DotEnv[$name] } else { $null }
        if (-not $val) { $val = [Environment]::GetEnvironmentVariable($name) }
        if ($val) { $out[$name] = $val }
    }
    $out
}

function Get-CoderSetting {
    # One setting with Get-CoderContainerEnv's precedence: the .env, then the
    # session, then the default given. An empty value falls through.
    param($DotEnv, [string]$Name, [string]$Default)

    $v = if ($DotEnv -and $DotEnv.Contains($Name)) { $DotEnv[$Name] } else { $null }
    if (-not $v) { $v = [Environment]::GetEnvironmentVariable($Name) }
    if (-not $v) { $v = $Default }
    $v
}

function Resolve-CoderImage {
    <#
    .SYNOPSIS
        The image every new container runs: CODER_IMAGE:CODER_IMAGE_TAG.
    .DESCRIPTION
        CODER_IMAGE is the repository and CODER_IMAGE_TAG the tag, each with
        Get-CoderContainerEnv's precedence (the .env, then the session, then
        $script:ImageRepoDefault and $script:ImageTagDefault). A CODER_IMAGE
        that already carries a tag in its last path segment, or a digest, is
        taken whole - the colon in a registry's host:port is not a tag.
    #>
    param($DotEnv)

    if ($null -eq $DotEnv) { $DotEnv = Get-CoderDotEnv }
    $repo = Get-CoderSetting -DotEnv $DotEnv -Name 'CODER_IMAGE' -Default $script:ImageRepoDefault
    $tag  = Get-CoderSetting -DotEnv $DotEnv -Name 'CODER_IMAGE_TAG' -Default $script:ImageTagDefault
    if ($repo -like '*@sha256:*') { return $repo }
    if (($repo -split '/')[-1].Contains(':')) { return $repo }
    "${repo}:$tag"
}

function ConvertTo-CoderImageRepository {
    # The repository part of an image reference, the way `docker image ls`
    # prints it: no tag or digest, and no docker.io/ (or docker.io/library/)
    # prefix. Pure.
    param([string]$Reference)

    $r = $Reference
    $at = $r.LastIndexOf('@')
    if ($at -ge 0) { $r = $r.Substring(0, $at) }
    $slash = $r.LastIndexOf('/')
    $colon = $r.LastIndexOf(':')
    if ($colon -gt $slash) { $r = $r.Substring(0, $colon) }
    if ($r.StartsWith('docker.io/')) { $r = $r.Substring('docker.io/'.Length) }
    if ($r.StartsWith('library/'))   { $r = $r.Substring('library/'.Length) }
    $r
}

function Get-CoderAgentHarness {
    <#
    .SYNOPSIS
        The agent harness level the image was built with, from its coder.harness
        label: 4 (every agent CLI) when the label is missing or not 1-4.
    .DESCRIPTION
        It decides which agent config folders New-CoderContainer mounts. The
        labels come back as JSON because an embedded double quote in a
        --format template does not survive Windows PowerShell's native argument
        passing.
    #>
    param([string]$Image)

    $json = docker image inspect --format '{{json .Config.Labels}}' $Image 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $json) { return 4 }
    try { $labels = "$json" | ConvertFrom-Json } catch { return 4 }
    $label = if ($labels) { $labels.PSObject.Properties['coder.harness'] } else { $null }
    if ($label -and "$($label.Value)" -match '^[1-4]$') { return [int]"$($label.Value)" }
    4
}

function Get-CoderHealthTimeout {
    <#
    .SYNOPSIS
        The seconds Wait-CoderHealthy gives a container, or 0 for no wait.
    .DESCRIPTION
        The same precedence as Get-CoderContainerEnv: the .env, then the
        session, then the default. 300 rather than the old 60 because a first
        boot is dominated by work the entrypoint does before sshd binds, and it
        is a ceiling, not a delay - a container that comes up in 4s is waited
        for 4s. Anything but whole seconds throws.
    #>
    param($DotEnv)

    if ($null -eq $DotEnv) { $DotEnv = Get-CoderDotEnv }
    $v = if ($DotEnv.Contains('CODER_HEALTH_TIMEOUT')) { $DotEnv['CODER_HEALTH_TIMEOUT'] } else { $null }
    if (-not $v) { $v = [Environment]::GetEnvironmentVariable('CODER_HEALTH_TIMEOUT') }
    if (-not $v) { return 300 }
    if ("$v" -notmatch '^\d+$') { throw "CODER_HEALTH_TIMEOUT must be whole seconds, 0 to skip the wait (got '$v')" }
    [int]"$v"
}

function Get-CoderAgentMount {
    <#
    .SYNOPSIS
        The host:container bind mounts for an agent harness level.
    #>
    param([int]$Level, [string]$AgentHome = $script:AgentHome)

    foreach ($m in $script:AgentMounts.GetEnumerator()) {
        $mountLevel, $container = $m.Value -split ':', 2
        if ([int]$mountLevel -gt $Level) { continue }
        [pscustomobject]@{ Host = (Join-Path $AgentHome $m.Key); Container = $container }
    }
}

function Get-CoderVisionMount {
    <#
    .SYNOPSIS
        The host:container bind mount of one project's Vision data.
    #>
    param($Key, [string]$AgentHome = $script:AgentHome)

    $folder, $container = $script:VisionMount -split ':', 2
    [pscustomobject]@{ Host = (Join-Path (Join-Path $AgentHome $folder) $Key.Name); Container = $container }
}

# The names the CODER_LLM_* settings replaced; a .env that still sets one is
# told so rather than silently ignored.
$script:RetiredProviderVars = @(
    'CODER_PROVIDER','GENAI_BASE_URL','GENAI_API_KEY',
    'OPENAI_API_KEY','AZURE_OPENAI_API_KEY','AZURE_OPENAI_BASE_URL','OLLAMA_BASE_URL',
    'OPENCODE_MODEL'
)

function Split-CoderList {
    # Empty fields are kept, so "a,,b" is three slots: positions are what pair
    # CODER_LLM_NAMES with its URL and key.
    param([string]$Value)
    if (-not $Value) { return ,@() }
    ,@($Value -split ',' | ForEach-Object { $_.Trim() })
}

function Get-CoderProviderGap {
    <#
    .SYNOPSIS
        Names the ways the CODER_LLM_* lists do not line up.
    .DESCRIPTION
        Mirrors the checks the boot-time renderers make, where a bad slot
        is skipped and the endpoint simply never appears. Pure. Returns $null when the lists are consistent, otherwise
        an object whose Problems holds one message per issue.
    #>
    param($ContainerEnv)

    if ($null -eq $ContainerEnv) { return $null }
    $names = Split-CoderList $ContainerEnv['CODER_LLM_NAMES']
    $urls  = Split-CoderList $ContainerEnv['CODER_LLM_URLS']
    $keys  = Split-CoderList $ContainerEnv['CODER_LLM_KEYS']
    $problems = [System.Collections.Generic.List[string]]::new()

    if ($names.Count -eq 0) {
        $problems.Add('CODER_LLM_NAMES is empty - there is no model provider')
        return [pscustomobject]@{ Problems = $problems.ToArray() }
    }
    if ($names.Count -ne $urls.Count) {
        $problems.Add("CODER_LLM_NAMES has $($names.Count) entries but CODER_LLM_URLS has $($urls.Count)")
    }
    if ($keys.Count -gt $names.Count) {
        $problems.Add("CODER_LLM_KEYS has $($keys.Count) entries but CODER_LLM_NAMES has $($names.Count)")
    }
    $seen = @{}
    for ($i = 0; $i -lt $names.Count; $i++) {
        $n = $names[$i]
        $u = if ($i -lt $urls.Count) { $urls[$i] } else { '' }
        if ($n -cnotmatch '^[a-z0-9][a-z0-9_-]*$') {
            $problems.Add("slot $($i + 1): '$n' is not a valid provider name (lowercase letters, digits, - and _)")
            continue
        }
        if ($seen.ContainsKey($n)) { $problems.Add("slot $($i + 1): '$n' is listed twice"); continue }
        $seen[$n] = $true
        if ($u -and $u -notmatch '^https?://\S+$') {
            $problems.Add("slot $($i + 1) ($n): '$u' is not an http(s):// URL")
        }
    }
    if ($problems.Count -eq 0) { return $null }
    [pscustomobject]@{ Problems = $problems.ToArray() }
}

# Settings that only ever applied to a local image build; the published image
# fixes them. A .env that still sets one is told so.
$script:BuildOnlyVars = @('CODER_AGENT_HARNESS','CODER_HARNESS','WITH_BROWSER','CODER_UID','CODER_GID')

function Get-CoderRetiredVars {
    # .env only: a shell that exports OPENAI_API_KEY for some other tool is not
    # a stale coder setting. -Name checks another list, $script:BuildOnlyVars.
    param($DotEnv, [string[]]$Name = $script:RetiredProviderVars)
    if ($null -eq $DotEnv) { return @() }
    @($Name | Where-Object { $DotEnv.Contains($_) -and $DotEnv[$_] })
}

function Show-CoderProviderGap {
    <#
    .SYNOPSIS
        Says so, at the one moment it can still be acted on cheaply.
    .DESCRIPTION
        Called only when a container is about to be CREATED. A container keeps
        the environment it was born with, so this is the last point before the
        fix costs a `coder clean`.
    #>
    param($ContainerEnv, $DotEnv, [string]$Image)

    $retired = Get-CoderRetiredVars -DotEnv $DotEnv
    if ($retired) {
        Write-Warning ("{0} still sets {1}, which no longer do anything" -f (Get-CoderDotEnvPath), ($retired -join ', '))
        Write-Host '  Providers are now CODER_LLM_NAMES / CODER_LLM_URLS / CODER_LLM_KEYS and CODER_LLM_MODEL - see .env.example.' -ForegroundColor Yellow
    }
    $buildOnly = Get-CoderRetiredVars -DotEnv $DotEnv -Name $script:BuildOnlyVars
    if ($buildOnly) {
        Write-Host ("  {0} sets {1}: build settings, ignored - {2} was built with its own." -f (Get-CoderDotEnvPath), ($buildOnly -join ', '), $Image) -ForegroundColor DarkGray
    }

    $gap = Get-CoderProviderGap -ContainerEnv $ContainerEnv
    if (-not $gap) { return }

    foreach ($p in $gap.Problems) { Write-Warning $p }
    Write-Host '  The container will start, but the agents will be missing those endpoints.' -ForegroundColor Yellow
    Write-Host "  Fix them in $(Get-CoderDotEnvPath), then: coder clean; coder start" -ForegroundColor DarkGray
}

function Compare-CoderEnvDrift {
    <#
    .SYNOPSIS
        Names the pass-through variables an existing container would be created
        with differently today.
    .DESCRIPTION
        Pure, and takes both environments as plain "NAME=value" arrays so the
        two `docker inspect` calls stay in the caller.

        The image environment is not decoration. `docker run` without -e leaves
        the image's own ENV in force, so "the user deleted the line from .env"
        means a fresh container gets the IMAGE default, not nothing. Comparing
        only against what we would pass reports that case as no change - which
        is the same shape as the bug this whole thing exists to fix, one level
        up.
    #>
    param([string[]]$ContainerEnv, [string[]]$ImageEnv, $Wanted)

    $toMap = {
        param($pairs)
        $h = @{}
        foreach ($p in $pairs) {
            if ($null -eq $p) { continue }
            $i = $p.IndexOf('=')
            if ($i -lt 1) { continue }
            $h[$p.Substring(0, $i)] = $p.Substring($i + 1)
        }
        $h
    }
    $have  = & $toMap $ContainerEnv
    $image = & $toMap $ImageEnv

    foreach ($name in $script:PassThroughVars) {
        $now = $null
        if ($null -ne $Wanted -and $Wanted.Contains($name)) { $now = $Wanted[$name] }
        elseif ($image.ContainsKey($name))                  { $now = $image[$name] }

        $was = if ($have.ContainsKey($name)) { $have[$name] } else { $null }
        if ($now -eq $was) { continue }

        # Absent is reported before secret: "(set) -> (changed)" for a variable
        # the container never had would be a lie, and the whole point of the
        # warning is telling someone what is actually different.
        $secret = $name -match $script:SecretVarPattern
        [pscustomobject]@{
            Name = $name
            From = if ($null -eq $was) { '(unset)' } elseif ($secret) { '(set)' } else { $was }
            To   = if ($null -eq $now) { '(unset)' } elseif (-not $secret) { $now }
                   elseif ($null -eq $was) { '(set)' } else { '(changed)' }
        }
    }
}

function Show-CoderEnvDrift {
    <#
    .SYNOPSIS
        Warns when an existing container holds settings .env no longer agrees with.
    .DESCRIPTION
        A container's environment is fixed at creation. `docker start` and
        `docker restart` both re-run the entrypoint with the ORIGINAL values, and
        so does pulling a newer image, so editing .env changes nothing until the
        container is recreated. That is a genuinely confusing failure: every
        obvious move looks like it should have worked, and none of them say why.

        Diagnosis only. Recreating means `coder clean`, which takes a
        session in flight down with it - not a trade to make on someone's behalf
        as a side effect of `coder start`.
    #>
    param([string]$Name, $DotEnv, [string]$Image)

    $cEnv = docker inspect --format '{{json .Config.Env}}' $Name 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $cEnv) { return }
    $iEnv = docker image inspect --format '{{json .Config.Env}}' $Image 2>$null
    if ($LASTEXITCODE -ne 0) { $iEnv = $null }

    try {
        $container = @($cEnv | ConvertFrom-Json)
        $image     = if ($iEnv) { @($iEnv | ConvertFrom-Json) } else { @() }
    } catch {
        return   # an inspect format we do not understand is not worth a warning
    }

    $drift = @(Compare-CoderEnvDrift -ContainerEnv $container -ImageEnv $image `
                                     -Wanted (Get-CoderContainerEnv -DotEnv $DotEnv))
    if (-not $drift) { return }

    Write-Warning "$Name was created with settings that no longer match $(Get-CoderDotEnvPath):"
    foreach ($d in $drift) {
        Write-Host ("    {0}: {1} -> {2}" -f $d.Name, $d.From, $d.To) -ForegroundColor Yellow
    }
    Write-Host '  A container keeps the environment it was created with. To apply these:' -ForegroundColor DarkGray
    Write-Host '    coder clean; coder start' -ForegroundColor DarkGray
}

function Show-CoderImageDrift {
    <#
    .SYNOPSIS
        Says so when an existing container runs a different image than the
        local one $Image names.
    .DESCRIPTION
        The image a container runs is fixed when it is created; a later
        `coder pull` changes what the image reference points at, not the
        container. Silent when either side cannot be inspected.
    #>
    param([string]$Name, [string]$Image)

    $have = docker inspect --format '{{.Image}}' $Name 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $have) { return }
    $want = docker image inspect --format '{{.Id}}' $Image 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $want) { return }
    if ("$have".Trim() -eq "$want".Trim()) { return }

    Write-Host "$Name was created from a different image than the local $Image (coder pull, or CODER_IMAGE/CODER_IMAGE_TAG, changed it)." -ForegroundColor Yellow
    Write-Host '  To move it, and every other container, onto the new image (shared volumes and Vision data stay): coder upgrade' -ForegroundColor DarkGray
}

# ---------------------------------------------------------------- identity --
function Get-CoderKey {
    <#
    .SYNOPSIS
        Derives the stable container identity for a project folder.
    .DESCRIPTION
        Returns the container name, mount point, hash and base port for a path.
        The hash is SHA256 of the lowercased full path, truncated to 8 hex
        characters; the name is that hash plus a Docker-safe form of the leaf
        folder name. Pure - it touches no state and starts nothing.
    .PARAMETER Path
        Project folder. Defaults to the current directory.
    .EXAMPLE
        Get-CoderKey -Path C:\src\myapp
    #>
    <#  Derives container name, mount point and base port from a folder path.
        The 8-hex path hash is the collision answer: two folders both named
        'app' under different parents get distinct names.  #>
    [CmdletBinding()]
    param([ValidateNotNullOrEmpty()][string]$Path = $PWD.Path)

    $resolved = Resolve-Path -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $resolved) { throw "Project folder not found: $Path" }
    if (-not (Test-Path -LiteralPath $resolved.ProviderPath -PathType Container)) {
        throw "Not a folder: $($resolved.ProviderPath)"
    }
    $full = $resolved.ProviderPath.TrimEnd('\','/')
    $sha  = [System.Security.Cryptography.SHA256]::HashData(
                [Text.Encoding]::UTF8.GetBytes($full.ToLowerInvariant()))
    $h8   = ([System.BitConverter]::ToString($sha) -replace '-','').Substring(0,8).ToLowerInvariant()

    # Docker requires [a-zA-Z0-9][a-zA-Z0-9_.-]*
    $safe = (Split-Path $full -Leaf) -replace '[^a-zA-Z0-9_.-]','-'
    $safe = $safe.Trim('-','.').ToLowerInvariant()
    if ($safe.Length -gt 32) { $safe = $safe.Substring(0,32) }
    if ([string]::IsNullOrWhiteSpace($safe)) { $safe = 'root' }
    if ($safe -notmatch '^[a-z0-9]') { $safe = "p$safe" }

    [pscustomobject]@{
        Path     = $full
        Hash     = $h8
        Safe     = $safe
        Name     = "coder-$safe-$h8"
        Mount    = "/work/$safe"
        BasePort = $script:PortBase + [int]([Convert]::ToUInt32($h8,16) % $script:PortSpan)
        VisionBasePort = $script:VisionPortBase + [int]([Convert]::ToUInt32($h8,16) % $script:VisionPortSpan)
        HarnessBasePort = $script:HarnessPortBase + [int]([Convert]::ToUInt32($h8,16) % $script:HarnessPortSpan)
    }
}

function Set-CoderStateRecord {
    param($State, $Key, [int]$Port, $VisionPort, $HarnessPort)
    $State.projects | Add-Member -NotePropertyName $Key.Hash -NotePropertyValue ([pscustomobject]@{
        path = $Key.Path; name = $Key.Name; mount = $Key.Mount
        sshPort = $Port; visionPort = $VisionPort; harnessPort = $HarnessPort; updated = (Get-Date).ToString('o')
    }) -Force
    Save-CoderState $State
}

function Test-CoderPortFree {
    param([int]$Port)
    try {
        $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
        $l.Start(); $l.Stop(); return $true
    } catch { return $false }
}

# A record's port by field name. Under StrictMode a missing property throws,
# and a record saved before visionPort existed has none.
function Get-CoderRecordPort {
    param($Record, [string]$Field)
    if ($Record -and $Record.PSObject.Properties[$Field] -and $Record.$Field) { [int]$Record.$Field }
}

function Resolve-CoderPort {
    param($Key, $State, [ValidateSet('ssh','vision','harness')][string]$Kind = 'ssh')
    $field, $base, $span, $start = switch ($Kind) {
        'vision'  { 'visionPort', $script:VisionPortBase, $script:VisionPortSpan, $Key.VisionBasePort }
        'harness' { 'harnessPort', $script:HarnessPortBase, $script:HarnessPortSpan, $Key.HarnessBasePort }
        default   { 'sshPort', $script:PortBase, $script:PortSpan, $Key.BasePort }
    }
    $rec = $State.projects.PSObject.Properties | Where-Object Name -eq $Key.Hash
    $p = if ($rec) { Get-CoderRecordPort $rec.Value $field }
    if ($p) {
        # Reuse if free, or if our own container already holds it.
        if ((Test-CoderPortFree $p) -or (Get-CoderStatus $Key.Name) -eq 'running') { return $p }
    }
    # projects can be an empty object on first run, where .Properties.Value
    # does not exist - hence the explicit enumeration and null filter.
    $taken = @()
    foreach ($prop in $State.projects.PSObject.Properties) {
        $t = Get-CoderRecordPort $prop.Value $field
        if ($t) { $taken += $t }
    }
    for ($i = 0; $i -lt $span; $i++) {
        $p = $base + ((($start - $base) + $i) % $span)
        if ($taken -notcontains $p -and (Test-CoderPortFree $p)) { return $p }
    }
    throw "No free port in $base-$($base + $span - 1)"
}

# The Vision port a container was created with. A publish is fixed at
# creation, so the label outlives a lost or pre-Vision state record. JSON for
# the reason Get-CoderAgentHarness gives.
function Get-CoderVisionLabel {
    param([string]$Name)
    $json = docker inspect --format '{{json .Config.Labels}}' $Name 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $json) { return $null }
    $labels = "$json" | ConvertFrom-Json
    $label  = if ($labels) { $labels.PSObject.Properties['coder.vision.port'] } else { $null }
    if ($label -and "$($label.Value)" -match '^\d+$') { [int]$label.Value }
}

# The state record's visionPort, else the container's label; nothing for a
# container created before Vision was published.
function Get-CoderVisionPort {
    param($Key, $State)
    $rec = $State.projects.PSObject.Properties | Where-Object Name -eq $Key.Hash
    $p = if ($rec) { Get-CoderRecordPort $rec.Value 'visionPort' }
    if ($p) { return $p }
    Get-CoderVisionLabel $Key.Name
}

function Get-CoderHarnessLabel {
    param([string]$Name)
    $json = docker inspect --format '{{json .Config.Labels}}' $Name 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $json) { return $null }
    $labels = "$json" | ConvertFrom-Json
    $label  = if ($labels) { $labels.PSObject.Properties['coder.harness.port'] } else { $null }
    if ($label -and "$($label.Value)" -match '^\d+$') { [int]$label.Value }
}

function Get-CoderHarnessPort {
    param($Key, $State)
    $rec = $State.projects.PSObject.Properties | Where-Object Name -eq $Key.Hash
    $p = if ($rec) { Get-CoderRecordPort $rec.Value 'harnessPort' }
    if ($p) { return $p }
    Get-CoderHarnessLabel $Key.Name
}

function Get-CoderHarnessWebUrl {
    <#
    .SYNOPSIS
        The Harness web UI URL with its access token, from the coder-harness-web the image starts
        at boot. cdh web mints a new token on every start, so it is read back each time. Returns
        $null when the UI is not running, and 'unsupported' for an image whose launcher predates
        `url` and would run the server in the foreground instead.
    #>
    param([string]$Name, [int]$Tries = 30)
    docker exec $Name grep -q HARNESS_WEB_PIDFILE /usr/local/bin/coder-harness-web 2>$null
    if ($LASTEXITCODE -ne 0) { return 'unsupported' }
    for ($i = 0; $i -lt $Tries; $i++) {
        $u = docker exec -u coder $Name coder-harness-web url 2>$null
        if ($LASTEXITCODE -eq 0 -and $u) { return ([string]$u).Trim() }
        # Exit 3 is "not running": past the first seconds after boot it is an answer.
        if ($LASTEXITCODE -eq 3 -and $i -ge 6) { return $null }
        Start-Sleep -Milliseconds 500
    }
    return $null
}

function Show-CoderHarnessUrl {
    param([string]$Name, $Port)
    if (-not $Port) {
        Write-Host "Harness: $Name has no Harness port (created before it was published); coder clean; coder start" -ForegroundColor DarkGray
        return
    }
    $u = Get-CoderHarnessWebUrl -Name $Name
    if ($u -eq 'unsupported') { Write-Host "Harness: http://127.0.0.1:$Port (start it in the container with coder-harness-web)" -ForegroundColor Green }
    elseif ($u) { Write-Host "Harness: $u" -ForegroundColor Green }
    else { Write-Host "Harness: http://127.0.0.1:$Port is not running; in the container: coder-harness-web" -ForegroundColor Yellow }
}

function Show-CoderVisionUrl {
    param([string]$Name, $Port)
    if ($Port) { Write-Host "Vision: http://localhost:$Port" -ForegroundColor Green; return }
    Write-Warning "$Name was created before Vision was published, so it has no Vision port."
    Write-Host '  A container keeps the ports it was created with. To recreate it: coder clean; coder start' -ForegroundColor DarkGray
}

# --------------------------------------------------------------------- ssh --
function Get-CoderPublicKey {
    Assert-CoderSsh
    if (-not (Test-Path "$($script:KeyPath).pub")) {
        $dir = Split-Path $script:KeyPath -Parent
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
        Write-Host "Generating SSH key $($script:KeyPath) ..." -ForegroundColor Cyan
        & $script:KeygenExe @('-t','ed25519','-N',[string]::Empty,'-C','coder','-f',$script:KeyPath) | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "ssh-keygen failed ($LASTEXITCODE)" }
    }
    (Get-Content "$($script:KeyPath).pub" -Raw).Trim()
}

function Get-CoderSshArgs {
    param([int]$Port, [switch]$NoTty, [int[]]$Forward = @(3000,5173))
    $a = @(
        '-p', "$Port",
        '-i', $script:KeyPath,
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', "UserKnownHostsFile=$script:KnownHosts",
        '-o', 'ServerAliveInterval=30'
    )
    foreach ($f in $Forward) { $a += @('-L', "${f}:localhost:${f}") }
    if (-not $NoTty) { $a += '-t' }
    $a += 'coder@127.0.0.1'
    $a
}

function Get-CoderExecFlags {
    if ([Console]::IsInputRedirected) { @('-i') } else { @('-i','-t') }
}

function ConvertTo-CoderBashLiteral {
    <#
    .SYNOPSIS
        Quotes one string so bash reads it back exactly as written.
    .DESCRIPTION
        Single quotes, with each embedded ' spelled '\'' - inside single
        quotes bash treats nothing as special except the closing quote itself.
        Pure, for the reason ConvertFrom-CoderDotEnv is: it is all string
        handling.

        MEASURED, and why it exists: `coder pwsh` used to wrap its command in
        DOUBLE quotes for the container's `bash -lc`, so bash expanded every
        $name before PowerShell ever saw it. `coder pwsh '$PSVersionTable'`
        reached pwsh as an empty expression, and '$env:LANG' as ':LANG'.
        macos/bin/coder hit it first and does the same job with printf %q.
    #>
    param([AllowEmptyString()][string]$Text)
    "'" + $Text.Replace("'", "'\''") + "'"
}

function Get-CoderStatus {
    param([string]$Name)
    $s = docker inspect --format '{{.State.Status}}' $Name 2>$null
    if ($LASTEXITCODE -ne 0) { return 'absent' }
    "$s".Trim()
}

function Invoke-CoderImagePull {
    # docker pull, with the one failure worth explaining: a private repository
    # answers an anonymous pull with "not found" or "denied". Progress goes to
    # the host, not the pipeline.
    param([string]$Image)

    docker pull $Image | Out-Host
    if ($LASTEXITCODE -eq 0) { return }
    $first = ($Image -split '/')[0]
    $registry = if ($Image.Contains('/') -and ($first.Contains('.') -or $first.Contains(':') -or $first -eq 'localhost')) { $first } else { 'docker.io' }
    throw "docker pull $Image failed ($LASTEXITCODE). If the repository is private, sign in first: docker login $registry"
}

function Assert-CoderImage {
    <#
    .SYNOPSIS
        Makes sure $Image is on this machine, pulling it on first use.
    .DESCRIPTION
        Called only before a container is CREATED. An image already on the
        machine is used as it is - `coder pull` is the update - and a missing
        one is pulled.
    #>
    param([string]$Image)

    $null = docker image inspect $Image 2>$null
    if ($LASTEXITCODE -eq 0) { return }
    Write-Host "Pulling $Image (first use) ..." -ForegroundColor Cyan
    Invoke-CoderImagePull -Image $Image
}

function Update-CoderImage {
    <#
    .SYNOPSIS
        `coder pull`: pulls the image, then names every managed container still
        running an older one.
    .DESCRIPTION
        Recreating a container is what moves it across, and that is the user's
        call, because it ends the session inside.
    #>
    Assert-CoderDocker
    $image = Resolve-CoderImage -DotEnv (Get-CoderDotEnv)
    Write-Host "Pulling $image ..." -ForegroundColor Cyan
    Invoke-CoderImagePull -Image $image

    $id = "$(docker image inspect --format '{{.Id}}' $image 2>$null)".Trim()
    $old = @()
    $names = docker ps -a --filter 'label=coder.managed=1' --format '{{.Names}}' 2>$null
    foreach ($n in @($names)) {
        if ([string]::IsNullOrWhiteSpace($n)) { continue }
        $img = docker inspect --format '{{.Image}}' $n 2>$null
        if ($LASTEXITCODE -ne 0) { continue }
        if ("$img".Trim() -ne $id) { $old += "$n".Trim() }
    }
    if ($old) {
        Write-Host "On the previous image: $($old -join ' ')" -ForegroundColor Yellow
        Write-Host '  To move them all across (shared volumes and Vision data stay): coder upgrade' -ForegroundColor DarkGray
    } else {
        Write-Host "$image is current, and so is every coder container" -ForegroundColor Green
    }
}

# ----------------------------------------------------------------- upgrade --
# `coder upgrade`: pull, then recreate every managed container that is not on
# the pulled image, from its own folder's settings. The recorded ports are kept,
# so each folder comes back where it was.

function ConvertFrom-CoderUpgradeInspect {
    <#
    .SYNOPSIS
        Turns `docker inspect` JSON into upgrade candidates.
    .DESCRIPTION
        PURE, over the JSON text rather than over docker, so the selection can
        be tested without a daemon. JSON rather than a --format template like
        the bash drivers use: the template needs embedded double quotes, which
        PowerShell before 7.3 strips from a native argument (Get-CoderAgentHarness
        reads labels as JSON for the same reason).

        Isolate is whether anything is mounted at .../node_modules, the only
        record that the container was created with -IsolateNodeModules.
    #>
    param([string]$Json, [string]$ImageId)
    if ([string]::IsNullOrWhiteSpace($Json)) { return }
    $prop = { param($o, $k) if ($o -and $o.PSObject.Properties[$k]) { $o.PSObject.Properties[$k].Value } }
    $int  = { param($v) if ("$v" -match '^\d+$') { [int]$v } }
    foreach ($c in @($Json | ConvertFrom-Json)) {
        $labels = & $prop (& $prop $c 'Config') 'Labels'
        $ssh    = & $prop (& $prop (& $prop $c 'HostConfig') 'PortBindings') '22/tcp'
        $mounts = @(& $prop $c 'Mounts' | Where-Object { $_ })
        $image  = "$(& $prop $c 'Image')"
        [pscustomobject]@{
            Name        = "$(& $prop $c 'Name')".TrimStart('/')
            State       = "$(& $prop (& $prop $c 'State') 'Status')"
            ImageId     = $image
            Isolate     = [bool]@($mounts | Where-Object { "$(& $prop $_ 'Destination')" -like '*/node_modules' }).Count
            Current     = [bool]$ImageId -and $image -eq $ImageId
            SshPort     = & $int $(if ($ssh) { & $prop @($ssh)[0] 'HostPort' })
            VisionPort  = & $int (& $prop $labels 'coder.vision.port')
            HarnessPort = & $int (& $prop $labels 'coder.harness.port')
            Path        = "$(& $prop $labels 'coder.path')"
        }
    }
}

function Get-CoderUpgradeCandidate {
    param([string]$ImageId)
    $names = @(docker ps -a --filter 'label=coder.managed=1' --format '{{.Names}}' 2>$null |
               Where-Object { $_ })
    if (-not $names) { return }
    $json = (docker inspect @names 2>$null) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw "docker inspect $($names -join ' ') failed ($LASTEXITCODE)" }
    ConvertFrom-CoderUpgradeInspect -Json $json -ImageId $ImageId
}

function Update-CoderProjectContainer {
    <#
    .SYNOPSIS
        Recreates one managed container on $Image, the way `coder start` would
        create it, on the ports it already had. Throws on any failure.
    #>
    param($Candidate, [string]$Image, $DotEnv, [string]$PublicKey)

    $key = Get-CoderKey -Path $Candidate.Path
    # The name is derived from the path; if they no longer agree, the
    # container is not the one this folder would create, so leave it.
    if ($key.Name -ne $Candidate.Name) {
        throw "$($Candidate.Path) now maps to $($key.Name), not $($Candidate.Name); left as it is"
    }

    foreach ($j in @(Get-Job -Name "coder-authwatch-$($key.Name)" -ErrorAction SilentlyContinue)) {
        Stop-Job $j -ErrorAction SilentlyContinue
        Remove-Job $j -Force -ErrorAction SilentlyContinue
    }
    docker stop $key.Name 2>&1 | Out-Null
    docker container remove --force $key.Name 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "docker rm $($key.Name) failed ($LASTEXITCODE)" }

    $state = Get-CoderState
    $port        = if ($Candidate.SshPort)     { $Candidate.SshPort }     else { Resolve-CoderPort -Key $key -State $state }
    $visionPort  = if ($Candidate.VisionPort)  { $Candidate.VisionPort }  else { Resolve-CoderPort -Key $key -State $state -Kind vision }
    $harnessPort = if ($Candidate.HarnessPort) { $Candidate.HarnessPort } else { Resolve-CoderPort -Key $key -State $state -Kind harness }

    Write-Host "Recreating $($key.Name) on port $port ..." -ForegroundColor Cyan
    New-CoderContainer -Key $key -Port $port -VisionPort $visionPort -HarnessPort $harnessPort -PublicKey $PublicKey `
                       -DotEnv $DotEnv -Image $Image -IsolateNodeModules:$Candidate.Isolate
    Set-CoderStateRecord -State $state -Key $key -Port $port -VisionPort $visionPort -HarnessPort $harnessPort

    # Waited for either way: a stopped container is stopped only once its
    # first boot has finished preparing the volumes.
    Wait-CoderHealthy -Name $key.Name -DotEnv $DotEnv | Out-Null
    if ($Candidate.State -in @('running','paused','restarting')) {
        Write-Host "$($key.Name) running on 127.0.0.1:$port -> $($key.Mount)" -ForegroundColor Green
        Show-CoderHarnessUrl -Name $key.Name -Port $harnessPort
    } else {
        docker stop $key.Name 2>&1 | Out-Null
        Write-Host "$($key.Name) recreated, and left stopped as it was" -ForegroundColor Green
    }
}

function Invoke-CoderUpgrade {
    <#
    .SYNOPSIS
        `coder upgrade`: pulls the image, then recreates every managed container
        still on an older one. Asks first, because recreating ends every
        session inside.
    .PARAMETER All
        Recreate every managed container, current ones included - how a .env
        change reaches containers that predate it.
    .PARAMETER Force
        Skip the confirmation. Required without an interactive host.
    .PARAMETER DryRun
        List what would be recreated, against the local image, and stop. Pulls
        nothing.
    #>
    [CmdletBinding()]
    param([switch]$All, [switch]$Force, [switch]$DryRun)

    Assert-CoderDocker
    $dotenv = Get-CoderDotEnv
    $image  = Resolve-CoderImage -DotEnv $dotenv

    if ($DryRun) {
        Write-Host "Dry run: comparing against the local $image; nothing is pulled." -ForegroundColor DarkGray
    } else {
        Write-Host "Pulling $image ..." -ForegroundColor Cyan
        Invoke-CoderImagePull -Image $image
    }
    $id = "$(docker image inspect --format '{{.Id}}' $image 2>$null)".Trim()
    if (-not $id -and -not $DryRun) { throw "$image is not on this machine after the pull." }

    $candidates = @(Get-CoderUpgradeCandidate -ImageId $id)
    $wanted     = @($candidates | Where-Object { $All -or -not $_.Current })
    $missing    = @($wanted | Where-Object { -not $_.Path -or -not (Test-Path -LiteralPath $_.Path -PathType Container) })
    $todo       = @($wanted | Where-Object { $missing -notcontains $_ })

    $compose = @(docker ps -a --filter 'label=coder.compose=1' --format '{{.Names}}' 2>$null | Where-Object { $_ })
    if ($compose) {
        Write-Host "Not recreated here: $($compose -join ' ') belongs to docker compose. From its folder: docker compose up -d" -ForegroundColor DarkGray
    }
    foreach ($m in $missing) {
        Write-Warning "$($m.Name): its project folder $(if ($m.Path) { $m.Path } else { '(no coder.path label)' }) is gone; left as it is."
    }
    if (-not $todo) {
        $what = if (-not $candidates) { 'No coder containers yet: coder, in a project folder, creates one on the newest image.' }
                elseif ($All) { 'No coder container to recreate.' }
                else { "Every coder container is already on $image." }
        Write-Host $what -ForegroundColor Green
        return
    }

    Write-Host ''
    Write-Host "  Recreating on $image - this ends every shell, harness session and process inside:" -ForegroundColor Yellow
    foreach ($c in $todo) { Write-Host "    $($c.Name)  [$($c.State)]  $($c.Path)" -ForegroundColor DarkGray }
    Write-Host '  Kept: the shared volumes, ~\.coder, Vision data, and each container''s ports.' -ForegroundColor DarkGray
    Write-Host ''
    if ($DryRun) {
        Write-Host 'Dry run: nothing was recreated.' -ForegroundColor DarkGray
        return
    }

    if (-not $Force) {
        # Defaults to No, for the reason Remove-Coder gives.
        $choices = [System.Management.Automation.Host.ChoiceDescription[]]@(
            [System.Management.Automation.Host.ChoiceDescription]::new('&Yes', 'Recreate every container listed above.'),
            [System.Management.Automation.Host.ChoiceDescription]::new('&No',  'Leave every container as it is.')
        )
        try {
            $yes = 0 -eq $Host.UI.PromptForChoice('coder upgrade', "Recreate the $($todo.Count) container(s) listed above?", $choices, 1)
        } catch {
            throw 'coder upgrade needs an interactive host to ask for confirmation. Pass -Force to skip the prompt, or -WhatIf to see what it would recreate.'
        }
        if (-not $yes) {
            Write-Host 'coder upgrade: cancelled. Nothing was recreated.' -ForegroundColor DarkGray
            return
        }
    }

    Assert-CoderSsh
    $pub = Get-CoderPublicKey
    Show-CoderProviderGap -ContainerEnv (Get-CoderContainerEnv -DotEnv $dotenv) -DotEnv $dotenv -Image $image

    $done = 0; $failed = @(); $previous = @()
    foreach ($c in $todo) {
        try {
            Update-CoderProjectContainer -Candidate $c -Image $image -DotEnv $dotenv -PublicKey $pub
            $done++
            if ($c.ImageId -and $c.ImageId -ne $id) { $previous += $c.ImageId }
        } catch {
            $failed += $c
            Write-Warning "$($c.Name): $($_.Exception.Message)"
            Write-Host "  To finish it, from $($c.Path): coder start" -ForegroundColor DarkGray
        }
    }

    $tail = if ($failed) { ", $($failed.Count) failed" } else { '' }
    Write-Host "coder upgrade: $done recreated on $image$tail" -ForegroundColor $(if ($failed) { 'Yellow' } else { 'Green' })
    foreach ($old in @($previous | Select-Object -Unique)) {
        if (docker ps -aq --filter "ancestor=$old" 2>$null) { continue }
        Write-Host "  The previous image $($old -replace '^sha256:','' | ForEach-Object { $_.Substring(0, 12) }) is still on disk. To free the space: docker image rm $old" -ForegroundColor DarkGray
    }
}

function New-CoderContainer {
    param($Key, [int]$Port, [int]$VisionPort, [int]$HarnessPort, [string]$PublicKey, $DotEnv, [string]$Image, [switch]$IsolateNodeModules)
    $shots = Join-Path $script:HomeDir 'coder-screenshots'
    if (-not (Test-Path $shots)) { New-Item -ItemType Directory -Force $shots | Out-Null }

    $a = @(
        'run','--detach',
        '--name', $Key.Name, '--hostname', $Key.Safe,
        '--label','coder.managed=1',
        '--label',"coder.path=$($Key.Path)",
        '--label',"coder.hash=$($Key.Hash)",
        '--label',"coder.vision.port=$VisionPort",
        '--label',"coder.harness.port=$HarnessPort",
        '--publish', "127.0.0.1:${Port}:22",
        '--publish', "127.0.0.1:${VisionPort}:9999",
        '--publish', "127.0.0.1:${HarnessPort}:3080",
        '--volume', "$($Key.Path):$($Key.Mount)",
        '--volume', "${shots}:/screenshots",
        '--env', "CODER_AUTHORIZED_KEYS=$PublicKey",
        '--env', "CODER_WORKDIR=$($Key.Mount)",
        '--env', "VISION_PUBLIC_PORT=$VisionPort",
        '--env', "HARNESS_PUBLIC_PORT=$HarnessPort",
        '--shm-size','1g',
        '--init',
        '--stop-timeout','30',
        '--restart','unless-stopped'
    )

    # The shared volumes, from the single list rather than restated here.
    foreach ($v in $script:SharedVolumes.GetEnumerator()) {
        $a += @('--volume', "$($v.Key):$($v.Value)")
    }
    foreach ($m in Get-CoderAgentMount -Level (Get-CoderAgentHarness -Image $Image)) {
        if (-not (Test-Path -LiteralPath $m.Host)) { New-Item -ItemType Directory -Force $m.Host | Out-Null }
        $a += @('--volume', "$($m.Host):$($m.Container)")
    }
    $vision = Get-CoderVisionMount -Key $Key
    if (-not (Test-Path -LiteralPath $vision.Host)) { New-Item -ItemType Directory -Force $vision.Host | Out-Null }
    $a += @('--volume', "$($vision.Host):$($vision.Container)")

    # Process environment first, then the .env Get-CoderDotEnvPath names -
    # the same order docker-compose uses, resolved in one place by
    # Get-CoderContainerEnv.
    #
    # This is the ONLY moment a container's settings are decided. `docker start`
    # on an existing one cannot change them, which is what Show-CoderEnvDrift
    # further down exists to say out loud.
    foreach ($e in (Get-CoderContainerEnv -DotEnv $DotEnv).GetEnumerator()) {
        $a += @('--env', "$($e.Key)=$($e.Value)")
    }
    if ($IsolateNodeModules) { $a += @('--volume', "$($Key.Name)-nodemodules:$($Key.Mount)/node_modules") }
    $a += $Image

    docker @a | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "docker run failed ($LASTEXITCODE)" }
}

function Wait-CoderHealthy {
    <#
    .SYNOPSIS
        Waits for a container's HEALTHCHECK, saying what it is waiting for.
    .DESCRIPTION
        MEASURED, and the reason the limit is no longer 60s: a first boot on
        Windows spent 198s in the entrypoint before sshd bound, so the wait
        expired mid-boot and the `coder ssh` that followed reached a published
        port with nothing behind it - "Connection closed by 127.0.0.1".

        The image's --start-interval reports healthy within seconds of sshd
        binding, so a wait still running means the container really is still
        starting, and it says so rather than looking hung. `unhealthy` ends the
        wait early: --start-period covers the slow boot, so that status can
        only mean the probe is failing for real.
    #>
    param([string]$Name, [int]$TimeoutSec = 0, $DotEnv)

    if ($TimeoutSec -le 0) { $TimeoutSec = Get-CoderHealthTimeout -DotEnv $DotEnv }
    if ($TimeoutSec -eq 0) { return $true }

    $start = Get-Date
    $deadline = $start.AddSeconds($TimeoutSec)
    $elapsed = { [int]((Get-Date) - $start).TotalSeconds }
    $next = $start.AddSeconds(10)
    $said = $false
    $why  = $null

    while ((Get-Date) -lt $deadline) {
        $h = "$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' $Name 2>$null)".Trim()
        if ($h -in @('healthy','none')) {
            if ($said) { Write-Host "  healthy after $(& $elapsed)s" -ForegroundColor DarkGray }
            return $true
        }
        if ($h -eq 'unhealthy') { $why = "$Name is reporting unhealthy"; break }
        if (-not $h)            { $why = "$Name cannot be inspected";   break }
        if ((Get-Date) -ge $next) {
            if ($said) { Write-Host "  still starting ($(& $elapsed)s of ${TimeoutSec}s) ..." -ForegroundColor DarkGray }
            else       { Write-Host "  $Name is still starting - a first boot prepares its volumes before sshd listens ..." -ForegroundColor DarkGray }
            $said = $true
            $next = (Get-Date).AddSeconds(30)
        }
        Start-Sleep -Milliseconds 700
    }

    if (-not $why) { $why = "$Name did not report healthy within ${TimeoutSec}s" }
    Write-Warning "${why}; continuing anyway."
    Write-Host '  What it is doing: coder logs. Deeper checks: coder doctor. A longer wait: CODER_HEALTH_TIMEOUT.' -ForegroundColor DarkGray
    $false
}

# ------------------------------------------------------------ auth watcher --
function Start-CoderAuthWatch {
    param([string]$Name, [int]$Port, [int]$TimeoutSec = 900)

    if (-not (Get-Module -ListAvailable ThreadJob) -and -not (Get-Command Start-ThreadJob -ErrorAction SilentlyContinue)) {
        Write-Verbose 'ThreadJob unavailable; auto-forward disabled (use: coder forward <port>)'
        return $null
    }
    Start-ThreadJob -Name "coder-authwatch-$Name" -ArgumentList $Name,$Port,$script:SshExe,$script:KeyPath,$script:KnownHosts,$TimeoutSec -ScriptBlock {
        param($Name,$Port,$Ssh,$Key,$KnownHosts,$TimeoutSec)
        $seen = @{}
        docker exec $Name sh -c 'rm -f /run/coder/authport' 2>$null | Out-Null
        for ($i = 0; $TimeoutSec -le 0 -or $i -lt $TimeoutSec; $i++) {
            $p = docker exec $Name sh -c 'cat /run/coder/authport 2>/dev/null' 2>$null
            $p = "$p".Trim()
            if ($p -match '^\d+$' -and -not $seen.ContainsKey($p)) {
                $seen[$p] = $true
                Start-Process -FilePath $Ssh -WindowStyle Hidden -ArgumentList @(
                    '-p',"$Port",'-i',$Key,'-N',
                    '-o','StrictHostKeyChecking=accept-new',
                    '-o',"UserKnownHostsFile=$KnownHosts",
                    '-o','ExitOnForwardFailure=yes',
                    '-L',"${p}:localhost:${p}",
                    'coder@127.0.0.1')
                docker exec $Name sh -c 'rm -f /run/coder/authport' 2>$null | Out-Null
            }
            Start-Sleep -Seconds 1
        }
    }
}

# ----------------------------------------------------------------- install --
# Written by install-windows.ps1 at the root of an installed copy, and the only
# thing that tells one apart from a checkout.
$script:InstallMarker = '.coder-install.json'

function Test-CoderInstalledRoot {
    # True for a module folder that install-windows.ps1 produced, false for a checkout.
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    Test-Path -LiteralPath (Join-Path $Path $script:InstallMarker)
}

function Invoke-Coder {
    <#
    .SYNOPSIS
        Drives the per-project coder container. Aliased to `coder`.
    .DESCRIPTION
        One container per project folder, keyed by the folder's path. The
        container name, SSH port and Vision port are all derived from a hash of
        that path, so the same folder always reaches the same container and two
        projects never collide.

        With no arguments, starts the container if needed and opens a shell.

        Every container runs the prebuilt image CODER_IMAGE:CODER_IMAGE_TAG
        (default docker.io/iflip721/coder:latest), pulled on first use. The
        settings come from a coder-container checkout's .env, the per-user
        %LOCALAPPDATA%\Coder\.env for an installed copy, or the file
        $env:CODER_ENV_FILE names.
    .PARAMETER Command
        ssh|start|up   open a shell (start first if needed); start/up do not attach
        stop|restart   without attaching
        status|list    what is running
        exec           run one command in a login shell
        pwsh           open PowerShell, or run one command in it
        logs           tail container logs
        forward        add a port forward from another terminal
        url            reprint the last auth URL
        vision         open this folder's Vision in the host browser
        doctor         in-container self-test
        pull|update    pull the newest image; recreate a container to move it onto it
        upgrade        pull the newest image and recreate every container still on an
                       older one, keeping its ports (asks first). -All recreates them
                       all, -Force skips the prompt, -WhatIf lists them and stops
        clean          remove this project's container (shared volumes and Vision data stay)
    .PARAMETER Rest
        Remaining arguments, passed to the subcommand.
    .PARAMETER Path
        Project folder to key off. Defaults to the current directory.
    .PARAMETER IsolateNodeModules
        Put node_modules in a container-local volume instead of the bind mount.
        Much faster on Windows, at the cost of node_modules being invisible
        from the host.
    .EXAMPLE
        coder
        Start the container for the current folder and open a shell.
    .EXAMPLE
        coder exec 'pac auth list'
        Run a single command without attaching.
    .EXAMPLE
        coder forward 37727
        Forward an OAuth redirect port from a second terminal.
    .EXAMPLE
        coder pull
        Fetch the newest image, and name the containers still on the old one.
    .EXAMPLE
        coder upgrade
        Fetch the newest image and move every container onto it, after asking.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Position=0)]
        [ValidateSet('','ssh','start','up','stop','restart','pull','update','upgrade','status','list',
                     'exec','pwsh','logs','forward','url','vision','doctor','clean')]
        [string]$Command = 'ssh',
        [Parameter(Position=1, ValueFromRemainingArguments=$true)][string[]]$Rest,
        [string]$Path = $PWD.Path,
        [switch]$IsolateNodeModules
    )

    # Not tied to a project folder, so it needs no key.
    if ($Command -in 'pull','update') { Update-CoderImage; return }
    if ($Command -eq 'upgrade') {
        # Its switches arrive in -Rest: real parameters on Invoke-Coder would
        # also capture a -Force meant for `coder pwsh Get-ChildItem -Force`.
        $u = @{ All = $false; Force = $false; DryRun = $false }
        foreach ($r in @($Rest)) {
            switch (("$r" -replace '-','').ToLowerInvariant()) {
                'all'    { $u.All = $true }
                'force'  { $u.Force = $true }
                { $_ -in 'whatif','dryrun' } { $u.DryRun = $true }
                default  { throw "unknown option '$r' for coder upgrade (it takes -All, -Force and -WhatIf)" }
            }
        }
        Invoke-CoderUpgrade @u
        return
    }

    $key = Get-CoderKey -Path $Path

    switch ($Command.ToLowerInvariant()) {

        { $_ -in 'ssh','start','up','' } {
            Assert-CoderSsh
            $state = Get-CoderState
            $port  = Resolve-CoderPort -Key $key -State $state
            $pub   = Get-CoderPublicKey

            # Read once and hand it down: New-CoderContainer turns it into --env
            # arguments, and the drift check below compares against the same
            # values rather than re-resolving them.
            $dotenv = Get-CoderDotEnv
            $image  = Resolve-CoderImage -DotEnv $dotenv

            $status = Get-CoderStatus $key.Name
            $visionPort = $null
            $harnessPort = $null
            switch ($status) {
                'running' { }
                'paused'  { docker unpause $key.Name | Out-Null }
                'absent'  { Assert-CoderImage -Image $image
                            $visionPort = Resolve-CoderPort -Key $key -State $state -Kind vision
                            $harnessPort = Resolve-CoderPort -Key $key -State $state -Kind harness
                            Write-Host "Creating $($key.Name) on port $port ..." -ForegroundColor Cyan
                            # Before the container exists, not after: it keeps the
                            # environment it was born with, so this is the last
                            # moment the fix is an edit rather than a `coder clean`.
                            Show-CoderProviderGap -ContainerEnv (Get-CoderContainerEnv -DotEnv $dotenv) -DotEnv $dotenv -Image $image
                            New-CoderContainer -Key $key -Port $port -VisionPort $visionPort -HarnessPort $harnessPort -PublicKey $pub -DotEnv $dotenv -Image $image -IsolateNodeModules:$IsolateNodeModules }
                default   { docker start $key.Name | Out-Null }
            }
            # A container we just created is correct by construction; anything
            # older may predate the current .env.
            if ($status -ne 'absent') {
                Show-CoderEnvDrift -Name $key.Name -DotEnv $dotenv -Image $image
                Show-CoderImageDrift -Name $key.Name -Image $image
                $visionPort = Get-CoderVisionPort -Key $key -State $state
                $harnessPort = Get-CoderHarnessPort -Key $key -State $state
            }

            Set-CoderStateRecord -State $state -Key $key -Port $port -VisionPort $visionPort -HarnessPort $harnessPort

            Wait-CoderHealthy -Name $key.Name -DotEnv $dotenv | Out-Null
            # pa/pac sign-in can come any time in a session, and the finally below stops this
            # watcher; a detached start has nothing to stop it, so that one keeps a limit.
            $watchSec = if ($Command -in @('start','up')) { 900 } else { 0 }
            $watch = Start-CoderAuthWatch -Name $key.Name -Port $port -TimeoutSec $watchSec

            if ($Command -in @('start','up')) {
                Write-Host "$($key.Name) running on 127.0.0.1:$port -> $($key.Mount)" -ForegroundColor Green
                Show-CoderVisionUrl -Name $key.Name -Port $visionPort
                Show-CoderHarnessUrl -Name $key.Name -Port $harnessPort
                return
            }
            Show-CoderVisionUrl -Name $key.Name -Port $visionPort
            Show-CoderHarnessUrl -Name $key.Name -Port $harnessPort
            try   { & $script:SshExe @(Get-CoderSshArgs -Port $port) 'bash -l' }
            finally { if ($watch) { Stop-Job $watch -ErrorAction SilentlyContinue; Remove-Job $watch -Force -ErrorAction SilentlyContinue } }
        }

        'forward' {
            Assert-CoderSsh
            if (-not $Rest -or -not ($Rest[0] -match '^\d+$')) { throw 'usage: coder forward <port>' }
            $state = Get-CoderState
            $rec = $state.projects.PSObject.Properties | Where-Object Name -eq $key.Hash
            if (-not $rec) { throw "No coder container registered for $($key.Path). Run 'coder start' first." }
            $p = $Rest[0]
            Write-Host "Forwarding localhost:$p -> container:$p (Ctrl+C to stop)" -ForegroundColor Cyan
            & $script:SshExe @('-p',"$($rec.Value.sshPort)",'-i',$script:KeyPath,'-N',
                '-o','StrictHostKeyChecking=accept-new','-o',"UserKnownHostsFile=$script:KnownHosts",
                '-o','ExitOnForwardFailure=yes','-L',"${p}:localhost:${p}",'coder@127.0.0.1')
        }

        'url' {
            docker exec $key.Name sh -c 'cat /run/coder/last-url 2>/dev/null' 2>$null
        }

        'vision' {
            switch (Get-CoderStatus $key.Name) {
                'running' { }
                'absent'  { throw "No coder container registered for $($key.Path). Run 'coder start' first." }
                default   { throw 'Start the container first: coder start' }
            }
            $visionPort = Get-CoderVisionPort -Key $key -State (Get-CoderState)
            Show-CoderVisionUrl -Name $key.Name -Port $visionPort
            if ($visionPort) { Start-Process "http://localhost:$visionPort" }
        }

        'exec' {
            docker exec @(Get-CoderExecFlags) -u coder -w $key.Mount $key.Name bash -lc ($Rest -join ' ')
        }

        # pwsh goes through the container's `bash -lc` like exec,
        # but what follows it is NOT bash, so it is quoted for bash to pass
        # through untouched - see ConvertTo-CoderBashLiteral for what the old
        # double-quote wrapping did to every $ in a PowerShell command.
        'pwsh' {
            $inner = if ($Rest) { "pwsh -NoLogo -Command $(ConvertTo-CoderBashLiteral ($Rest -join ' '))" } else { 'pwsh -NoLogo' }
            docker exec @(Get-CoderExecFlags) -u coder -w $key.Mount $key.Name bash -lc $inner
        }

        'doctor' { docker exec @(Get-CoderExecFlags) -u coder $key.Name bash -lc coder-doctor }

        'stop'   {
            docker stop $key.Name | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "docker stop failed ($LASTEXITCODE)" }
            Write-Host "stopped $($key.Name)"
        }

        'restart'{
            docker restart $key.Name | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "docker restart failed ($LASTEXITCODE)" }
            Write-Host "restarted $($key.Name)"
        }

        'logs'   { docker logs --tail 100 -f $key.Name }

        'status' {
            $status = Get-CoderStatus $key.Name
            $visionPort = Get-CoderVisionPort -Key $key -State (Get-CoderState)
            $harnessPort = Get-CoderHarnessPort -Key $key -State (Get-CoderState)
            $harnessUrl = if ($harnessPort) { "http://127.0.0.1:$harnessPort" }
            if ($harnessPort -and $status -eq 'running') {
                $u = Get-CoderHarnessWebUrl -Name $key.Name -Tries 1
                if ($u -and $u -ne 'unsupported') { $harnessUrl = $u }
            }
            [pscustomobject]@{
                PSTypeName = 'Coder.ProjectStatus'
                Path = $key.Path; Container = $key.Name
                Status = $status; Mount = $key.Mount
                Vision = $(if ($visionPort) { "http://localhost:$visionPort" })
                Harness = $harnessUrl
            }
            if (-not $visionPort -and $status -ne 'absent') { Show-CoderVisionUrl -Name $key.Name -Port $null }
        }

        # The Vision port comes from the state record, else from the label in
        # .Labels (k=v,k=v) - read in the same docker ps call rather than one
        # inspect per container. projects is enumerated explicitly for the
        # reason Resolve-CoderPort gives: .Properties.Value throws when empty.
        'list' {
            $state = Get-CoderState
            $old = @()
            docker ps -a --filter 'label=coder.managed=1' --format '{{.Names}}\t{{.Status}}\t{{.Labels}}' |
                ForEach-Object {
                    $n,$st,$labels = $_ -split "`t",3
                    $rec = $state.projects.PSObject.Properties | ForEach-Object { $_.Value } |
                           Where-Object { $_.name -eq $n } | Select-Object -First 1
                    $vp = Get-CoderRecordPort $rec 'visionPort'
                    if (-not $vp -and "$labels" -match '(?:^|,)coder\.vision\.port=(\d+)(?:,|$)') { $vp = [int]$Matches[1] }
                    $hp = Get-CoderRecordPort $rec 'harnessPort'
                    if (-not $hp -and "$labels" -match '(?:^|,)coder\.harness\.port=(\d+)(?:,|$)') { $hp = [int]$Matches[1] }
                    if (-not $vp) { $old += $n }
                    [pscustomobject]@{ PSTypeName='Coder.ContainerListing'
                                       Container=$n; Status=$st; Port=$(if($rec){$rec.sshPort})
                                       Vision=$(if($vp){"http://localhost:$vp"}); Harness=$(if($hp){"http://localhost:$hp"}); Path=$(if($rec){$rec.path}) }
                }
            if ($old) {
                Write-Warning "no Vision port on $($old -join ', '): created before Vision was published."
                Write-Host '  A container keeps the ports it was created with. To recreate one, from its folder: coder clean; coder start' -ForegroundColor DarkGray
            }
        }

        'clean' {
            docker stop $key.Name 2>$null | Out-Null
            docker container remove --force $key.Name 2>$null | Out-Null
            $state = Get-CoderState
            $state.projects.PSObject.Properties.Remove($key.Hash)
            Save-CoderState $state
            Write-Host "removed $($key.Name) (shared volumes and Vision data left intact)"
        }

        # Unreachable: ValidateSet on -Command rejects anything else first.
        # Kept so an added ValidateSet entry without a matching arm fails loudly.
        default { throw "Command '$Command' is accepted but not implemented." }
    }
}

function Assert-CoderDocker {
    $null = docker version --format '{{.Server.Version}}' 2>$null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot reach the Docker daemon. Is Docker Desktop running?' }
}

function Get-CoderContainer {
    <#
    .SYNOPSIS
        Every coder container: by label and by image ancestry.
    .DESCRIPTION
        The per-project ones (coder.managed=1), the docker-compose.yml service
        (coder.compose=1), and any run from the image by hand. -Image defaults
        to Resolve-CoderImage; the ancestry filter is used only when that image
        is on this machine, since docker rejects an ancestor it cannot resolve.
    #>
    [CmdletBinding()]
    param([string]$Image)

    Assert-CoderDocker
    if (-not $Image) { $Image = Resolve-CoderImage }
    $filters = @('label=coder.managed=1', 'label=coder.compose=1')
    $null = docker image inspect $Image 2>$null
    if ($LASTEXITCODE -eq 0) { $filters += "ancestor=$Image" }
    $seen  = [System.Collections.Generic.HashSet[string]]::new()
    $found = @()
    foreach ($filter in $filters) {
        $rows = docker ps --all --no-trunc --filter $filter --format '{{.ID}}|{{.Names}}|{{.State}}|{{.Status}}' 2>$null
        if ($LASTEXITCODE -ne 0) { continue }
        foreach ($row in @($rows)) {
            if ([string]::IsNullOrWhiteSpace($row)) { continue }
            $id, $cName, $cState, $cStatus = "$row" -split '\|', 4
            if (-not $seen.Add($id)) { continue }
            $found += [pscustomobject]@{
                Id = $id; Name = $cName; State = $cState; Status = $cStatus
            }
        }
    }
    $found | Sort-Object Name
}

function Stop-Coder {
    <#
    .SYNOPSIS
        Stops every container in the coder stack, whichever folder created it.

    .DESCRIPTION
        Finds coder containers by label and by image ancestry - the per-project
        ones, the compose service, and any run from the image by hand, through
        Get-CoderContainer, which reads the .env for the image - unpauses
        anything paused, then stops them all.

        Deliberately `docker stop`, never `docker kill`: every container here
        runs with `--restart unless-stopped`, and only an explicit stop sets the
        user-stopped flag that defeats that policy. A killed container is
        resurrected by the daemon seconds later, which is exactly the opposite
        of what this function is for.

        Named volumes are never touched. coder-config, coder-secrets and the
        rest hold credentials and caches that survive teardown by design, and
        -Remove deletes only the container objects, matching `coder clean`.

        state.json is left alone on purpose: its entries reserve each project's
        SSH port, so the next `coder` from that folder comes back on the same
        one. The known_hosts file beside it is left alone on the same grounds,
        unless you ask for it with -Hosts.

    .PARAMETER TimeoutSec
        Seconds docker waits after SIGTERM before it sends SIGKILL.

    .PARAMETER Remove
        Remove the containers as well as stopping them. Volumes stay intact.

    .PARAMETER Hosts
        Also delete the known_hosts file these containers use, so the host keys
        are learned afresh on the next connect. Requires -Remove.

        Normally unnecessary: every container mounts the same coder-sshkeys
        volume, so one host key serves all of them and it outlives any number of
        `killcoder -Remove` rounds. When that volume does go - a `docker volume
        prune`, a Docker Desktop reset, a new machine - the next container
        generates a fresh key, every port recorded in known_hosts mismatches at
        once, and ssh refuses to connect with REMOTE HOST IDENTIFICATION HAS
        CHANGED. Deleting the file is the repair.

        Safe to do bluntly, because the file only ever holds 127.0.0.1 entries
        for these containers - it is kept beside state.json precisely so your
        real ~/.ssh/known_hosts is never in the blast radius.

    .PARAMETER PassThru
        Emit a result object per container instead of only printing progress.

    .EXAMPLE
        killcoder

        Stops every coder container on the machine.

    .EXAMPLE
        killcoder -Remove

        Stops and deletes them, leaving the shared volumes in place.

    .EXAMPLE
        killcoder -Remove -Hosts

        The same, and forgets the container host keys. Use after the
        coder-sshkeys volume has been recreated.

    .EXAMPLE
        killcoder -WhatIf

        Lists what would be stopped without touching anything.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateRange(0, 300)][int]$TimeoutSec = 10,
        [switch]$Remove,
        [switch]$Hosts,
        [switch]$PassThru
    )

    if ($Hosts -and -not $Remove) {
        throw '-Hosts goes with -Remove. On its own it would throw away host keys that the containers you just stopped are about to present again.'
    }

    $containers = @(Get-CoderContainer)
    if (-not $containers) {
        # No early return: -Hosts and the job sweep below still have work to do.
        Write-Host 'No coder containers found.' -ForegroundColor DarkGray
    }

    $results = @(foreach ($c in $containers) {
        $verb = if ($Remove) { 'Stop and remove' } else { 'Stop' }
        if (-not $PSCmdlet.ShouldProcess("$($c.Name) [$($c.State)]", $verb)) { continue }

        $action  = 'already stopped'
        $problem = $null
        try {
            if ($c.State -eq 'paused') {
                docker unpause $c.Id 2>&1 | Out-Null
            }
            if ($c.State -in @('running','paused','restarting')) {
                Write-Host "  stopping $($c.Name)" -ForegroundColor DarkGray
                docker stop -t $TimeoutSec $c.Id 2>&1 | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "docker stop failed ($LASTEXITCODE)" }
                $action = 'stopped'
            }
            if ($Remove) {
                docker container remove --force $c.Id 2>&1 | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "docker rm failed ($LASTEXITCODE)" }
                $action = 'removed'
            }
        } catch {
            $action  = 'failed'
            $problem = $_.Exception.Message
            Write-Warning "$($c.Name): $problem"
        }

        [pscustomobject]@{
            Container = $c.Name
            Id        = $c.Id.Substring(0, 12)
            Was       = $c.State
            Action    = $action
            Error     = $problem
        }
    })

    if (-not $WhatIfPreference) {
        foreach ($j in @(Get-Job -ErrorAction SilentlyContinue |
                         Where-Object { $_.Name -like 'coder-authwatch-*' })) {
            Stop-Job   $j -ErrorAction SilentlyContinue
            Remove-Job $j -Force -ErrorAction SilentlyContinue
        }
    }

    if ($Hosts) {
        if (Test-Path -LiteralPath $script:KnownHosts) {
            if ($PSCmdlet.ShouldProcess($script:KnownHosts, 'Delete known_hosts')) {
                try {
                    Remove-Item -LiteralPath $script:KnownHosts -Force
                    Write-Host "  forgot host keys in $script:KnownHosts" -ForegroundColor DarkGray
                } catch {
                    Write-Warning "could not remove $($script:KnownHosts): $($_.Exception.Message)"
                }
            }
        } else {
            Write-Host "  no known_hosts at $script:KnownHosts" -ForegroundColor DarkGray
        }
    }

    if ($results) {
        $done    = @($results | Where-Object { $_.Action -in @('stopped','removed') }).Count
        $already = @($results | Where-Object { $_.Action -eq 'already stopped' }).Count
        $failed  = @($results | Where-Object { $_.Action -eq 'failed' }).Count
        $word    = if ($Remove) { 'removed' } else { 'stopped' }
        $tail    = if ($failed) { ", $failed failed" } else { '' }
        Write-Host "coder: $done $word, $already already down$tail" -ForegroundColor $(
            if ($failed) { 'Yellow' } else { 'Green' })
    }

    if ($PassThru) { $results }
}

# ------------------------------------------------------------------- nuke --
# The bottom of the teardown ladder. `coder clean` removes one container,
# `killcoder -Remove` removes every container, and this removes everything the
# module owns: containers, the named volumes behind them, the images they run
# and the host keys they presented.
#
# The rung matters because the three do not differ in effort, only in what
# survives. clean and killcoder are reversible - the next `coder start` puts
# you back where you were, still signed in to pac, with the npm cache warm.
# This one is not, which is why it is the only function here that stops and
# asks.

function Select-CoderVolumeName {
    <#
    .SYNOPSIS
        Picks the coder-owned volumes out of a list of docker volume names.
    .DESCRIPTION
        PURE, over names rather than over `docker volume ls`, for the same
        reason ConvertFrom-CoderDotEnv is pure over lines: everything
        interesting here is string matching, and matching the WRONG name
        deletes somebody else's database.

        Three shapes are ours, and nothing else is:

          coder-config, coder-secrets, ...   the shared volumes, created by
                                             `docker run -v` from
                                             $script:SharedVolumes
          <project>_coder-config             the same volume when
                                             docker-compose created it - Compose
                                             prefixes its project name
          coder-<folder>-<hash>-nodemodules  the per-project volume that
                                             `coder -IsolateNodeModules` makes

        A volume somebody else happened to name `myapp_coder-npm` would match
        the middle rule. That is accepted deliberately: the alternative is
        matching on labels, and `docker run -v name:path` attaches none, so the
        shared volumes - the ones actually holding credentials - carry nothing
        to match on.
    .PARAMETER Name
        Volume names, as `docker volume ls --format '{{.Name}}'` prints them.
    #>
    [CmdletBinding()]
    param([string[]]$Name)

    $shared = @($script:SharedVolumes.Keys)
    foreach ($n in @($Name)) {
        if ([string]::IsNullOrWhiteSpace($n)) { continue }
        $n = "$n".Trim()

        if ($shared -contains (ConvertTo-CoderVolumeBaseName $n)) { $n; continue }
        if ($n -match '^coder-.+-nodemodules$')                   { $n }
    }
}

function ConvertTo-CoderVolumeBaseName {
    <#
    .SYNOPSIS
        A volume name without the <project>_ prefix docker-compose adds, so
        myproj_coder-config and coder-config compare equal. Stripping the
        prefix beats building every <project>_<volume> combination.
    #>
    [CmdletBinding()]
    param([string]$Name)
    if ($Name -match '^.+_(coder-[A-Za-z0-9_.-]+)$') { $Matches[1] } else { $Name }
}

function Get-CoderVolume {
    <#
    .SYNOPSIS
        The coder-owned named volumes that exist on this daemon.
    #>
    [CmdletBinding()]
    param()
    $names = docker volume ls --format '{{.Name}}' 2>$null
    if ($LASTEXITCODE -ne 0) { return @() }
    @(Select-CoderVolumeName -Name @($names))
}

function Get-CoderImage {
    <#
    .SYNOPSIS
        Every tag in the repository the image (-Image, else Resolve-CoderImage)
        names.
    .DESCRIPTION
        One entry PER TAG, not per image id, and that is the point: a pull
        keeps older tags (cdh-*, sha-*) and leaves the previous `latest`
        untagged, and one image can carry several tags. Removing one only
        untags it; the image goes when its last tag does. Handing back every
        reference is what makes the loop in Remove-Coder correct without
        knowing any of that.

        Repositories are compared the way `docker image ls` prints them,
        through ConvertTo-CoderImageRepository, so docker.io/iflip721/coder
        matches the iflip721/coder it lists.
    #>
    [CmdletBinding()]
    param([string]$Image)
    if (-not $Image) { $Image = Resolve-CoderImage }
    $repo = ConvertTo-CoderImageRepository $Image
    $rows = docker image ls --format '{{.Repository}}|{{.Tag}}|{{.ID}}' 2>$null
    if ($LASTEXITCODE -ne 0) { return @() }

    foreach ($row in @($rows)) {
        if ([string]::IsNullOrWhiteSpace($row)) { continue }
        $r, $t, $id = "$row" -split '\|', 3
        if ((ConvertTo-CoderImageRepository $r) -ne $repo) { continue }
        # An untagged leftover has no reference to remove it by; its id
        # is the only handle, and `docker image rm <id>` takes it.
        [pscustomobject]@{
            Reference = if ($t -and $t -ne '<none>') { "${r}:${t}" } else { $id }
            Id        = $id
        }
    }
}

function Show-CoderNukeWarning {
    <#
    .SYNOPSIS
        Prints what Remove-Coder is about to delete, and what it is not.
    .DESCRIPTION
        Separate from Remove-Coder because a warning nobody can read before
        answering is not a warning. It names every object by name - the whole
        value of asking is that the list is the last chance to notice
        `coder-secrets` in it.

        It also says what SURVIVES. "Are you sure?" with no scope is how people
        learn to type y without reading; a warning that draws the line is one
        somebody can actually act on.
    #>
    [CmdletBinding()]
    param($Container, [string[]]$Volume, $Image, [bool]$HasKnownHosts, [string[]]$Kept = @())

    Write-Host ''
    Write-Host '  *** WARNING - this is not killcoder. It deletes DATA. ***' -ForegroundColor Red
    Write-Host ''

    Write-Host "  containers ($(@($Container).Count))" -ForegroundColor Yellow
    foreach ($c in @($Container)) {
        Write-Host "    $($c.Name)  [$($c.State)]" -ForegroundColor DarkGray
    }

    Write-Host "  volumes ($(@($Volume).Count))" -ForegroundColor Yellow
    foreach ($v in @($Volume)) { Write-Host "    $v" -ForegroundColor DarkGray }

    Write-Host "  images ($(@($Image).Count))" -ForegroundColor Yellow
    foreach ($i in @($Image)) { Write-Host "    $($i.Reference)" -ForegroundColor DarkGray }

    Write-Host '  host keys' -ForegroundColor Yellow
    Write-Host "    $script:KnownHosts$(if (-not $HasKnownHosts) { '  (not present)' })" -ForegroundColor DarkGray

    Write-Host ''
    Write-Host '  GONE FOR GOOD, and living in those volumes:' -ForegroundColor Red
    Write-Host '    pac and pa auth profiles, and the keyring token cache behind them' -ForegroundColor DarkGray
    Write-Host '    the npm and NuGet caches, and the containers SSH host key' -ForegroundColor DarkGray
    if (-not $Kept) {
        Write-Host '    ~/.config (-RemoveConfig) - the cdh harness profile and credentials, lazygit and termide settings' -ForegroundColor DarkGray
    }
    Write-Host ''
    Write-Host '  UNTOUCHED:' -ForegroundColor Green
    foreach ($k in @($Kept)) {
        Write-Host "    $k - the cdh harness profile and credentials, lazygit and termide settings" -ForegroundColor DarkGray
        Write-Host '      (add -RemoveConfig to delete it too)' -ForegroundColor DarkGray
    }
    Write-Host '    your project folders - they are bind mounts, not volumes' -ForegroundColor DarkGray
    Write-Host '    your ~/.ssh, including known_hosts and the id_coder key pair' -ForegroundColor DarkGray
    Write-Host "    ~\.coder - each agent CLI's settings, sign-in and sessions, and each project's Vision data in ~\.coder\vision; delete it by hand to reset them" -ForegroundColor DarkGray
    Write-Host '    state.json, so each folder comes back on the port it had' -ForegroundColor DarkGray
    Write-Host '    every Docker container, image and volume this module does not own' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  Afterwards: coder (it pulls the image again), and sign in again.' -ForegroundColor DarkGray
    Write-Host ''
}

function Remove-Coder {
    <#
    .SYNOPSIS
        Removes everything coder owns - containers, volumes, images and host
        keys - after asking, except coder-config unless -RemoveConfig.
        Aliased to `nukecoder`.

    .DESCRIPTION
        The teardown of last resort, for when the state behind a container is
        the problem rather than the container: a poisoned volume, a half-signed-in
        keyring, an image that will not boot. It is the reset that `coder clean`
        and `killcoder -Remove` deliberately are not, because those two exist to
        keep exactly the state this one deletes.

        In order, because the order is load-bearing - Docker refuses to remove a
        volume an existing container references, even a stopped one:

          1. every coder container, stopped and removed, through Stop-Coder
          2. the known_hosts file beside state.json, through the same call
          3. the coder-owned named volumes, all but coder-config unless
             -RemoveConfig
          4. every tag in the image's repository, pulled or left behind

        SCOPE, since the name promises more than it does: coder-owned objects
        only. Containers are found the way `coder list` finds them - by
        coder.managed label, by coder.compose label, by image ancestry. Volumes and
        images are matched by name, in Select-CoderVolumeName and
        Get-CoderImage, which document how. Unrelated Docker work on this
        machine is not touched, and this is NOT `docker system prune`.

        state.json survives, for the reason Stop-Coder gives: its entries
        reserve each project's SSH port, and keeping them is what puts a folder
        back on the port it had. It also costs nothing to keep - an entry
        pointing at a container that no longer exists simply gets recreated.

        ~\.coder survives as well: the agent folders, and ~\.coder\vision\<container
        name>, which is what the next `coder start` in that folder reads back.
        They are bind mounts rather than volumes, so nothing above reaches them.

    .PARAMETER TimeoutSec
        Seconds docker waits after SIGTERM before it sends SIGKILL, passed
        through to Stop-Coder.

    .PARAMETER RemoveConfig
        Remove coder-config (and a compose-made <project>_coder-config) too.
        Without it that volume, behind /home/coder/.config, is kept: it holds
        the cdh harness profile and credentials and the lazygit and termide
        settings, so a brand-new container comes back already set up.

    .PARAMETER Force
        Skip the confirmation. Required in a non-interactive host, where there
        is nobody to answer the prompt - and the reason the prompt does not
        simply fall through to yes when it cannot be shown.

    .PARAMETER PassThru
        Emit one result object per object removed, rather than only printing
        progress. Kind is container, known_hosts, volume or image.

    .EXAMPLE
        nukecoder

        Print the warning, list what would go, and ask.

    .EXAMPLE
        nukecoder -WhatIf

        The same list, and stop there. The safe way to see the blast radius.

    .EXAMPLE
        nukecoder -RemoveConfig

        The same, and coder-config goes too: the next container starts with
        no harness profile or settings.

    .EXAMPLE
        nukecoder -Force

        No prompt. For scripts, and for when you have already looked.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateRange(0, 300)][int]$TimeoutSec = 10,
        [switch]$RemoveConfig,
        [switch]$Force,
        [switch]$PassThru
    )

    Assert-CoderDocker

    $image      = Resolve-CoderImage
    $containers = @(Get-CoderContainer -Image $image)
    $allVolumes = @(Get-CoderVolume)
    $kept       = @(if (-not $RemoveConfig) {
        $allVolumes | Where-Object { (ConvertTo-CoderVolumeBaseName $_) -eq 'coder-config' }
    })
    $volumes    = @($allVolumes | Where-Object { $kept -notcontains $_ })
    $images     = @(Get-CoderImage -Image $image)
    $hadHosts   = Test-Path -LiteralPath $script:KnownHosts

    if (-not $containers -and -not $volumes -and -not $images -and -not $hadHosts) {
        Write-Host 'nukecoder: nothing to remove - no coder containers, volumes, images or host keys.' -ForegroundColor DarkGray
        return
    }

    Show-CoderNukeWarning -Container $containers -Volume $volumes -Image $images -HasKnownHosts $hadHosts -Kept $kept

    # -WhatIf approves the run so the ShouldProcess calls below can each report
    # what they would do. They are what makes -WhatIf harmless, not this.
    $approved = $Force.IsPresent -or $WhatIfPreference
    if (-not $approved) {
        # PromptForChoice rather than ShouldContinue or ConfirmImpact='High',
        # for ONE reason: those two default to Yes, so a stray Enter nukes.
        # This defaults to No. It is also asked once for the whole set, and
        # unlike -Confirm it cannot be switched off by a preference somebody
        # left in a profile.
        $choices = [System.Management.Automation.Host.ChoiceDescription[]]@(
            [System.Management.Automation.Host.ChoiceDescription]::new(
                '&Yes', 'Remove every object listed above. There is no undo.'),
            [System.Management.Automation.Host.ChoiceDescription]::new(
                '&No',  'Leave everything exactly as it is.')
        )
        try {
            $approved = 0 -eq $Host.UI.PromptForChoice(
                'nukecoder',
                'Remove every coder container, volume, image and host key listed above?',
                $choices, 1)
        } catch {
            # A host with no prompt available throws rather than returning no.
            # Turning that into "yes" would be the worst possible default.
            throw 'nukecoder needs an interactive host to ask for confirmation. Pass -Force to skip the prompt, or -WhatIf to see what it would remove.'
        }
    }
    if (-not $approved) {
        Write-Host 'nukecoder: cancelled. Nothing was removed.' -ForegroundColor DarkGray
        return
    }

    # Containers and host keys, through the function that already knows how:
    # Stop-Coder unpauses what is paused, stops with the flag that defeats
    # --restart unless-stopped, removes, sweeps the auth-watch jobs, and takes
    # known_hosts with -Hosts. A second copy of that here is the copy that rots.
    # $WhatIfPreference reaches it on its own - preference variables inherit.
    $results = @(foreach ($r in @(Stop-Coder -TimeoutSec $TimeoutSec -Remove -Hosts -PassThru)) {
        [pscustomobject]@{ Kind = 'container'; Target = $r.Container; Action = $r.Action; Error = $r.Error }
    })

    if ($hadHosts) {
        $results += [pscustomobject]@{
            Kind   = 'known_hosts'
            Target = $script:KnownHosts
            Action = if (Test-Path -LiteralPath $script:KnownHosts) { 'left in place' } else { 'removed' }
            Error  = $null
        }
    }

    $results += @(foreach ($v in $volumes) {
        if (-not $PSCmdlet.ShouldProcess($v, 'Remove volume')) { continue }
        $action = 'removed'; $problem = $null
        Write-Host "  removing volume $v" -ForegroundColor DarkGray
        $out = docker volume remove $v 2>&1
        if ($LASTEXITCODE -ne 0) {
            # Almost always "volume is in use": a container outside this
            # module's reach still references it. Reported, never forced -
            # there is no --force that would make it safe.
            $action = 'failed'; $problem = ($out | Out-String).Trim()
            Write-Warning "volume ${v}: $problem"
        }
        [pscustomobject]@{ Kind = 'volume'; Target = $v; Action = $action; Error = $problem }
    })

    $results += @(foreach ($i in $images) {
        if (-not $PSCmdlet.ShouldProcess($i.Reference, 'Remove image')) { continue }
        $action = 'removed'; $problem = $null
        Write-Host "  removing image $($i.Reference)" -ForegroundColor DarkGray
        # --force because a tag is removable while a stopped container from a
        # foreign project still references the image; without it one such
        # container leaves the whole repository behind.
        $out = docker image remove --force $i.Reference 2>&1
        if ($LASTEXITCODE -ne 0) {
            $action = 'failed'; $problem = ($out | Out-String).Trim()
            Write-Warning "image $($i.Reference): $problem"
        }
        [pscustomobject]@{ Kind = 'image'; Target = $i.Reference; Action = $action; Error = $problem }
    })

    if (-not $WhatIfPreference) {
        $gone   = @($results | Where-Object { $_.Action -in @('removed','stopped') }).Count
        $failed = @($results | Where-Object { $_.Action -eq 'failed' }).Count
        $tail   = if ($failed) { ", $failed failed" } else { '' }
        Write-Host "nukecoder: $gone object(s) removed$tail" -ForegroundColor $(
            if ($failed) { 'Yellow' } else { 'Green' })
        Write-Host '  next: coder (it pulls the image again)' -ForegroundColor DarkGray
    }

    if ($PassThru) { $results }
}

# ------------------------------------------------------------------ splash --
# The host-side greeting, printed by the module at the end of Import-Module.
#
# The container has its own splash (coder-banner, in the image) and this is
# deliberately NOT that one. coder-banner reports a live toolchain into an SSH
# session, so it probes versions and caches them; this side may not even have an
# image yet, so it teaches the four commands that get you one. What the two
# share is the idea: the first thing printed tells you what to type next.

# The wordmark, one base64 row per entry, decoded at import. Round trip, both
# directions - the art is edited as plain text and re-encoded, never by hand:
#
#   $rows | % { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($_)) }
#   $script:SplashLogoEncoded | % { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($_)) }
$script:SplashLogoEncoded = @(
    'IC5kODg4OGIuICAgLmQ4ODg4OGIuICA4ODg4ODg4Yi4gIDg4ODg4ODg4ODggODg4ODg4OGIu',
    'ZDg4UCAgWTg4YiBkODhQIiAiWTg4YiA4ODggICJZODhiIDg4OCAgICAgICAgODg4ICAgWTg4Yg==',
    'ODg4ICAgIDg4OCA4ODggICAgIDg4OCA4ODggICAgODg4IDg4OCAgICAgICAgODg4ICAgIDg4OA==',
    'ODg4ICAgICAgICA4ODggICAgIDg4OCA4ODggICAgODg4IDg4ODg4ODggICAgODg4ICAgZDg4UA==',
    'ODg4ICAgICAgICA4ODggICAgIDg4OCA4ODggICAgODg4IDg4OCAgICAgICAgODg4ODg4OFAi',
    'ODg4ICAgIDg4OCA4ODggICAgIDg4OCA4ODggICAgODg4IDg4OCAgICAgICAgODg4IFQ4OGI=',
    'WTg4YiAgZDg4UCBZODhiLiAuZDg4UCA4ODggIC5kODhQIDg4OCAgICAgICAgODg4ICBUODhi',
    'ICJZODg4OFAiICAgIlk4ODg4OFAiICA4ODg4ODg4UCIgIDg4ODg4ODg4ODggODg4ICAgVDg4Yg=='
)

# A bad entry must not fail the import - the greeting is not worth that - so a
# failed decode leaves the logo empty and Show-CoderSplash falls back to the
# compact wordmark it already draws for a narrow terminal.
$script:SplashLogo = @()
try {
    $script:SplashLogo = @($script:SplashLogoEncoded | ForEach-Object {
        [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($_))
    })
} catch {
    $script:SplashLogo = @()
}

# Amber at the top bleeding to cyan at the bottom, the same sweep coder-banner
# paints in 24-bit colour, mapped onto the sixteen console colours every host
# agrees on. One entry per logo row - the two are indexed together.
$script:SplashGradient = @('Yellow','Yellow','DarkYellow','Red',
                           'Magenta','Magenta','Cyan','DarkCyan')

# The getting-started roster. Label and blurb are separate so the columns line
# up whatever the longest label happens to be.
$script:SplashCommands = @(
    @{ Cmd = 'coder';             Text = "💻 - start this folder's container and open a shell in it" },
    @{ Cmd = 'coder pull';        Text = '💻 - fetch the newest image every container starts from' },
    @{ Cmd = 'coder upgrade';     Text = '💻 - fetch it and move every container onto it - asks y/n' },
    @{ Cmd = 'coder list';        Text = '💻 - every managed container, with its port and project folder' },
    @{ Cmd = 'killcoder';         Text = '🔪 - stop every managed container, leaving them on disk' },
    @{ Cmd = 'killcoder -Remove'; Text = '🔪 - stop and delete them; the shared volumes survive' },
    @{ Cmd = 'nukecoder';         Text = '💣 - delete the volumes and image too, but keep coder-config (harness profile, settings) - warns, then asks y/n' },
    @{ Cmd = 'nukecoder -RemoveConfig'; Text = '💣 - the same, but remove coder-config' }
)

# ModuleVersion lives in exactly ONE place, posh-codeWrapper.psd1, and the
# splash reads it from there rather than restating it - a wordmark advertising a
# version the manifest does not claim is worse than printing no version at all.
#
# Read once, here, rather than per splash: Import-PowerShellDataFile parses a
# manifest as data and never executes it, but it is still file I/O, and a
# greeting is the last place to pay for it. $script:Manifest is resolved from
# $PSScriptRoot, so this finds the version whichever way the module was imported
# - including the .psm1 directly, where the module object reports none at all.
$script:ManifestVersion = $null
try {
    if (Test-Path -LiteralPath $script:Manifest) {
        $script:ManifestVersion = (Import-PowerShellDataFile -LiteralPath $script:Manifest).ModuleVersion
    }
} catch {
    # A module copied away from its manifest still has to import and still has
    # to greet. The splash simply drops the version in that case.
}

function Test-CoderSplashWanted {
    <#
    .SYNOPSIS
        Whether importing the module should greet the caller.
    .DESCRIPTION
        Gates the AUTOMATIC splash only. Calling Show-CoderSplash by hand always
        prints: somebody who typed the command asked for it.

        Silent for anyone who did not ask - a script capturing output, an
        automation host, a -NonInteractive shell - and for anyone who opted out.
        CODER_NO_BANNER is honoured beside CODER_NO_SPLASH because it is what
        the container side already reads, so one setting silences both halves.
    #>
    if ($env:CODER_NO_SPLASH -or $env:CODER_NO_BANNER) { return $false }
    if (-not [Environment]::UserInteractive) { return $false }

    # Redirected output is a pipeline or a transcript, never a person.
    try { if ([Console]::IsOutputRedirected) { return $false } } catch { }

    foreach ($a in [Environment]::GetCommandLineArgs()) {
        if ($a -like '-noni*' -or $a -like '/noni*') { return $false }
    }
    return $true
}

function Show-CoderSplash {
    <#
    .SYNOPSIS
        Prints the CODER wordmark and the commands worth knowing first.
    .DESCRIPTION
        Degrades on width the way coder-banner does: under 62 columns - four
        narrower than the wordmark and its indent need - the
        wordmark is dropped rather than wrapped, because a splash that corrupts
        the scrollback is worse than no splash at all. The command roster is
        never dropped - it is the entire point of printing anything.
    #>
    [CmdletBinding()]
    param()

    # RawUI is absent in some hosts and throws in others; 80 is the safe floor.
    $width = 0
    try { $width = [int]$Host.UI.RawUI.WindowSize.Width } catch { $width = 0 }
    if ($width -le 0) { $width = 80 }

    $version = if ($script:ManifestVersion) { "  v$($script:ManifestVersion)" } else { '' }

    Write-Host ''
    if ($width -ge 62 -and $script:SplashLogo.Count -gt 0) {
        for ($i = 0; $i -lt $script:SplashLogo.Count; $i++) {
            # Modulo: an index error here would be a failed import.
            $colour = $script:SplashGradient[$i % $script:SplashGradient.Count]
            Write-Host "  $($script:SplashLogo[$i])" -ForegroundColor $colour
        }
    } else {
        Write-Host '  == C O D E R ==' -ForegroundColor Yellow
    }

    Write-Host "`n$version`n  C O N T A I N E R I Z E D    D E V    E N V I R O N M E N T" -ForegroundColor DarkCyan
    Write-Host '  ' -NoNewline
    for ($i=0;$i-le78;$i++){Write-Host '-' -ForegroundColor DarkCyan -NoNewline}
    Write-Host ""

    $pad = ($script:SplashCommands.Cmd | Measure-Object -Property Length -Maximum).Maximum
    foreach ($c in $script:SplashCommands) {
        Write-Host "  " -NoNewline
        Write-Host $c.Cmd.PadRight($pad) -ForegroundColor Yellow -NoNewline
        Write-Host "   $($c.Text)" -ForegroundColor DarkGray
    }

    Write-Host "`n  Get-Help coder -Full lists every subcommand." -ForegroundColor DarkGray
    Write-Host "`n  FIRST TIME HERE? Run " -ForegroundColor Cyan -NoNewline
    Write-Host " coder " -BackgroundColor Red -ForegroundColor Black -NoNewline
    Write-HOst " in a project folder - it pulls the image and starts your first instance, enjoy!  `n" -ForegroundColor Cyan
}

Set-Alias -Name coder -Value Invoke-Coder
Set-Alias -Name killcoder -Value Stop-Coder
Set-Alias -Name nukecoder -Value Remove-Coder
Export-ModuleMember -Function Invoke-Coder, Get-CoderKey, Get-CoderContainer, Stop-Coder, Remove-Coder `
                    -Alias coder, killcoder, nukecoder
if (Test-CoderSplashWanted) { Show-CoderSplash }

