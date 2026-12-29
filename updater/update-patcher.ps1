# update-patcher.ps1 - the update helper for the offline-patched Prism
# Launcher build on Windows.
#
# This script is NOT part of the launcher. The patched launcher contains
# exactly the four published patches and nothing else - no updater, no
# phone-home - and that is a promise, not an accident: this helper lives
# outside the exe and does, by hand, what a user could do by hand:
# download the newest patched build from a repository's Releases, check
# it against checksums.txt, back the old file up, and swap it in.
#
# Modes:
#   apply          interactive update (the default; run by update-prism.cmd);
#                  asks Update / Cancel / Skip this Update; -Yes skips the
#                  questions and installs even a skipped version
#   launch         check for a newer patched build, ask Update / Cancel /
#                  Skip this Update when one exists, then start Prism
#                  (the mode the launch shortcut runs)
#   auto           non-interactive: update when needed, silent when current
#                  (the mode the optional background task runs)
#   check          report only: installed version vs. latest release
#   enable-check   set up the optional daily background check (Task Scheduler)
#   disable-check  remove the background task again
#   enable-launch  retarget the existing Prism Launcher shortcuts so they run
#                  the launch check before Prism starts; if none exist, create
#                  the "Prism Launcher (patched)" shortcuts instead
#   disable-launch restore the original shortcuts (and remove fallbacks)
#   status         show what is installed and what the background task is
#
# The source repository is baked in per release (the repo the asset came
# from). Override once with -Repo owner/name. It talks to GitHub only:
# release pages and download servers of that repository, plus GitHub's
# rate-limit check and, when the Windows updater would hit that limit,
# Prism's official Windows installer from the upstream repository.
#
# The helper also turns off Prism's own automatic update check in
# prismlauncher_update.cfg, because patched builds update through this
# helper and Prism's check calls GitHub's rate-limited API. Prism's manual
# Check for Updates menu still works.
#
# Files:
#   .update-patcher.json  - marker written next to the installed exe; its
#                           ignored field records a version the user chose
#                           to skip (a newer release asks again)
#   *.bak-<timestamp>[-N] - backups; they accumulate, delete old ones by hand
#   shortcuts.json        - Windows enable-launch: which shortcuts were
#                           retargeted; originals live in shortcut-backups/
#
# Runs on Windows PowerShell 5.1 and pwsh.

param(
    [Parameter(Position = 0)]
    [string]$Mode = 'apply',
    [string]$Repo = '{{SOURCE_REPO}}',
    [string]$Dir = '',
    [string]$SourceDir = '',
    [string]$PrismArgs = '',
    [switch]$Yes,
    [switch]$NoStart,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Rest = @()
)

$ErrorActionPreference = 'Stop'

$MarkerName    = '.update-patcher.json'
$InstalledName = 'prismlauncher.exe'
$AssetName     = 'PrismLauncher.exe'
$TaskName      = 'PrismLauncher Patch Updater'
$StableDir     = Join-Path $env:LOCALAPPDATA 'PrismPatcher'
$BkLog         = Join-Path $StableDir 'update-check.log'
$ShortcutBackupDir = Join-Path $StableDir 'shortcut-backups'
$ShortcutManifest  = Join-Path $StableDir 'shortcuts.json'

# ---------------------------------------------------------------- helpers ----

# Info and Warn write straight to the process stdout. Write-Host rides the
# console host and did not survive every capture chain (run #34: the helper
# ran silent under CI's pwsh 7 -> Windows PowerShell 5.1 redirected pipes).
# The hidden scheduled task prints to nowhere either way; a captured run
# sees every line.
function Info([string]$m) { try { [Console]::Out.WriteLine($m) } catch { } }
function Warn([string]$m) { try { [Console]::Out.WriteLine("  note: " + $m) } catch { } }
function Die([string]$m)  { throw $m }

function Get-FileSha([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Compare-PrismTags([string]$A, [string]$B) {
    # Numeric per-component tag compare ("11.1.1" vs "11.2.0"). Returns -1, 0, 1.
    # Missing or non-numeric components read as 0; an unknown version sorts oldest.
    # Parsed into lists named nothing like the parameters: PowerShell variable
    # names ignore case, so an assignment to $a lands in the [string]$A
    # parameter slot, whose type constraint then flattened the parsed array
    # back into one flat string ("11 1 0"). Count read 1, the loop ran once
    # over two chars, and the answer was 0 for every pair (run #36: an
    # outdated install read as current; every red Windows check traces to
    # that one number).
    $na = New-Object System.Collections.Generic.List[int]
    $nb = New-Object System.Collections.Generic.List[int]
    foreach ($part in (([string]$A).Trim() -replace '^v', '').Split('.')) {
        $num = $part -replace '[^0-9].*$', ''
        if ($num -ne '') { $na.Add([int]$num) } else { $na.Add(0) }
    }
    foreach ($part in (([string]$B).Trim() -replace '^v', '').Split('.')) {
        $num = $part -replace '[^0-9].*$', ''
        if ($num -ne '') { $nb.Add([int]$num) } else { $nb.Add(0) }
    }
    $n = [Math]::Max($na.Count, $nb.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $x = 0
        $y = 0
        if ($i -lt $na.Count) { $x = $na[$i] }
        if ($i -lt $nb.Count) { $y = $nb[$i] }
        if ($x -lt $y) { return -1 }
        if ($x -gt $y) { return 1 }
    }
    return 0
}

function Read-Checksums([string]$Path) {
    # checksums.txt lines: "SHA256  <hash>  <name>"
    $map = @{}
    foreach ($line in (Get-Content -LiteralPath $Path)) {
        if ($line -match '^SHA256\s+([0-9a-fA-F]{64})\s+(.+)$') {
            $map[$Matches[2].Trim()] = $Matches[1].ToLowerInvariant()
        }
    }
    if ($map.Count -eq 0) { Die "checksums.txt at $Path has no readable entries" }
    return $map
}

function Get-LatestReleaseTag([string]$RepoPath) {
    # The releases/latest page redirects to releases/tag/<tag> without using
    # GitHub's API, so an exhausted API budget cannot block the update check.
    $url = 'https://github.com/' + $RepoPath + '/releases/latest'
    $final = ''
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($curl) {
        try {
            $target = & curl.exe -fsSIL --connect-timeout 5 --max-time 15 -o NUL -w '%{url_effective}' $url 2>$null
            if ($LASTEXITCODE -eq 0 -and $target) {
                $final = [string]($target | Select-Object -First 1)
            }
        }
        catch { $final = '' }
    }
    if (-not $final) {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -Headers @{ 'User-Agent' = 'prism-patch-update-helper' } -TimeoutSec 15
            $base = $resp.BaseResponse
            if ($base) {
                if ($base.PSObject.Properties['ResponseUri'] -and $base.ResponseUri) {
                    $final = [string]$base.ResponseUri.AbsoluteUri
                }
                elseif ($base.PSObject.Properties['RequestMessage'] -and $base.RequestMessage -and $base.RequestMessage.RequestUri) {
                    $final = [string]$base.RequestMessage.RequestUri.AbsoluteUri
                }
            }
        }
        catch { $final = '' }
    }
    if ($final -match '/releases/tag/([^?#]+?)/?$') {
        return [Uri]::UnescapeDataString($Matches[1])
    }
    Die ("could not read the latest release tag for " + $RepoPath + " from GitHub (no release published, or no network)")
}

function Get-ReleaseInfo {
    # Returns @{ tag; body; assets (name -> source path or download URL) }.
    # The body is empty for live releases now that the check avoids GitHub's
    # API; apply prints a link to the release page instead. With -SourceDir
    # the "release" is a local directory holding the assets, a checksums.txt
    # and a tag.txt - used by the kit's self-test and rigs.
    if ($SourceDir) {
        if (-not (Test-Path -LiteralPath $SourceDir)) { Die "SourceDir not found: $SourceDir" }
        $tagFile = Join-Path $SourceDir 'tag.txt'
        if (-not (Test-Path -LiteralPath $tagFile)) { Die "tag.txt missing in $SourceDir" }
        $tag = ([string](Get-Content -LiteralPath $tagFile -Raw)).Trim()
        $assets = @{}
        Get-ChildItem -LiteralPath $SourceDir -File | ForEach-Object {
            if ($_.Name -ne 'tag.txt') { $assets[$_.Name] = $_.FullName }
        }
        return @{ tag = $tag; body = ''; assets = $assets }
    }
    if ($Repo -match '\{\{' -or [string]::IsNullOrWhiteSpace($Repo)) {
        Die (@(
            'This copy of the helper is not configured with a source repository.',
            'Download update-patcher.ps1 from the Releases page of a',
            'PrismLauncherOfflinePatch repository - the release-page copy carries',
            'its source already - or pass it once with -Repo owner/name.'
        ) -join "`n")
    }
    $repoPath = $Repo.Trim().Trim('/')
    $tag = Get-LatestReleaseTag $repoPath
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $encTag = [Uri]::EscapeDataString($tag)
    $base = 'https://github.com/' + $repoPath + '/releases/download/' + $encTag + '/'
    $assets = @{}
    $assets[$AssetName] = $base + $AssetName
    $assets['checksums.txt'] = $base + 'checksums.txt'
    return @{ tag = $tag; body = ''; assets = $assets }
}

function Invoke-AssetDownload([string]$Source, [string]$OutFile) {
    # $Source is a URL (real releases) or a local path (test mode).
    if ($Source -notmatch '^https?://') {
        Copy-Item -LiteralPath $Source -Destination $OutFile -Force
        return
    }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'   # curl chatters on stderr; 5.1 trap
    try {
        $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
        if ($curl) {
            & curl.exe -fsSL --retry 3 -o $OutFile $Source
            if ($LASTEXITCODE -ne 0) { Die "download failed (curl exit $LASTEXITCODE): $Source" }
        }
        else {
            $ProgressPreference = 'SilentlyContinue'
            Invoke-WebRequest -Uri $Source -OutFile $OutFile -UserAgent 'prism-patch-update-helper'
            if (-not (Test-Path -LiteralPath $OutFile)) { Die "download produced no file: $Source" }
        }
    }
    finally { $ErrorActionPreference = $prevEap }
}

function Show-Toast([string]$Title, [string]$Body) {
    # Best-effort Windows toast; never fatal, log-only when unavailable.
    try {
        [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $xml = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent([Windows.UI.Notifications.ToastTemplateType]::ToastText02)
        $t1 = $xml.GetElementsByTagName('text').Item(0); $t1.AppendChild($xml.CreateTextNode($Title)) | Out-Null
        $t2 = $xml.GetElementsByTagName('text').Item(1); $t2.AppendChild($xml.CreateTextNode($Body)) | Out-Null
        $toast = [Windows.UI.Notifications.ToastNotification]::new($xml)
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('Prism Launcher (patched)').Show($toast)
    }
    catch {
        Info ("  (no toast: " + $_.Exception.Message + ")")
    }
}

function Show-ErrorBox([string]$Title, [string]$Message) {
    # A failure the user must see (a chosen update could not be installed).
    # In CI, or when there is no desktop, it goes to the log instead of
    # blocking a hidden run.
    try {
        if ($env:CI -or -not [Environment]::UserInteractive) {
            Warn $Message
            return
        }
        Add-Type -AssemblyName System.Windows.Forms
        [void][System.Windows.Forms.MessageBox]::Show($Message, $Title,
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
    }
    catch { Warn $Message }
}

function ConvertTo-QuotedArgument([string]$Value) {
    # Quote one string the way Windows command lines expect, so a shortcut
    # argument containing spaces or quotes reaches the helper as one value.
    if ($Value -eq '') { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bs = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq '\') { $bs++; continue }
        if ($ch -eq '"') {
            [void]$sb.Append('\' * (($bs * 2) + 1))
            [void]$sb.Append('"')
            $bs = 0
            continue
        }
        if ($bs -gt 0) { [void]$sb.Append('\' * $bs); $bs = 0 }
        [void]$sb.Append($ch)
    }
    if ($bs -gt 0) { [void]$sb.Append('\' * ($bs * 2)) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Start-Prism([string]$DirPath, [string]$Arguments) {
    # Starts the launcher from its own folder. The launch check runs before
    # this, so the file on disk is the newest one the user agreed to.
    $exePath = Join-Path $DirPath $InstalledName
    if (-not [string]::IsNullOrEmpty($Arguments)) {
        Start-Process -FilePath $exePath -WorkingDirectory $DirPath -ArgumentList $Arguments
    }
    else {
        Start-Process -FilePath $exePath -WorkingDirectory $DirPath
    }
}

function Get-PrismDataDir([string]$DirPath, [string]$Arguments) {
    # Mirrors Prism's own data-folder choice on Windows: --dir/-d on the
    # command line, then PRISMLAUNCHER_DATA_DIR, then a portable UserData
    # folder or portable.txt beside the exe, then %APPDATA%\PrismLauncher.
    $dataArg = ''
    if (-not [string]::IsNullOrEmpty($Arguments)) {
        $opts = [Text.RegularExpressions.RegexOptions]::IgnoreCase
        $patterns = @(
            '(?:^|\s)--dir(?:=|\s+)(?:"([^"]+)"|''([^'']+)''|(\S+))',
            '(?:^|\s)-d(?:\s+|=)(?:"([^"]+)"|''([^'']+)''|(\S+))'
        )
        foreach ($pat in $patterns) {
            $m = [regex]::Match($Arguments, $pat, $opts)
            if ($m.Success) {
                foreach ($g in 1..3) {
                    if ($m.Groups[$g].Success -and $m.Groups[$g].Value) {
                        $dataArg = $m.Groups[$g].Value
                        break
                    }
                }
                if ($dataArg) { break }
            }
        }
    }
    if ($dataArg) {
        $expanded = [Environment]::ExpandEnvironmentVariables($dataArg)
        if (-not [IO.Path]::IsPathRooted($expanded)) { $expanded = Join-Path $DirPath $expanded }
        try { return [IO.Path]::GetFullPath($expanded) } catch { }
    }
    if ($env:PRISMLAUNCHER_DATA_DIR) {
        $expanded = [Environment]::ExpandEnvironmentVariables([string]$env:PRISMLAUNCHER_DATA_DIR)
        if (-not [IO.Path]::IsPathRooted($expanded)) { $expanded = Join-Path $DirPath $expanded }
        try { return [IO.Path]::GetFullPath($expanded) } catch { }
    }
    $userData = Join-Path $DirPath 'UserData'
    if (Test-Path -LiteralPath $userData -PathType Container) {
        try { return [IO.Path]::GetFullPath($userData) } catch { }
    }
    if (Test-Path -LiteralPath (Join-Path $DirPath 'portable.txt')) {
        try { return [IO.Path]::GetFullPath($DirPath) } catch { }
    }
    $appData = $env:APPDATA
    if (-not $appData) { $appData = [Environment]::GetFolderPath('ApplicationData') }
    if ($appData) {
        try { return [IO.Path]::GetFullPath((Join-Path $appData 'PrismLauncher')) } catch { }
    }
    return ''
}

function Disable-PrismAutoUpdateCheck([string]$DirPath, [string]$Arguments) {
    # Prism's own daily check starts prismlauncher_updater.exe --check-only,
    # which calls GitHub's unauthenticated API and pops an error once the
    # hourly budget is spent. Patched builds update through this helper, so
    # turn off only that automatic check in Prism's own settings file and
    # leave every other key and section untouched. Prism still checks on
    # launch when update_interval is 0 ("On Launch"), even with auto_check
    # false, so a zero interval moves to the default day. A write is
    # best-effort: never block a launch or update over it.
    try {
        $dataDir = Get-PrismDataDir $DirPath $Arguments
        if (-not $dataDir) { return }
        $cfg = Join-Path $dataDir 'prismlauncher_update.cfg'
        $hadFile = Test-Path -LiteralPath $cfg
        $lines = @()
        if ($hadFile) { $lines = @(Get-Content -LiteralPath $cfg) }
        $out = New-Object System.Collections.Generic.List[string]
        $inGeneral = $false
        $sawGeneral = $false
        $sawKey = $false
        $changed = $false
        foreach ($line in $lines) {
            $trim = $line.Trim()
            if ($trim -match '^\[(.+)\]$') {
                if ($inGeneral -and -not $sawKey) {
                    [void]$out.Add('auto_check=false')
                    $sawKey = $true
                    $changed = $true
                }
                $inGeneral = ($Matches[1] -ieq 'General')
                if ($inGeneral) { $sawGeneral = $true }
                [void]$out.Add($line)
                continue
            }
            if ($inGeneral -and $trim -match '^auto_check\s*=') {
                if (-not $sawKey) {
                    if ($trim -notmatch '^auto_check\s*=\s*false\s*$') { $changed = $true }
                    [void]$out.Add('auto_check=false')
                    $sawKey = $true
                }
                else {
                    $changed = $true
                }
                continue
            }
            if ($inGeneral -and $trim -match '^update_interval\s*=\s*(.*)$') {
                $iv = 0
                if ([int]::TryParse($Matches[1].Trim(), [ref]$iv) -and $iv -eq 0) {
                    [void]$out.Add('update_interval=86400')
                    $changed = $true
                    continue
                }
            }
            [void]$out.Add($line)
        }
        if ($inGeneral -and -not $sawKey) {
            [void]$out.Add('auto_check=false')
            $sawKey = $true
            $changed = $true
        }
        if (-not $sawGeneral) {
            if ($out.Count -gt 0 -and $out[$out.Count - 1] -ne '') { [void]$out.Add('') }
            [void]$out.Add('[General]')
            [void]$out.Add('auto_check=false')
            $changed = $true
        }
        if ($hadFile -and -not $changed) { return }
        if (-not (Test-Path -LiteralPath $dataDir)) {
            New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
        }
        $tmp = $cfg + '.tmp-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
        try {
            [IO.File]::WriteAllText($tmp, (($out -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
            if ($hadFile) {
                [IO.File]::Replace($tmp, $cfg, [NullString]::Value)
            }
            else {
                Move-Item -LiteralPath $tmp -Destination $cfg -Force
            }
        }
        finally {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        }
        Add-Log ("disabled Prism's automatic update check (" + $cfg + ")")
    }
    catch {
        Add-Log ("could not disable Prism's automatic update check: " + $_.Exception.Message)
    }
}

function Get-GitHubCoreRemaining {
    # The official updater fetches GitHub's unauthenticated release list
    # before it downloads anything; that budget is 60 requests an hour per
    # IP and HTTP 403 ends the updater. The rate_limit endpoint itself does
    # not count against the budget. Returns -1 when the check is unknown.
    if ($SourceDir) {
        # -SourceDir is the offline test release; the self-test sets the
        # override to exercise the rate-limited fallback without network.
        if ($env:PRISM_PATCHER_TEST_CORE_REMAINING) {
            try { return [int]$env:PRISM_PATCHER_TEST_CORE_REMAINING } catch { return -1 }
        }
        return -1
    }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $r = Invoke-RestMethod -Uri 'https://api.github.com/rate_limit' -Headers @{ 'User-Agent' = 'prism-patch-update-helper' } -TimeoutSec 6
        if ($r -and $r.resources -and $r.resources.core) {
            return [int]$r.resources.core.remaining
        }
    }
    catch { }
    return -1
}

function Test-PortableInstall([string]$DirPath) {
    # The official updater treats a portable.txt file or a UserData folder
    # beside the exe as a portable install; an installer cannot update one.
    if (Test-Path -LiteralPath (Join-Path $DirPath 'portable.txt')) { return $true }
    if (Test-Path -LiteralPath (Join-Path $DirPath 'UserData') -PathType Container) { return $true }
    return $false
}

function Get-OfficialInstallerSource([string]$Tag) {
    # The self-test can put a stand-in installer in its local test release
    # folder, so the fallback runs without network or a real setup.
    if ($SourceDir) {
        $local = Join-Path $SourceDir ('PrismLauncher-Windows-MSVC-Setup-' + $Tag + '.exe')
        if (Test-Path -LiteralPath $local) { return $local }
        Die ("official installer for " + $Tag + " not found in SourceDir")
    }
    $encTag = [Uri]::EscapeDataString($Tag)
    return ('https://github.com/PrismLauncher/PrismLauncher/releases/download/' + $encTag + '/PrismLauncher-Windows-MSVC-Setup-' + $Tag + '.exe')
}

function Invoke-OfficialInstaller([string]$Source, [string]$Tag, [string]$DirPath) {
    $installer = $Source
    if ($Source -match '^https?://') {
        $safeTag = ($Tag -replace '[^A-Za-z0-9._-]', '_')
        $unique = [guid]::NewGuid().ToString('N').Substring(0, 8)
        $installer = Join-Path ([IO.Path]::GetTempPath()) ('PrismLauncher-Windows-MSVC-Setup-' + $safeTag + '-' + $unique + '.exe')
        Info ("  downloading Prism's official installer for " + $Tag + " ...")
        try {
            Invoke-AssetDownload $Source $installer
            $item = Get-Item -LiteralPath $installer -ErrorAction Stop
            if ($item.Length -lt 2) { throw ("the downloaded official installer is empty: " + $Source) }
            $stream = [IO.File]::OpenRead($installer)
            try {
                $b1 = $stream.ReadByte()
                $b2 = $stream.ReadByte()
            }
            finally { $stream.Dispose() }
            if ($b1 -ne 0x4D -or $b2 -ne 0x5A) {
                throw ("the download was not a Windows program: " + $Source)
            }
        }
        catch {
            Remove-Item -LiteralPath $installer -Force -ErrorAction SilentlyContinue
            throw
        }
    }
    # The NSIS installer accepts /D=<folder> (unquoted, last argument) so the
    # official update lands on the same install even if its registry key is
    # missing; the GUI still lets the user confirm the destination.
    Start-Process -FilePath $installer -WorkingDirectory (Split-Path -Parent $installer) -ArgumentList ('/D=' + $DirPath) | Out-Null
    return $installer
}

function Start-OfficialUpdater([string]$DirPath, [string]$Tag) {
    # A Windows version jump cannot be done by swapping only the exe: the
    # Qt runtime files have to move first, and Prism's official updater owns
    # them. Hand the jump off to that updater with the matching tag (both
    # the 11.0.0 and newer updaters know --install-version); the patched exe
    # is offered again on the next launch.
    #
    # The updater pages through the repo's releases in blocks of 30 using
    # unauthenticated GitHub API calls; GitHub answers HTTP 403 once the
    # hourly per-IP budget is spent. With fewer than 5 requests left the
    # updater can run out mid-list, so download and run Prism's official
    # Windows installer for the same tag instead: it is still the official
    # update, and the helper itself never swaps the exe or touches the
    # marker. Portable copies need the updater itself, so they get a message.
    $remaining = Get-GitHubCoreRemaining
    if ($remaining -ge 0 -and $remaining -lt 5) {
        if (Test-PortableInstall $DirPath) {
            Die ("GitHub's API rate limit is too low on this network for Prism's official updater to check for " + $Tag + ". Wait an hour or switch networks and try again; a portable copy needs the updater itself.")
        }
        $source = Get-OfficialInstallerSource $Tag
        $installer = Invoke-OfficialInstaller $source $Tag $DirPath
        Add-Log ("launch: " + $Tag + " version jump - GitHub API rate limit too low (" + $remaining + " left), opened Prism's official installer (" + $installer + ")")
        return 'installer'
    }
    $updater = Join-Path $DirPath 'prismlauncher_updater.exe'
    if (-not (Test-Path -LiteralPath $updater)) {
        Die ("prismlauncher_updater.exe was not found in " + $DirPath)
    }
    $argLine = '--install-version ' + (ConvertTo-QuotedArgument $Tag)
    Start-Process -FilePath $updater -WorkingDirectory $DirPath -ArgumentList $argLine
    Add-Log ("launch: " + $Tag + " version jump - opened Prism's official updater (" + $argLine + ")")
    return 'updater'
}

function Test-LauncherRunning {
    return [bool](Get-Process -Name 'prismlauncher' -ErrorAction SilentlyContinue)
}

function Get-UpdateChoice([string]$Title, [string]$Message, [switch]$DialogOnly) {
    # The interactive question with three answers:
    #   update - fetch, verify and swap now
    #   cancel - do nothing until the next check
    #   ignore - record this exact version so it stops being suggested
    #            (a newer version asks again)
    # A windowed dialog first, the terminal as fallback (unless -DialogOnly:
    # a hidden launch has no console to type into), and "cancel" - the
    # answer that changes nothing - whenever no question can be asked at
    # all (a service session, the self-test's CI runners). Never hangs.
    try {
        if ($env:CI -or -not [Environment]::UserInteractive) { return 'cancel' }
    }
    catch { return 'cancel' }
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        $form = New-Object System.Windows.Forms.Form
        $form.Text = $Title
        $lines = [int][Math]::Ceiling(([double]$Message.Length) / 55.0)
        if ($lines -lt 2) { $lines = 2 }
        $labelHeight = $lines * 18
        if ($labelHeight -lt 56) { $labelHeight = 56 }
        $buttonTop = 12 + $labelHeight + 14
        $form.ClientSize = New-Object System.Drawing.Size(430, ($buttonTop + 42))
        $form.StartPosition = 'CenterScreen'
        $form.FormBorderStyle = 'FixedDialog'
        $form.MaximizeBox = $false
        $form.TopMost = $true
        $label = New-Object System.Windows.Forms.Label
        $label.Text = $Message
        $label.Location = New-Object System.Drawing.Point(12, 12)
        $label.Size = New-Object System.Drawing.Size(406, $labelHeight)
        $form.Controls.Add($label)
        $bUpdate = New-Object System.Windows.Forms.Button
        $bUpdate.Text = 'Update'
        $bUpdate.Location = New-Object System.Drawing.Point(12, $buttonTop)
        $bUpdate.Size = New-Object System.Drawing.Size(132, 30)
        $bUpdate.DialogResult = [System.Windows.Forms.DialogResult]::Yes
        $form.Controls.Add($bUpdate)
        $bCancel = New-Object System.Windows.Forms.Button
        $bCancel.Text = 'Cancel'
        $bCancel.Location = New-Object System.Drawing.Point(150, $buttonTop)
        $bCancel.Size = New-Object System.Drawing.Size(132, 30)
        $bCancel.DialogResult = [System.Windows.Forms.DialogResult]::No
        $form.Controls.Add($bCancel)
        $bIgnore = New-Object System.Windows.Forms.Button
        $bIgnore.Text = 'Skip this Update'
        $bIgnore.Location = New-Object System.Drawing.Point(288, $buttonTop)
        $bIgnore.Size = New-Object System.Drawing.Size(130, 30)
        # DialogResult.Ignore is the Skip answer; Cancel stays free for the
        # window's close button, which means "start the current version".
        $bIgnore.DialogResult = [System.Windows.Forms.DialogResult]::Ignore
        $form.Controls.Add($bIgnore)
        $form.AcceptButton = $bUpdate
        $form.CancelButton = $bCancel
        # Update is the default: Enter takes it, and it holds the focus so
        # the user can choose either of the other two with Tab or the mouse.
        $form.ActiveControl = $bUpdate
        $bUpdate.Select()
        $r = $form.ShowDialog()
        if ($r -eq [System.Windows.Forms.DialogResult]::Yes) { return 'update' }
        if ($r -eq [System.Windows.Forms.DialogResult]::Ignore) { return 'ignore' }
        return 'cancel'
    }
    catch {
        if ($DialogOnly) { return 'cancel' }
        try {
            $answer = Read-Host ("  " + $Message + " [Enter = update, s = skip this update, anything else = cancel]")
            if ($answer -match '^(s|sk)') { return 'ignore' }
            if ($answer -match '^(n|no|c|ca)') { return 'cancel' }
            return 'update'
        }
        catch { return 'cancel' }
    }
}

function Read-Marker([string]$DirPath) {
    $p = Join-Path $DirPath $MarkerName
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { return Get-Content -LiteralPath $p -Raw | ConvertFrom-Json }
    catch { return $null }
}

function Write-Marker([string]$DirPath, [hashtable]$M) {
    $p = Join-Path $DirPath $MarkerName
    $json = $M | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($p, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))
}

function Add-IgnoreMarker([string]$DirPath, [string]$IgnoredTag) {
    # Records "the user chose to skip this exact version" on the marker,
    # keeping every field it already carries.
    $rec = @{ helper = 'kit-34' }
    $m = Read-Marker $DirPath
    if ($m) {
        foreach ($p in $m.PSObject.Properties) { $rec[$p.Name] = $p.Value }
    }
    $rec['ignored'] = $IgnoredTag
    $rec['ignored_at'] = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    Write-Marker $DirPath $rec
}

function Save-Settings([string]$DirPath) {
    # Records the folder the launcher lives in, so a later launch check (or
    # a background run) does not have to ask again.
    try {
        if (-not (Test-Path -LiteralPath $StableDir)) { New-Item -ItemType Directory -Force -Path $StableDir | Out-Null }
        $s = @{ dir = $DirPath; saved_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } | ConvertTo-Json -Compress
        [IO.File]::WriteAllText((Join-Path $StableDir 'settings.json'), $s + "`n", (New-Object System.Text.UTF8Encoding($false)))
    }
    catch { Warn ("could not save the launcher folder: " + $_.Exception.Message) }
}

function Resolve-InstallDir {
    # The folder holding prismlauncher.exe. -Dir wins; then the helper's
    # recorded setting; then the official installer's default location.
    if ($Dir) {
        if (-not (Test-Path -LiteralPath (Join-Path $Dir $InstalledName))) {
            Die "no $InstalledName in $Dir"
        }
        $resolved = (Resolve-Path -LiteralPath $Dir).Path
        Save-Settings $resolved
        return $resolved
    }
    $settings = $null
    $sp = Join-Path $StableDir 'settings.json'
    if (Test-Path -LiteralPath $sp) {
        try { $settings = Get-Content -LiteralPath $sp -Raw | ConvertFrom-Json } catch { $settings = $null }
    }
    if ($settings -and $settings.dir) {
        if (Test-Path -LiteralPath (Join-Path $settings.dir $InstalledName)) {
            Save-Settings $settings.dir
            return $settings.dir
        }
        Warn "the recorded folder $($settings.dir) no longer holds the launcher"
    }
    $def = Join-Path $env:LOCALAPPDATA 'Programs\PrismLauncher'
    if (Test-Path -LiteralPath (Join-Path $def $InstalledName)) {
        Save-Settings $def
        return $def
    }
    if ($Mode -in @('auto', 'check', 'launch')) {
        Die ("could not find the Prism Launcher folder. Run 'update-prism.cmd' once, " +
             "or pass the folder with -Dir.")
    }
    Info "The launcher's folder was not found in the usual place."
    $user = Read-Host "Paste the full path of your Prism Launcher folder (the one with prismlauncher.exe)"
    if (-not (Test-Path -LiteralPath (Join-Path $user $InstalledName))) {
        Die "no $InstalledName in $user"
    }
    $resolved = (Resolve-Path -LiteralPath $user).Path
    Save-Settings $resolved
    return $resolved
}

function Get-InstalledState([string]$DirPath) {
    # Returns installed tag (or '') plus whether the exe matches the marker.
    $exePath = Join-Path $DirPath $InstalledName
    $marker = Read-Marker $DirPath
    $currentSha = Get-FileSha $exePath
    if ($marker) {
        $intact = ($marker.sha256 -eq $currentSha)
        return @{ tag = [string]$marker.tag; intact = $intact; via = 'marker'; ignored = [string]$marker.ignored }
    }
    return @{ tag = (Get-NativeVersion $DirPath); intact = $false; via = 'file properties'; ignored = '' }
}

function Get-DisplayRef($st, [string]$DirPath) {
    # What to show the user as the installed version: the marker's tag when
    # the exe still matches it, the exe's own version otherwise (after an
    # official update replaced the file, the marker's tag is stale).
    if ($st.intact -and $st.tag) { return [string]$st.tag }
    $native = Get-NativeVersion $DirPath
    if ($native) { return $native }
    return [string]$st.tag
}

function Get-NativeVersion([string]$DirPath) {
    # The exe's own version string (works even after an official update
    # replaced the file and the marker no longer matches). Windows version
    # resources carry a fourth field ("11.1.1.0" upstream); the tag compares
    # work on three-field tags, so a fourth field reads as a newer build and
    # makes the helper wait for the official update about itself (run #33).
    # Trim to the first three fields.
    $exePath = Join-Path $DirPath $InstalledName
    $vi = (Get-Item -LiteralPath $exePath).VersionInfo
    $ver = [string]$vi.ProductVersion
    if (-not $ver) { $ver = [string]$vi.FileVersion }
    $parts = $ver -split '\.'
    if ($parts.Count -gt 3) { $ver = ($parts[0..2]) -join '.' }
    return $ver
}

function Resolve-Action([hashtable]$Release, $st, [string]$DirPath) {
    # The one decision every mode goes through. Returns:
    #   current             - intact install at or above the latest release
    #   wait-newer-official - a newer OFFICIAL version is installed; its patched
    #                         build is not out yet. Touching it would downgrade.
    #   wait-jump           - Windows-only: the new release is a different major-
    #                         minor line than the folder. The Qt runtime files
    #                         must move with the exe, and only the official
    #                         update rights them - so the official update goes
    #                         first, then this helper re-applies the patch.
    #                         The launch check offers Update (opens the local
    #                         official updater, or Prism's official installer
    #                         when GitHub's API rate limit is too low) / Cancel
    #                         / Skip; apply and auto wait without swapping.
    #   update              - safe to fetch and swap
    $newest = $Release.tag
    if ($st.intact -and $st.tag -and ((Compare-PrismTags $st.tag $newest) -ge 0)) { return 'current' }
    $installedRef = $st.tag
    if (-not $st.intact) {
        $native = Get-NativeVersion $DirPath
        if ($native) { $installedRef = $native }
        if ($native -and (Compare-PrismTags $native $newest) -gt 0) {
            return 'wait-newer-official'
        }
    }
    if ($installedRef -and ((Compare-PrismTags $installedRef $newest) -lt 0)) {
        $installedLine = (($installedRef -split '\.')[0..1]) -join '.'
        $newestLine = (($newest -split '\.')[0..1]) -join '.'
        if ($installedLine -ne $newestLine) { return 'wait-jump' }
    }
    return 'update'
}

function Backup-Path([string]$DirPath) {
    # Two updates in the same second still get distinct backups: the name
    # carries a counter when the timestamp path is already taken.
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $base = Join-Path $DirPath ($InstalledName + '.bak-' + $stamp)
    $path = $base
    $n = 1
    while (Test-Path -LiteralPath $path) {
        $path = $base + '-' + $n
        $n++
    }
    return $path
}

function Invoke-Update([hashtable]$Release, [string]$DirPath, [bool]$NonInteractive) {
    $exePath = Join-Path $DirPath $InstalledName
    if (-not $Release.assets.ContainsKey($AssetName)) {
        Die ("this release (" + $Release.tag + ") has no " + $AssetName + " - the copy may not build Windows")
    }
    if (-not $Release.assets.ContainsKey('checksums.txt')) {
        Die ("this release (" + $Release.tag + ") has no checksums.txt - nothing can be verified, nothing was changed")
    }

    $tmp = Join-Path $DirPath (".update-patcher.tmp-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    try {
        Info "  fetching checksums.txt ..."
        Invoke-AssetDownload $Release.assets['checksums.txt'] (Join-Path $tmp 'checksums.txt')
        $sums = Read-Checksums (Join-Path $tmp 'checksums.txt')
        if (-not $sums.ContainsKey($AssetName)) { Die "checksums.txt has no entry for $AssetName" }
        $expected = $sums[$AssetName]

        Info ("  downloading " + $AssetName + " ...")
        Invoke-AssetDownload $Release.assets[$AssetName] (Join-Path $tmp $AssetName)
        $got = Get-FileSha (Join-Path $tmp $AssetName)
        if ($got -ne $expected) {
            Die ("checksum mismatch for " + $AssetName + " - expected " + $expected + ", got " + $got +
                 ". The download is not the published file; nothing was changed.")
        }
        Info "  checksum verified."

        if ($NonInteractive) {
            if (Test-LauncherRunning) {
                Show-Toast 'Prism Launcher (patched)' ("Update to " + $Release.tag + " is ready - close Prism, then run update-prism.cmd")
                Add-Log ("update " + $Release.tag + " deferred: the launcher was running")
                return 'deferred'
            }
        }
        else {
            if (Test-LauncherRunning) {
                Info "  Prism Launcher is running. Close it, then press Enter (Ctrl+C to abort)."
                try { [void](Read-Host "  ready when the launcher is closed") }
                catch { Info "  cancelled; nothing changed."; return 'cancelled' }
            }
            $choice = Get-UpdateChoice 'Prism Launcher (patched)' ("Install " + $Release.tag + " now? The current file is backed up first.")
            if ($choice -eq 'ignore') {
                if (Test-Path -LiteralPath (Join-Path $DirPath $MarkerName)) {
                    Add-IgnoreMarker $DirPath $Release.tag
                    Info ("  " + $Release.tag + " is noted as skipped - it will not be suggested again")
                    Info "  (a newer version still asks; 'apply -Yes' installs it anyway)."
                    Add-Log ("update " + $Release.tag + " skipped (user choice)")
                    return 'ignored'
                }
                Info "  nothing was changed (there is no marker to remember the skip)."
                return 'cancelled'
            }
            if ($choice -ne 'update') { Info "  cancelled; nothing changed."; return 'cancelled' }
        }

        $backup = Backup-Path $DirPath
        Move-Item -LiteralPath $exePath -Destination $backup
        $placed = ''
        try {
            Copy-Item -LiteralPath (Join-Path $tmp $AssetName) -Destination $exePath
            $placed = Get-FileSha $exePath
            if ($placed -ne $expected) {
                throw ("the swapped file does not match the verified checksum - expected " + $expected + ", got " + $placed)
            }
        }
        catch {
            # Put the old exe back before reporting: a failed swap must not
            # leave the folder without a launcher, especially when this ran
            # from the launch shortcut.
            if (Test-Path -LiteralPath $backup) {
                if (Test-Path -LiteralPath $exePath) { Remove-Item -LiteralPath $exePath -Force }
                Move-Item -LiteralPath $backup -Destination $exePath
                Info "  the update failed; the old launcher was put back."
            }
            throw
        }

        $wm = @{
            tag          = $Release.tag
            asset        = $AssetName
            sha256       = $placed
            repo         = $Repo
            installed_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            helper       = 'kit-34'
        }
        # an ignore of an OLDER version carries forward; installing the
        # ignored version itself is what clears it
        $oldMarker = Read-Marker $DirPath
        if ($oldMarker -and $oldMarker.ignored -and ([string]$oldMarker.ignored -ne $Release.tag)) {
            $wm['ignored'] = [string]$oldMarker.ignored
        }
        Write-Marker $DirPath $wm
        Info ("  old exe kept as " + (Split-Path $backup -Leaf))
        Info ("  done - the patched launcher is now " + $Release.tag + ". Start it and check the account picker works.")
        Add-Log ("updated to " + $Release.tag)
        return 'updated'
    }
    finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
    }
}

function Add-Log([string]$Line) {
    try {
        if (-not (Test-Path -LiteralPath $StableDir)) { New-Item -ItemType Directory -Force -Path $StableDir | Out-Null }
        Add-Content -LiteralPath $BkLog -Value ("[" + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + "] " + $Line)
    } catch { }
}

# ------------------------------------------------------------ background ----

function Enable-Check {
    if (-not (Test-Path -LiteralPath $StableDir)) { New-Item -ItemType Directory -Force -Path $StableDir | Out-Null }
    $stableScript = Join-Path $StableDir 'update-patcher.ps1'
    Copy-Item -LiteralPath $PSCommandPath -Destination $stableScript -Force
    # record the folder this machine's launcher lives in, once, so the daily
    # run needs no prompts
    $instDir = Resolve-InstallDir
    $s = @{ dir = $instDir; saved_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } | ConvertTo-Json -Compress
    [IO.File]::WriteAllText((Join-Path $StableDir 'settings.json'), $s + "`n", (New-Object System.Text.UTF8Encoding($false)))

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $stableScript + '" auto')
    $trigger = New-ScheduledTaskTrigger -Daily -At 12:00
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Force | Out-Null
    Add-Log "background check enabled (daily 12:00, catch-up when the machine was off)"
    Info ("Background check is on: a hidden daily task '" + $TaskName + "' runs at 12:00 and")
    Info "catches up after a missed slot. It updates silently when the launcher is closed,"
    Info "stays silent about a version you chose to skip, and only notifies when a"
    Info "swap must wait for you. Everything it does lands in"
    Info ("  " + $BkLog)
    Info "Remove it anytime with update-check-disable.cmd."
}

function Disable-Check {
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($t) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Add-Log "background check disabled"
        Info "Background check removed. The copy of the helper stays in:"
        Info ("  " + $StableDir)
    }
    else {
        Info "Background check is already off; nothing to do."
    }
}

function Get-TaskState {
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($t) { return $t.State }
    return 'not installed'
}

# ------------------------------------------------------------ launch check ----

function Get-PowerShellExe {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path -LiteralPath $ps) { return $ps }
    return (Get-Command powershell.exe -ErrorAction Stop).Source
}

function Get-LegacyLaunchShortcutPaths {
    # The separate "Prism Launcher (patched)" shortcuts made by older
    # helpers; still the fallback when there is no existing shortcut to
    # retarget.
    $paths = New-Object System.Collections.Generic.List[string]
    $desktop = [Environment]::GetFolderPath('Desktop')
    if ($desktop) { $paths.Add((Join-Path $desktop 'Prism Launcher (patched).lnk')) }
    $programs = [Environment]::GetFolderPath('Programs')
    if ($programs) { $paths.Add((Join-Path $programs 'Prism Launcher (patched).lnk')) }
    return @($paths | Select-Object -Unique)
}

function Get-ShortcutSearchRoots {
    $roots = New-Object System.Collections.Generic.List[string]
    $candidates = @()
    foreach ($name in @('Desktop', 'StartMenu')) {
        try {
            $p = [Environment]::GetFolderPath($name)
            if ($p) { $candidates += $p }
        } catch { }
    }
    if ($env:APPDATA) {
        $candidates += (Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar')
    }
    foreach ($p in $candidates) {
        if (-not $p) { continue }
        if (-not (Test-Path -LiteralPath $p)) { continue }
        try { $full = [IO.Path]::GetFullPath($p) } catch { continue }
        $seen = $false
        foreach ($r in $roots) { if ($r -ieq $full) { $seen = $true; break } }
        if (-not $seen) { $roots.Add($full) }
    }
    return @($roots)
}

function Find-PrismShortcutPaths([string]$ExeFullPath) {
    # Existing per-user .lnk files that launch this install's exe directly.
    $found = New-Object System.Collections.Generic.List[string]
    foreach ($root in (Get-ShortcutSearchRoots)) {
        $files = @()
        try { $files = @(Get-ChildItem -LiteralPath $root -Filter '*.lnk' -File -Recurse -ErrorAction SilentlyContinue) } catch { continue }
        if ($files.Count -eq 0) { continue }
        $shell = New-Object -ComObject WScript.Shell
        foreach ($f in $files) {
            try {
                $sc = $shell.CreateShortcut($f.FullName)
                $target = [string]$sc.TargetPath
                if (-not $target) { continue }
                $target = [Environment]::ExpandEnvironmentVariables($target)
                $targetFull = [IO.Path]::GetFullPath($target)
                if ($targetFull -ieq $ExeFullPath) { $found.Add($f.FullName) }
            } catch { }
        }
    }
    return @($found)
}

function Test-ShortcutUsesHelper([string]$Path) {
    try {
        $shell = New-Object -ComObject WScript.Shell
        $sc = $shell.CreateShortcut($Path)
        $leaf = [IO.Path]::GetFileName([string]$sc.TargetPath).ToLowerInvariant()
        if ($leaf -ne 'powershell.exe' -and $leaf -ne 'pwsh.exe') { return $false }
        return ([string]$sc.Arguments -match 'update-patcher\.ps1"?\s+launch\b')
    } catch { return $false }
}

function Save-HelperShortcut([string]$Path, [string]$DirPath, [string]$PsPath, [string]$ArgLine, [string]$ExePath, [string]$IconLocation = '') {
    $shell = New-Object -ComObject WScript.Shell
    $sc = $shell.CreateShortcut($Path)
    $sc.TargetPath = $PsPath
    $sc.Arguments = $ArgLine
    $sc.WorkingDirectory = $DirPath
    if ($IconLocation) { $sc.IconLocation = $IconLocation } else { $sc.IconLocation = ($ExePath + ',0') }
    $sc.Save()
}

function Restore-ShortcutFromEntry($Entry, [string]$Path) {
    # Used only when the original .lnk backup is gone: rebuild the shortcut
    # from the details recorded before it was retargeted.
    $target = [string]$Entry.target
    if (-not $target) { throw "no backup and no original target are recorded" }
    $shell = New-Object -ComObject WScript.Shell
    $sc = $shell.CreateShortcut($Path)
    $sc.TargetPath = $target
    $sc.Arguments = [string]$Entry.args
    if ($Entry.workdir) { $sc.WorkingDirectory = [string]$Entry.workdir }
    if ($Entry.icon) { $sc.IconLocation = [string]$Entry.icon }
    if ($Entry.desc) { $sc.Description = [string]$Entry.desc }
    $sc.Save()
}

function Read-ShortcutManifest {
    if (-not (Test-Path -LiteralPath $ShortcutManifest)) { return @() }
    try {
        $raw = Get-Content -LiteralPath $ShortcutManifest -Raw
        if ([string]::IsNullOrWhiteSpace($raw)) { throw "the file is empty" }
        $parsed = $raw | ConvertFrom-Json
        if ($null -eq $parsed -or $null -eq $parsed.PSObject.Properties['entries'] -or $null -eq $parsed.entries) {
            throw "it has no entries list"
        }
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($e in @($parsed.entries)) {
            if ($null -eq $e) { continue }
            if (-not $e.path) { continue }
            [void]$list.Add(@{
                path    = [string]$e.path
                backup  = [string]$e.backup
                args    = [string]$e.args
                target  = [string]$e.target
                workdir = [string]$e.workdir
                icon    = [string]$e.icon
                desc    = [string]$e.desc
            })
        }
        return $list.ToArray()
    } catch {
        Die ($ShortcutManifest + " could not be read (" + $_.Exception.Message + "). Rename or remove that file, then run this command again; shortcut backups stay in " + $ShortcutBackupDir + ".")
    }
}

function Write-ShortcutManifest($Entries) {
    if (-not (Test-Path -LiteralPath $StableDir)) { New-Item -ItemType Directory -Force -Path $StableDir | Out-Null }
    $items = @()
    foreach ($e in $Entries) {
        if ($null -eq $e) { continue }
        $items += @{
            path    = [string]$e.path
            backup  = [string]$e.backup
            args    = [string]$e.args
            target  = [string]$e.target
            workdir = [string]$e.workdir
            icon    = [string]$e.icon
            desc    = [string]$e.desc
        }
    }
    if ($items.Count -eq 0) {
        if (Test-Path -LiteralPath $ShortcutManifest) {
            Remove-Item -LiteralPath $ShortcutManifest -Force -ErrorAction SilentlyContinue
        }
        return
    }
    $obj = @{ entries = $items }
    $json = ConvertTo-Json -InputObject $obj -Depth 4
    $tmp = $ShortcutManifest + '.tmp-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    try {
        [IO.File]::WriteAllText($tmp, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $ShortcutManifest) {
            [IO.File]::Replace($tmp, $ShortcutManifest, [NullString]::Value)
        }
        else {
            Move-Item -LiteralPath $tmp -Destination $ShortcutManifest -Force
        }
    }
    finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function New-ShortcutBackupPath {
    if (-not (Test-Path -LiteralPath $ShortcutBackupDir)) { New-Item -ItemType Directory -Force -Path $ShortcutBackupDir | Out-Null }
    return (Join-Path $ShortcutBackupDir ('shortcut-' + [guid]::NewGuid().ToString('N').Substring(0, 12) + '.lnk'))
}

function Enable-Launch {
    # Retargets each existing shortcut that points at this install's exe so
    # it runs the hidden launch check first; keeps the shortcut's name,
    # icon and original arguments and stores a copy of the original .lnk
    # for disable-launch. If no such shortcut exists, creates the separate
    # "Prism Launcher (patched)" fallback shortcuts instead.
    if ($env:OS -ne 'Windows_NT') {
        Info "The launch shortcut is a Windows feature; on Linux or macOS run:"
        Info "  update-patcher.sh launch"
        return
    }
    $dir = Resolve-InstallDir
    Disable-PrismAutoUpdateCheck $dir ''
    if (-not (Test-Path -LiteralPath $StableDir)) { New-Item -ItemType Directory -Force -Path $StableDir | Out-Null }
    $stableScript = Join-Path $StableDir 'update-patcher.ps1'
    $srcPath = [IO.Path]::GetFullPath($PSCommandPath)
    $dstPath = [IO.Path]::GetFullPath($stableScript)
    if ($srcPath -ine $dstPath) {
        Copy-Item -LiteralPath $srcPath -Destination $stableScript -Force
    }

    $ps = Get-PowerShellExe
    $exePath = Join-Path $dir $InstalledName
    $exeFull = [IO.Path]::GetFullPath($exePath)
    $baseArgLine = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File ' +
                   (ConvertTo-QuotedArgument $stableScript) +
                   ' launch -Dir ' + (ConvertTo-QuotedArgument $dir)

    $manifest = New-Object System.Collections.Generic.List[object]
    $byPath = @{}
    $linked = 0
    # Refresh shortcuts this helper already retargeted earlier.
    foreach ($e in (Read-ShortcutManifest)) {
        $lnk = [string]$e.path
        if (-not (Test-Path -LiteralPath $lnk)) {
            if ($e.backup -and (Test-Path -LiteralPath $e.backup)) {
                try { Remove-Item -LiteralPath $e.backup -Force -ErrorAction SilentlyContinue } catch { }
            }
            continue
        }
        if (Test-ShortcutUsesHelper $lnk) {
            $argLine = $baseArgLine
            if ($e.args) { $argLine = $argLine + ' -PrismArgs ' + (ConvertTo-QuotedArgument ([string]$e.args)) }
            try {
                Save-HelperShortcut $lnk $dir $ps $argLine $exePath ([string]$e.icon)
            } catch {
                Warn ("could not refresh shortcut " + $lnk + ": " + $_.Exception.Message)
            }
            $linked++
            [void]$manifest.Add($e)
            $byPath[([IO.Path]::GetFullPath($lnk)).ToLowerInvariant()] = $e
        }
        else {
            # Changed outside this helper: drop its stale backup and let the
            # scan below decide whether it points at the exe again.
            if ($e.backup -and (Test-Path -LiteralPath $e.backup)) {
                try { Remove-Item -LiteralPath $e.backup -Force -ErrorAction SilentlyContinue } catch { }
            }
        }
    }

    # Retarget existing shortcuts that launch this installed exe directly.
    foreach ($lnk in (Find-PrismShortcutPaths $exeFull)) {
        $key = ([IO.Path]::GetFullPath($lnk)).ToLowerInvariant()
        if ($byPath.ContainsKey($key)) { continue }
        $origArgs = ''
        $origWorkdir = ''
        $origIcon = ''
        $origDesc = ''
        try {
            $shell = New-Object -ComObject WScript.Shell
            $sc = $shell.CreateShortcut($lnk)
            $origArgs = [string]$sc.Arguments
            $origWorkdir = [string]$sc.WorkingDirectory
            $origIcon = [string]$sc.IconLocation
            $origDesc = [string]$sc.Description
        } catch {
            $origArgs = ''
            $origWorkdir = ''
            $origIcon = ''
            $origDesc = ''
        }
        $backup = $null
        $backupCopied = $false
        try {
            $backup = New-ShortcutBackupPath
            Copy-Item -LiteralPath $lnk -Destination $backup -Force
            $backupCopied = $true
            $argLine = $baseArgLine
            if ($origArgs) { $argLine = $argLine + ' -PrismArgs ' + (ConvertTo-QuotedArgument $origArgs) }
            Save-HelperShortcut $lnk $dir $ps $argLine $exePath $origIcon
            $entry = @{
                path    = $lnk
                backup  = $backup
                args    = $origArgs
                target  = $exeFull
                workdir = $origWorkdir
                icon    = $origIcon
                desc    = $origDesc
            }
            [void]$manifest.Add($entry)
            $byPath[$key] = $entry
            $linked++
            Info ("  retargeted: " + $lnk)
        } catch {
            $failed = $_.Exception.Message
            if ($backupCopied -and $backup -and (Test-Path -LiteralPath $backup)) {
                $reverted = $false
                try {
                    Copy-Item -LiteralPath $backup -Destination $lnk -Force
                    $reverted = $true
                } catch {
                    Warn ("could not restore " + $lnk + " from " + $backup + ": " + $_.Exception.Message)
                }
                if ($reverted) {
                    try { Remove-Item -LiteralPath $backup -Force -ErrorAction Stop }
                    catch { Warn ("could not remove shortcut backup " + $backup + ": " + $_.Exception.Message) }
                }
            }
            Warn ("could not retarget " + $lnk + ": " + $failed)
        }
    }

    Write-ShortcutManifest $manifest

    if ($linked -gt 0) {
        # Separate shortcuts created by older helper versions are replaced
        # by the retargeted existing ones. Keep one the user happened to
        # name "Prism Launcher (patched)" - it is in $byPath and was just
        # retargeted like any other shortcut pointing at the exe.
        foreach ($legacy in (Get-LegacyLaunchShortcutPaths)) {
            if (-not (Test-Path -LiteralPath $legacy)) { continue }
            $legacyKey = ([IO.Path]::GetFullPath($legacy)).ToLowerInvariant()
            if ($byPath.ContainsKey($legacyKey)) { continue }
            if (Test-ShortcutUsesHelper $legacy) {
                try {
                    Remove-Item -LiteralPath $legacy -Force
                    Info ("  removed old helper shortcut: " + $legacy)
                } catch {
                    Warn ("could not remove old helper shortcut " + $legacy + ": " + $_.Exception.Message)
                }
            }
        }
    }

    if ($linked -eq 0) {
        # No existing shortcut to retarget: keep the fallback behavior.
        # A fallback shortcut this helper made is rewritten in place; an
        # unrelated file of that name is left alone.
        $shell = New-Object -ComObject WScript.Shell
        $made = 0
        foreach ($lnk in (Get-LegacyLaunchShortcutPaths)) {
            $parent = Split-Path -Parent $lnk
            if (-not (Test-Path -LiteralPath $parent)) { continue }
            if ((Test-Path -LiteralPath $lnk) -and -not (Test-ShortcutUsesHelper $lnk)) {
                Warn ("not overwriting unrelated shortcut " + $lnk)
                continue
            }
            $sc = $shell.CreateShortcut($lnk)
            $sc.TargetPath = $ps
            $sc.Arguments = $baseArgLine
            $sc.WorkingDirectory = $dir
            $sc.IconLocation = ($exePath + ',0')
            $sc.Description = 'Prism Launcher (patched) - checks for a newer patched build before it starts'
            $sc.Save()
            Info ("  shortcut: " + $lnk)
            $made++
        }
        if ($made -eq 0) { Die "could not find a Desktop or Start Menu folder for the shortcut" }
        Add-Log ("launch check enabled for " + $dir + " (new shortcuts)")
        Info "Launch check is on. Start Prism from 'Prism Launcher (patched)' from now on."
    }
    else {
        Add-Log ("launch check enabled for " + $dir + " (" + $linked + " shortcut(s))")
        Info ("Launch check is on: " + $linked + " Prism shortcut(s) now run it before Prism starts.")
        Info "Start Prism from your usual shortcut."
    }
    Info "It asks before updating; Cancel still starts the current version."
    Info "Double-clicking prismlauncher.exe itself still skips the check."
}

function Disable-Launch {
    if ($env:OS -ne 'Windows_NT') {
        Info "Nothing to remove on this platform; delete the launcher entry you made by hand."
        return
    }
    $restored = 0
    $removed = 0
    $entries = Read-ShortcutManifest
    $manifestPaths = @{}
    foreach ($e in $entries) {
        try { $manifestPaths[([IO.Path]::GetFullPath([string]$e.path)).ToLowerInvariant()] = $true } catch { }
    }
    $remaining = New-Object System.Collections.Generic.List[object]
    foreach ($e in $entries) {
        $lnk = [string]$e.path
        $bak = [string]$e.backup
        if (-not (Test-Path -LiteralPath $lnk)) {
            if ($bak -and (Test-Path -LiteralPath $bak)) {
                try { Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue } catch { }
            }
            continue
        }
        if (Test-ShortcutUsesHelper $lnk) {
            $done = $false
            if ($bak -and (Test-Path -LiteralPath $bak)) {
                try {
                    Copy-Item -LiteralPath $bak -Destination $lnk -Force
                    $done = $true
                } catch {
                    Warn ("could not restore " + $lnk + " from its backup: " + $_.Exception.Message)
                }
                if ($done) {
                    $restored++
                    Info ("  restored: " + $lnk)
                    try { Remove-Item -LiteralPath $bak -Force -ErrorAction Stop }
                    catch { Warn ("restored " + $lnk + " but could not remove its backup " + $bak + ": " + $_.Exception.Message) }
                }
            }
            else {
                if ($bak) { Warn ("the shortcut backup is missing: " + $bak) }
                try {
                    Restore-ShortcutFromEntry $e $lnk
                    $done = $true
                    $restored++
                    Info ("  restored from its recorded details: " + $lnk)
                } catch {
                    Warn ("could not restore " + $lnk + ": " + $_.Exception.Message)
                }
            }
            if (-not $done) { [void]$remaining.Add($e) }
        }
        else {
            # Changed since enable-launch (for example by the official
            # installer): leave the user's shortcut alone.
            if ($bak -and (Test-Path -LiteralPath $bak)) {
                try { Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue } catch { }
            }
        }
    }
    if ($remaining.Count -gt 0) {
        Write-ShortcutManifest $remaining
    }
    elseif (Test-Path -LiteralPath $ShortcutManifest) {
        Remove-Item -LiteralPath $ShortcutManifest -Force -ErrorAction SilentlyContinue
    }

    foreach ($legacy in (Get-LegacyLaunchShortcutPaths)) {
        if (-not (Test-Path -LiteralPath $legacy)) { continue }
        $legacyKey = ([IO.Path]::GetFullPath($legacy)).ToLowerInvariant()
        if ($manifestPaths.ContainsKey($legacyKey)) { continue }
        if (Test-ShortcutUsesHelper $legacy) {
            try {
                Remove-Item -LiteralPath $legacy -Force -ErrorAction Stop
                $removed++
                Info ("  removed: " + $legacy)
            } catch {
                Warn ("could not remove " + $legacy + ": " + $_.Exception.Message)
            }
        }
    }

    if (Test-Path -LiteralPath $ShortcutBackupDir) {
        try {
            $left = @(Get-ChildItem -LiteralPath $ShortcutBackupDir -Force -ErrorAction SilentlyContinue)
            if ($left.Count -eq 0) { Remove-Item -LiteralPath $ShortcutBackupDir -Force -ErrorAction SilentlyContinue }
        } catch { }
    }

    if ($remaining.Count -gt 0) {
        Info ("Some shortcuts could not be restored; run update-launch-disable.cmd again. Backups stay in " + $ShortcutBackupDir)
    }
    elseif ($restored -eq 0 -and $removed -eq 0) {
        Info "Launch check is already off; nothing to do."
    }
    else {
        Add-Log ("launch check disabled (" + $restored + " restored, " + $removed + " removed)")
        Info "The helper copy and the log stay in:"
        Info ("  " + $StableDir)
    }
}

# ------------------------------------------------------------------ main ----

$release = $null
if ($Mode -in @('apply', 'auto', 'check', 'status')) {
    $release = Get-ReleaseInfo
}

switch ($Mode) {
    'check' {
        $dir = Resolve-InstallDir
        $st = Get-InstalledState $dir
        Info ("Latest patched release:  " + $release.tag + "   (source: " + $Repo + ")")
        Info ("Installed here:          " + $(if ($st.tag) { $st.tag + " (" + $st.via + ")" } else { 'unknown' }))
        if (-not $st.intact -and $st.via -eq 'marker') { Warn "the exe no longer matches what the helper installed (official update ran?)" }
        if ((Compare-PrismTags $st.tag $release.tag) -lt 0) {
            if ($st.ignored -eq $release.tag) {
                Info ("The available update (" + $release.tag + ") is the one you chose to skip;")
                Info "'update-patcher.ps1 apply -Yes' installs it anyway."
            } else {
                Info "An update is available - run update-prism.cmd to apply it."
            }
        } else {
            Info "This install is up to date."
        }
    }
    'status' {
        $dir = Resolve-InstallDir
        $st = Get-InstalledState $dir
        Info ("Source repository:  " + $Repo)
        Info ("Latest release:     " + $release.tag)
        Info ("Installed:          " + $(if ($st.tag) { $st.tag + " (" + $st.via + ", intact: " + $st.intact + ")" } else { 'unknown' }))
        if ($st.ignored) { Info ("Skipped version:    " + $st.ignored) }
        Info ("Background task:    " + (Get-TaskState))
        if (Test-Path -LiteralPath $BkLog) { Info ("Log:                " + $BkLog) }
    }
    'apply' {
        $dir = Resolve-InstallDir
        $argText = $PrismArgs
        if (-not $argText -and $Rest -and $Rest.Count -gt 0) {
            $parts = @()
            foreach ($a in $Rest) { $parts += (ConvertTo-QuotedArgument ([string]$a)) }
            $argText = $parts -join ' '
        }
        Disable-PrismAutoUpdateCheck $dir $argText
        $st = Get-InstalledState $dir
        Info ("Prism Launcher folder: " + $dir)
        Info ("Installed: " + $(if ($st.tag) { $st.tag } else { 'unknown version' }) + " | latest patched release: " + $release.tag)
        $action = Resolve-Action $release $st $dir
        if ($action -eq 'current') {
            Info "Already up to date - nothing to do."
        }
        elseif ($action -eq 'wait-newer-official') {
            Warn ("the installed launcher (" + (Get-NativeVersion $dir) + ") is newer than the newest patched")
            Warn ("build (" + $release.tag + "): an official update ran and its patched build is not out yet.")
            Info "Nothing was changed. Run this helper again once your copy has built the new version."
        }
        elseif ($action -eq 'wait-jump') {
            Warn ("a jump from " + (Get-DisplayRef $st $dir) + " to " + $release.tag + " needs the official update first: on Windows")
            Info "the folder's Qt runtime files must move with the exe, and the official update is"
            Info "what rights them. Run the launcher's *Check for Updates* (or the official"
            Info "installer), then run this helper again - it re-applies the patch on the"
            Info "updated folder on its own."
        }
        else {
            if ($st.ignored -eq $release.tag -and -not $Yes) {
                Info ("You chose to skip " + $release.tag + ", so the helper does not suggest it again.")
                Info "The next patched release will ask normally. To install this one anyway:"
                Info "  update-patcher.ps1 apply -Yes"
                Info "Nothing was changed."
            }
            else {
                if (-not $st.intact -and $st.via -eq 'marker') {
                    Warn "the exe is not the one the helper installed - an official update or a manual"
                    Warn "replace ran in between. Applying the newest patched build on top is the fix;"
                    Info "the current file gets a backup first."
                }
                Info ""
                Info ("What changed in " + $release.tag + ":")
                if ($release.body) {
                    $release.body -split "`n" | Select-Object -First 40 | ForEach-Object { Info ("  " + $_) }
                } else {
                    Info ("  see the release page: https://github.com/" + $Repo + "/releases/tag/" + [Uri]::EscapeDataString($release.tag))
                }
                Info ""
                $null = Invoke-Update $release $dir $Yes
            }
        }
    }
    'launch' {
        # Runs before Prism starts. A newer patched build asks with the
        # three choices; anything else (no update, no network, a newer
        # official install) just starts the current launcher. A Windows
        # version jump also asks: Update hands off to the official updater
        # (or its official installer when GitHub's API rate limit is too low)
        # so the Qt runtime files move first, then the next launch offers
        # the patched build. The check is allowed to fail silently: an
        # offline launch must still work. The finally block is the promise
        # that Prism opens even when the check itself breaks.
        # Keep the -Dir parameter readable by Resolve-InstallDir: PowerShell
        # variable names ignore case, so clearing $dir here would also clear $Dir.
        $dir = $Dir
        try { $dir = Resolve-InstallDir }
        catch {
            Show-ErrorBox 'Prism Launcher (patched)' ($_.Exception.Message + "`n`nThe launcher was not started.")
            return
        }
        $launchArgs = $PrismArgs
        if (-not $launchArgs -and $Rest -and $Rest.Count -gt 0) {
            $parts = @()
            foreach ($a in $Rest) { $parts += (ConvertTo-QuotedArgument ([string]$a)) }
            $launchArgs = $parts -join ' '
        }
        $startAfter = $true
        try {
            Disable-PrismAutoUpdateCheck $dir $launchArgs
            if (Test-LauncherRunning) {
                # The user opened the shortcut while Prism was already
                # running; starting another copy is the launcher's business.
                return
            }
            $st = Get-InstalledState $dir
            $release = $null
            try { $release = Get-ReleaseInfo }
            catch { Add-Log ("launch check skipped: " + $_.Exception.Message) }

            if ($release) {
                $action = Resolve-Action $release $st $dir
                if ($action -eq 'update') {
                    if ($st.ignored -eq $release.tag -and -not $Yes) {
                        Add-Log ("launch: " + $release.tag + " skipped (user choice)")
                    }
                    else {
                        $choice = 'cancel'
                        if ($Yes) {
                            $choice = 'update'
                        }
                        else {
                            $installedRef = Get-DisplayRef $st $dir
                            $haveText = if ($installedRef) { "you have " + $installedRef } else { "no patched build is recorded" }
                            $choice = Get-UpdateChoice 'Prism Launcher (patched)' (
                                "Prism " + $release.tag + " is available (" + $haveText + "). Update now?") -DialogOnly
                        }
                        if ($choice -eq 'update') {
                            try {
                                $r = Invoke-Update $release $dir $true
                                if ($r -eq 'updated') { Add-Log ("launch update to " + $release.tag) }
                                elseif ($r -eq 'deferred') { Add-Log ("launch update to " + $release.tag + " deferred") }
                            }
                            catch {
                                Add-Log ("launch update failed: " + $_.Exception.Message)
                                Show-ErrorBox 'Prism Launcher (patched)' (
                                    "The update could not be installed:`n" + $_.Exception.Message +
                                    "`n`nThe current version will start.")
                            }
                        }
                        elseif ($choice -eq 'ignore') {
                            # Skip needs a marker to remember the version. On
                            # a folder the helper has never installed into
                            # there is nothing to record, so leave it alone.
                            if (Test-Path -LiteralPath (Join-Path $dir $MarkerName)) {
                                Add-IgnoreMarker $dir $release.tag
                                Add-Log ("launch: " + $release.tag + " skipped (user choice)")
                            }
                            else {
                                Add-Log ("launch: " + $release.tag + " skip not recorded (no marker yet)")
                            }
                        }
                    }
                }
                elseif ($action -eq 'wait-jump') {
                    $installedRef = Get-DisplayRef $st $dir
                    $haveText = if ($installedRef) { "you have " + $installedRef } else { "no patched build is recorded" }
                    if ($st.ignored -eq $release.tag -and -not $Yes) {
                        Add-Log ("launch: " + $release.tag + " skipped (user choice)")
                    }
                    else {
                        Info ("Prism " + $release.tag + " is available (" + $haveText + ").")
                        Info "  This Windows version jump needs Prism's official update first; Update opens the official updater (or Prism's official installer when GitHub's API rate limit is spent or nearly spent)."
                        $choice = 'cancel'
                        if ($Yes) {
                            $choice = 'update'
                        }
                        else {
                            $choice = Get-UpdateChoice 'Prism Launcher (patched)' (
                                "Prism " + $release.tag + " is available (" + $haveText + "). This jump needs Prism's official update first on Windows: Update opens the official updater (or Prism's official installer when GitHub's API rate limit is spent or nearly spent), then open Prism again.") -DialogOnly
                        }
                        if ($choice -eq 'update') {
                            try {
                                $via = Start-OfficialUpdater $dir $release.tag
                                $startAfter = $false
                                if ($via -eq 'installer') {
                                    Info ("  opened Prism's official installer for " + $release.tag + ".")
                                }
                                else {
                                    Info ("  opened Prism's official updater for " + $release.tag + ".")
                                }
                            }
                            catch {
                                Add-Log ("launch: could not open the official update: " + $_.Exception.Message)
                                Show-ErrorBox 'Prism Launcher (patched)' (
                                    "Prism's official update could not be started:`n" + $_.Exception.Message +
                                    "`n`nThe current version will start.")
                            }
                        }
                        elseif ($choice -eq 'ignore') {
                            if (Test-Path -LiteralPath (Join-Path $dir $MarkerName)) {
                                Add-IgnoreMarker $dir $release.tag
                                Add-Log ("launch: " + $release.tag + " skipped (user choice)")
                            }
                            else {
                                Add-Log ("launch: " + $release.tag + " skip not recorded (no marker yet)")
                            }
                        }
                        else {
                            Add-Log ("launch: " + $release.tag + " version jump cancelled")
                        }
                    }
                }
                elseif ($action -eq 'wait-newer-official') {
                    Add-Log ("launch: the official build is newer than " + $release.tag + "; starting current")
                }
            }
        }
        catch {
            Add-Log ("launch check failed: " + $_.Exception.Message)
        }
        finally {
            if (-not $NoStart -and $startAfter) {
                try { Start-Prism $dir $launchArgs }
                catch { Show-ErrorBox 'Prism Launcher (patched)' ("Could not start Prism:`n" + $_.Exception.Message) }
            }
        }
    }
    'auto' {
        # Non-interactive: used by the daily task (and the self-test).
        # Silent when current; updates when it can; defers with a
        # notification when a swap must wait for the user. Requires the
        # helper to know the folder: run update-prism.cmd once first.
        $dir = Resolve-InstallDir
        Disable-PrismAutoUpdateCheck $dir ''
        $st = Get-InstalledState $dir
        $action = Resolve-Action $release $st $dir
        # One visible line stating the decision. The scheduled task prints to
        # nowhere, but a manually run auto (and the self-test) can then see
        # why the helper did what it did (run #34: a silent exit 0 whose
        # branch could not be named from the log).
        Info ("auto: installed " + $(if ($st.tag) { $st.tag } else { 'unknown' }) + " (intact: " + $st.intact + ", via " + $st.via + ") / latest " + $release.tag + " / action " + $action)
        if ($action -eq 'current') {
            # the scheduled run ends here without a peep
        }
        elseif ($action -eq 'wait-newer-official') {
            Add-Log ("official " + (Get-NativeVersion $dir) + " is newer than the newest patched build; waiting")
        }
        elseif ($action -eq 'wait-jump') {
            Add-Log ("version jump to " + $release.tag + " needs the official update first; waiting")
            Show-Toast 'Prism Launcher (patched)' ("Prism " + $release.tag + " needs the official update first - then run update-prism.cmd")
        }
        elseif ($st.ignored -eq $release.tag) {
            # the user said no to exactly this version; the scheduled run
            # stays silent until a NEWER release asks
            Add-Log ("update " + $release.tag + " skipped: it is the version you chose to skip (apply -Yes installs it anyway)")
        }
        else {
            if (-not $st.intact -and $st.via -eq 'marker') {
                Add-Log ("the exe no longer matches the marker (installed " + $st.tag + "); re-applying " + $release.tag)
            }
            $r = Invoke-Update $release $dir $true
            if ($r -eq 'updated') {
                Show-Toast 'Prism Launcher (patched)' ("Updated to " + $release.tag)
            }
            elseif ($r -eq 'deferred') {
                Info "deferred - will try again on the next scheduled run."
            }
        }
    }
    'enable-check'  { Enable-Check }
    'disable-check' { Disable-Check }
    'enable-launch' { Enable-Launch }
    'disable-launch' { Disable-Launch }
    default {
        Die "unknown mode '$Mode'. Use: apply | launch | auto | check | enable-check | disable-check | enable-launch | disable-launch | status"
    }
}
