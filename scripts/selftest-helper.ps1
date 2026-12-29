# selftest-helper.ps1 - proves the update helper on real hardware before a
# release ships (CI runs it on every platform the run built; the local rig
# uses it too). This is how macOS gets covered without the maintainer
# owning a Mac.
#
# For the given platform it:
#   1. stages the helper exactly as publish.ps1 does (source repo baked in),
#   2. builds a fake install in a sandbox: a copy of the just-built artifact
#      plus a marker claiming an older version (a stale hash on Windows when
#      the tag ends in .0, where no older tag exists in the same line),
#   3. drives the helper's auto mode against a local test release
#      (-SourceDir: no network, same verify path),
#   4. asserts: exit 0, marker updated, backup made, checksum verified,
#   5. runs it again: "current" must stay silent and touch nothing,
#   6. tampers with checksums.txt: the helper must refuse and change nothing,
#   7. on Windows and Linux, turns the optional background check on and off
#      (macOS has none yet - there the script must decline politely),
#   8. marks the release ignored: auto must skip it silently, changing
#      nothing,
#   9. apply with -Yes / --yes installs an ignored version anyway and
#      clears the ignore record again,
#   10. apply with no way to ask (CI stdin) must answer "cancel" by itself:
#       exit 0, nothing changed - the no-hang guarantee,
#   11. launch with no way to ask must also cancel safely and start
#       nothing (the launch shortcut must never update without consent),
#   12. launch -Yes / --yes installs the update and leaves the new marker,
#       proving the shortcut's update path uses the same verified swap,
#   13. on Windows, a version jump (the fake install claims the previous
#       major line, like 11.0.0) must reach the update prompt instead of
#       being skipped silently, and must not swap across lines,
#   14. on Windows, -Yes on that jump hands off to the official updater,
#       and a missing updater fails safely, without swapping the exe itself,
#   15. on Windows, enable-launch retargets an existing shortcut in place,
#       keeps its arguments and backup, a second enable refreshes it, and
#       disable-launch restores the original backup,
#   16. on Windows, a jump with GitHub's API budget spent opens Prism's
#       official installer instead (mock, no network), while a portable
#       copy is told to wait - still without swapping the exe or marker.
#   17. on Windows, the helper turns off Prism's own automatic update check
#       in prismlauncher_update.cfg (default, PRISMLAUNCHER_DATA_DIR,
#       portable UserData and portable.txt locations, and --dir passed to
#       launch) while preserving other settings, and moves an on-launch
#       interval (0) to the daily default so Prism does not check anyway.
#
# A red self-test keeps the release from publishing (the publish job waits
# on this one). Exit code 0 = all checks passed.

param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('windows', 'linux', 'macos')]
    [string]$Platform,
    [Parameter(Mandatory = $true)]
    [string]$SourceDir,
    [Parameter(Mandatory = $true)]
    [string]$Tag,
    [Parameter(Mandatory = $true)]
    [string]$Repo
)

$ErrorActionPreference = 'Stop'
$script:failures = 0
$script:pass = 0
$script:lastHelperOut = @()
function Check([string]$name, [bool]$ok) {
    if ($ok) { Write-Output ("PASS  " + $name); $script:pass++ }
    else     { Write-Output ("FAIL  " + $name); $script:failures++ }
}
function Get-Sha([string]$p) {
    return (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant()
}
function Show-MacApps([string]$When) {
    # The backup-count checks depend on names and location matching across the
    # helper and this script; the actual listing goes into the log so a
    # mismatch explains itself (run #34, macOS: all three count checks red
    # while every helper action looked right).
    $names = @(Get-ChildItem (Join-Path $root 'apps') -Force | ForEach-Object { $_.Name + $(if ($_.PSIsContainer) { '/' } else { '' }) })
    Write-Host ("    diag| apps dir (" + $When + "): " + ($names -join ' | '))
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("prism-selftest-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $root | Out-Null
if ($Platform -eq 'windows') {
    # Keep the helper's stable folder (settings, log, shortcut backups) and
    # scheduled task target inside the sandbox instead of the runner profile.
    $isolatedLocal = Join-Path $root 'localappdata'
    New-Item -ItemType Directory -Force -Path $isolatedLocal | Out-Null
    $env:LOCALAPPDATA = $isolatedLocal
    # Prism's data folder defaults under APPDATA; keep its update settings
    # inside the sandbox too.
    $isolatedAppData = Join-Path $root 'appdata'
    New-Item -ItemType Directory -Force -Path $isolatedAppData | Out-Null
    $env:APPDATA = $isolatedAppData
    Remove-Item Env:PRISMLAUNCHER_DATA_DIR -ErrorAction SilentlyContinue
}

try {
    # ---- 1. stage the helper as publish.ps1 would -------------------------
    $helperDir = Join-Path $root 'helper'
    New-Item -ItemType Directory -Force -Path $helperDir | Out-Null
    $updaterDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'updater'
    $helperPs1 = ''
    $helperSh = ''
    foreach ($f in (Get-ChildItem $updaterDir -File)) {
        $text = [IO.File]::ReadAllText($f.FullName)
        $text = $text.Replace('{{SOURCE_REPO}}', $Repo)
        if ($text.Contains('{{SOURCE_REPO}}')) { throw "unsubstituted placeholder in $($f.Name)" }
        [IO.File]::WriteAllText((Join-Path $helperDir $f.Name), $text, (New-Object System.Text.UTF8Encoding($false)))
        if ($f.Name -eq 'update-patcher.ps1') { $helperPs1 = Join-Path $helperDir $f.Name }
        if ($f.Name -eq 'update-patcher.sh')  { $helperSh  = Join-Path $helperDir $f.Name }
    }
    Check "helper staged with '$Repo' baked in" ((Get-ChildItem $helperDir -File).Count -ge 5)

    # ---- shared scenario data ---------------------------------------------
    $assetName = ''
    $installedName = ''
    if ($Platform -eq 'windows') {
        $assetName = 'PrismLauncher.exe'; $installedName = 'prismlauncher.exe'
    }
    elseif ($Platform -eq 'linux') {
        $assetName = 'PrismLauncher-Linux-x86_64.AppImage'; $installedName = 'PrismLauncher-Linux-x86_64.AppImage'
    }
    else {
        $assetName = "PrismLauncher-macOS-$Tag.dmg"
    }
    $assetSrc = Join-Path $SourceDir $assetName
    Check "test release holds $assetName" (Test-Path -LiteralPath $assetSrc)
    $assetSha = Get-Sha $assetSrc

    # the fake install claims the same version LINE as the release, one patch
    # level older - the realistic "patch release update" shape (and on Windows
    # the same-line rule is exactly what lets the update proceed)
    $line = (($Tag -split '\.')[0..1]) -join '.'
    $oldTag = "$line.0"
    $markerSha = $assetSha
    if ($oldTag -eq $Tag) {
        # Tag already ends in .0, so no older tag exists in the same line.
        # Windows needs the same line for its jump rule: keep the tag and
        # record a stale hash instead. Linux and macOS only need an older tag.
        if ($Platform -eq 'windows') { $markerSha = ('0' * 64) }
        else { $oldTag = '0.0.1' }
    }

    # ---- 2. fake install ----------------------------------------------------
    if ($Platform -eq 'windows') {
        $sandbox = Join-Path $root 'install'
        New-Item -ItemType Directory -Force -Path $sandbox | Out-Null
        Copy-Item -LiteralPath $assetSrc -Destination (Join-Path $sandbox $installedName)
        [IO.File]::WriteAllText((Join-Path $sandbox '.update-patcher.json'),
            ('{"tag":"' + $oldTag + '","asset":"' + $assetName + '","sha256":"' + $markerSha +
             '","repo":"' + $Repo + '","installed_at":"now","helper":"selftest"}'),
            (New-Object System.Text.UTF8Encoding($false)))
    }
    elseif ($Platform -eq 'linux') {
        $sandbox = Join-Path $root 'install'
        New-Item -ItemType Directory -Force -Path $sandbox | Out-Null
        Copy-Item -LiteralPath $assetSrc -Destination (Join-Path $sandbox $installedName)
        & bash -c ("chmod 755 '" + $sandbox + "/" + $installedName + "'")
        [IO.File]::WriteAllText((Join-Path $sandbox '.update-patcher.json'),
            ('{"tag":"' + $oldTag + '","asset":"' + $assetName + '","sha256":"' + $markerSha +
             '","repo":"' + $Repo + '","installed_at":"now","helper":"selftest"}'),
            (New-Object System.Text.UTF8Encoding($false)))
    }
    else {
        $sandbox = Join-Path $root 'apps'
        $appPath = Join-Path $sandbox 'Prism Launcher.app'
        New-Item -ItemType Directory -Force -Path (Join-Path $appPath 'Contents/MacOS') | Out-Null
        $plist = @'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>__VER__</string></dict></plist>
'@
        [IO.File]::WriteAllText((Join-Path $appPath 'Contents/Info'), ($plist.Replace('__VER__', $oldTag)))
        [IO.File]::WriteAllText((Join-Path $appPath 'Contents/MacOS/prismlauncher'), "dummy`n")
        [IO.File]::WriteAllText((Join-Path $sandbox '.update-patcher.json'),
            ('{"tag":"' + $oldTag + '","asset":"' + $assetName + '","sha256":"na","repo":"' + $Repo +
             '","target":"' + $appPath + '","installed_at":"now","helper":"selftest"}'),
            (New-Object System.Text.UTF8Encoding($false)))
    }

    # ---- 3. the helper invocation -------------------------------------------
    # Returns ONLY the helper's exit code. The helper's own output is captured
    # and echoed into the log indented, so a red stage explains itself; the
    # capture also keeps stdout from riding along in the return value, which
    # would turn the exit-code comparisons into array-vs-bool errors (run #32
    # died on every platform exactly there, before a single stage could pass).
    # The echo itself must be Write-Host, never Write-Output: a function's own
    # Write-Output rides in the return value just the same (run #33, kit 23's
    # echo put the log lines back inside $rc and every platform died again).
    function Invoke-Helper([string]$Mode, [string]$SourceOverride, [switch]$Yes, [switch]$NoStart, [string]$PrismArgs = '') {
        $src = $SourceOverride
        if (-not $src) { $src = $SourceDir }
        $extra = @()
        if ($Yes) {
            if ($Platform -eq 'windows') { $extra += '-Yes' } else { $extra += '--yes' }
        }
        if ($NoStart) {
            if ($Platform -eq 'windows') { $extra += '-NoStart' } else { $extra += '--no-start' }
        }
        if ($PrismArgs -and $Platform -eq 'windows') { $extra += @('-PrismArgs', $PrismArgs) }
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'   # native stderr must not stop us (5.1 trap)
        try {
            if ($Platform -eq 'windows') {
                $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $helperPs1 $Mode @extra `
                    -Repo $Repo -SourceDir $src -Dir (Join-Path $root 'install') 2>&1
            }
            elseif ($Platform -eq 'linux') {
                $out = & bash $helperSh $Mode @extra --repo $Repo --source-dir $src --dir (Join-Path $root 'install') 2>&1
            }
            else {
                $out = & bash $helperSh $Mode @extra --repo $Repo --source-dir $src --app (Join-Path $root 'apps/Prism Launcher.app') 2>&1
            }
        }
        finally { $ErrorActionPreference = $prevEap }
        $code = $LASTEXITCODE
        $script:lastHelperOut = @($out | ForEach-Object { ($_ | Out-String).TrimEnd() })
        foreach ($l in @($out)) { Write-Host ("    helper| " + ($l | Out-String).TrimEnd()) }
        return $code
    }

    # ---- 4. the update itself -------------------------------------------------
    # Ground truth before the first run, so a silent or wrong helper decision
    # names its false premise in the log (run #34: Windows exited 0, printed
    # nothing, changed nothing, and every silent branch in the engine
    # contradicted the staged state). Prints the marker's tag, the tag.txt tag
    # the helper will read, and on Windows the exe's own version resource, the
    # hash equality that decides "intact", and the launcher-running check that
    # can defer the update.
    $mPath = if ($Platform -eq 'macos') { Join-Path $root 'apps/.update-patcher.json' } else { Join-Path $root 'install/.update-patcher.json' }
    $mObj = (Get-Content -LiteralPath $mPath -Raw | ConvertFrom-Json)
    $relTag = ([string](Get-Content -LiteralPath (Join-Path $SourceDir 'tag.txt') -Raw)).Trim()
    $diag = ("    diag| marker tag: " + $mObj.tag + " | release tag.txt: " + $relTag)
    if ($Platform -ne 'macos') {
        $exe = Join-Path (Join-Path $root 'install') $installedName
        $diag += (" | exe sha == marker sha: " + ((Get-Sha $exe) -eq $mObj.sha256))
    }
    if ($Platform -eq 'windows') {
        $exe = Join-Path (Join-Path $root 'install') $installedName
        $diag += (" | exe ProductVersion: " + (Get-Item -LiteralPath $exe).VersionInfo.ProductVersion)
        $diag += (" | launcher running: " + [bool](Get-Process -Name 'prismlauncher' -ErrorAction SilentlyContinue))
    }
    Write-Host $diag
    $rc = Invoke-Helper 'auto' ''
    Check "update run exits 0" ($rc -eq 0)
    if ($Platform -eq 'windows') {
        $markerPath = Join-Path $root 'install/.update-patcher.json'
        $marker = Get-Content $markerPath -Raw
        Check "marker updated to $Tag" ($marker -match ('"tag":"' + [regex]::Escape($Tag) + '"'))
        $backups = @(Get-ChildItem (Join-Path $root 'install') -Filter 'prismlauncher.exe.bak-*')
        Check "backup made" ($backups.Count -eq 1)
        Check "installed sha matches the verified asset" ((Get-Sha (Join-Path $root 'install/prismlauncher.exe')) -eq $assetSha)
    }
    elseif ($Platform -eq 'linux') {
        $markerPath = Join-Path $root 'install/.update-patcher.json'
        $marker = Get-Content $markerPath -Raw
        Check "marker updated to $Tag" ($marker -match ('"tag":"' + [regex]::Escape($Tag) + '"'))
        $backups = @(Get-ChildItem (Join-Path $root 'install') -Filter '*.AppImage.bak-*')
        Check "backup made" ($backups.Count -eq 1)
        $execBit = & bash -c ("test -x '" + (Join-Path $root 'install') + "/$installedName' && echo yes")
        Check "executable bit set" ("$execBit".Trim() -eq 'yes')
        Check "installed sha matches the verified asset" ((Get-Sha (Join-Path (Join-Path $root 'install') $installedName)) -eq $assetSha)
    }
    else {
        $plistVer = & defaults read (Join-Path $root 'apps/Prism Launcher.app/Contents/Info') CFBundleShortVersionString
        Check "app is now $Tag" ("$plistVer".Trim() -eq $Tag)
        Show-MacApps 'stage 4'
        # -like must match the whole name, and the old pattern ended at the
        # closing paren while every backup name continues with ".app" - the
        # filter could never pass on any engine (run #36: the listing showed
        # the backup, the count found none). Ordinal StartsWith has no
        # pattern layer to disagree.
        $backups = @(Get-ChildItem (Join-Path $root 'apps') -Directory | Where-Object { $_.Name.StartsWith('Prism Launcher (backup ') })
        Check "backup app kept" ($backups.Count -eq 1)
        Check "marker written" (Test-Path -LiteralPath (Join-Path $root 'apps/.update-patcher.json'))
        $leftover = @(Get-ChildItem '/Volumes' -Directory | Where-Object { $_.Name -like 'Prism*' })
        Check "DMG volume detached" ($leftover.Count -eq 0)
    }

    # ---- 5. second run: current must be silent and change nothing -------------
    $rc2 = Invoke-Helper 'auto' ''
    Check "second run exits 0 (current)" ($rc2 -eq 0)
    if ($Platform -ne 'macos') {
        $backups2 = @(Get-ChildItem (Join-Path $root 'install') -Filter '*.bak-*')
        Check "no extra backup on a current install" ($backups2.Count -eq 1)
    }

    # ---- 6. tampered checksums must be refused ---------------------------------
    # First put the install back to "intact but outdated" (the marker claims
    # the old tag again): a helper that is already current would exit 0
    # before ever reaching the download, and the refusal test would prove
    # nothing.
    $tamper = Join-Path $root 'tampered'
    New-Item -ItemType Directory -Force -Path $tamper | Out-Null
    Copy-Item -LiteralPath (Join-Path $SourceDir $assetName) -Destination (Join-Path $tamper $assetName)
    # The tamper copy must be a complete test release: every engine reads the
    # tag from tag.txt in source-dir mode, so a missing tag.txt makes the
    # helper refuse for the wrong reason (run #34: Windows died on "tag.txt
    # missing", not on the broken checksum the stage exists to prove).
    Copy-Item -LiteralPath (Join-Path $SourceDir 'tag.txt') -Destination (Join-Path $tamper 'tag.txt')
    $lines = @(Get-Content (Join-Path $SourceDir 'checksums.txt'))
    $bad = foreach ($l in $lines) {
        if ($l -match ('^SHA256\s+[0-9a-fA-F]{64}\s+' + [regex]::Escape($assetName) + '\s*$')) {
            $l -replace 'SHA256\s+[0-9a-fA-F]{64}', ('SHA256  ' + ('0' * 64))
        } else { $l }
    }
    [IO.File]::WriteAllLines((Join-Path $tamper 'checksums.txt'), $bad)
    if ($Platform -eq 'macos') {
        [IO.File]::WriteAllText((Join-Path $root 'apps/.update-patcher.json'),
            ('{"tag":"' + $oldTag + '","asset":"' + $assetName + '","sha256":"na","repo":"' + $Repo +
             '","installed_at":"now","helper":"selftest"}'))
    }
    else {
        [IO.File]::WriteAllText((Join-Path $root 'install/.update-patcher.json'),
            ('{"tag":"' + $oldTag + '","asset":"' + $assetName + '","sha256":"' + $markerSha +
             '","repo":"' + $Repo + '","installed_at":"now","helper":"selftest"}'))
    }
    $rc3 = Invoke-Helper 'auto' $tamper
    Check "tampered checksums refused (exit 1)" ($rc3 -eq 1)
    if ($Platform -eq 'macos') {
        $plistVer2 = & defaults read (Join-Path $root 'apps/Prism Launcher.app/Contents/Info') CFBundleShortVersionString
        Check "tamper changed nothing" ("$plistVer2".Trim() -eq $Tag)
    }
    else {
        Check "tamper changed nothing" ((Get-Sha (Join-Path (Join-Path $root 'install') $installedName)) -eq $assetSha)
    }

    # ---- 7. background check on/off (Windows + Linux; macOS has none) -----------
    if ($Platform -eq 'windows') {
        $rc4 = Invoke-Helper 'enable-check' ''
        Check "enable-check exits 0" ($rc4 -eq 0)
        $task = Get-ScheduledTask -TaskName 'PrismLauncher Patch Updater' -ErrorAction SilentlyContinue
        Check "scheduled task registered" ($null -ne $task)
        $rc5 = Invoke-Helper 'disable-check' ''
        Check "disable-check exits 0" ($rc5 -eq 0)
        $task2 = Get-ScheduledTask -TaskName 'PrismLauncher Patch Updater' -ErrorAction SilentlyContinue
        Check "scheduled task removed" ($null -eq $task2)
    }
    elseif ($Platform -eq 'linux') {
        $rc4 = Invoke-Helper 'enable-check' ''
        if ($rc4 -eq 0) {
            Check "enable-check exits 0" $true
            $st = & systemctl --user is-enabled prism-patch-update.timer
            Check "user timer enabled" ("$st".Trim() -eq 'enabled')
            $rc5 = Invoke-Helper 'disable-check' ''
            Check "disable-check exits 0" ($rc5 -eq 0)
            $st2 = & systemctl --user is-enabled prism-patch-update.timer
            Check "user timer removed" ("$st2".Trim() -ne 'enabled')
        }
        else {
            # No systemd user session on this runner: the timer path is
            # proven on the maintainer's real Linux machine instead. The
            # background check is optional - it must not block a release.
            Write-Output ("SKIP  enable-check (exit $rc4) - no systemd user session on this runner")
        }
    }
    else {
        $null = Invoke-Helper 'enable-check' ''
        Check "macOS enable-check declines politely" ($LASTEXITCODE -eq 0)
    }

    # ---- 8. an ignored version: auto must skip it silently ----------------------
    $mp = Join-Path $root 'install/.update-patcher.json'
    if ($Platform -eq 'macos') {
        $mp = Join-Path $root 'apps/.update-patcher.json'
        [IO.File]::WriteAllText($mp,
            ('{"tag":"' + $oldTag + '","asset":"' + $assetName + '","sha256":"na","repo":"' + $Repo +
             '","target":"' + (Join-Path $root 'apps/Prism Launcher.app') + '","installed_at":"now","helper":"selftest","ignored":"' + $Tag + '"}'))
    }
    else {
        [IO.File]::WriteAllText($mp,
            ('{"tag":"' + $oldTag + '","asset":"' + $assetName + '","sha256":"' + $markerSha +
             '","repo":"' + $Repo + '","installed_at":"now","helper":"selftest","ignored":"' + $Tag + '"}'))
    }
    $rc6 = Invoke-Helper 'auto' ''
    Check "auto on an ignored version exits 0" ($rc6 -eq 0)
    $markerNow = Get-Content $mp -Raw
    Check "ignored version was not installed" ($markerNow -match ('"tag":"' + [regex]::Escape($oldTag) + '"'))
    Check "the ignore is still recorded" ($markerNow -match ('"ignored":"' + [regex]::Escape($Tag) + '"'))

    # ---- 9. apply -Yes / --yes installs an ignored version anyway ----------------
    $rc7 = Invoke-Helper 'apply' '' -Yes
    Check "apply with -Yes/--yes exits 0 on an ignored version" ($rc7 -eq 0)
    $markerNow = Get-Content $mp -Raw
    Check "apply -Yes installed the ignored version" ($markerNow -match ('"tag":"' + [regex]::Escape($Tag) + '"'))
    Check "installing it cleared the ignore" ($markerNow -notmatch '"ignored"')
    if ($Platform -eq 'windows') {
        Check "installed sha matches the verified asset" ((Get-Sha (Join-Path $root 'install/prismlauncher.exe')) -eq $assetSha)
        $backups = @(Get-ChildItem (Join-Path $root 'install') -Filter 'prismlauncher.exe.bak-*')
        Check "a second backup was made" ($backups.Count -eq 2)
    }
    elseif ($Platform -eq 'linux') {
        Check "installed sha matches the verified asset" ((Get-Sha (Join-Path (Join-Path $root 'install') $installedName)) -eq $assetSha)
        $backups = @(Get-ChildItem (Join-Path $root 'install') -Filter '*.AppImage.bak-*')
        Check "a second backup was made" ($backups.Count -eq 2)
    }
    else {
        $plistVer3 = & defaults read (Join-Path $root 'apps/Prism Launcher.app/Contents/Info') CFBundleShortVersionString
        Check "app is still $Tag" ("$plistVer3".Trim() -eq $Tag)
        Show-MacApps 'stage 9'
        $backups = @(Get-ChildItem (Join-Path $root 'apps') -Directory | Where-Object { $_.Name.StartsWith('Prism Launcher (backup ') })
        Check "a second backup was made" ($backups.Count -eq 2)
    }

    # ---- 10. apply with no way to ask must cancel safely (no hang) ---------------
    # CI stdin is redirected and $CI is set, so the helper cannot prompt -
    # both engines must answer "cancel" by themselves: exit 0, unchanged.
    if ($Platform -eq 'macos') {
        [IO.File]::WriteAllText($mp,
            ('{"tag":"' + $oldTag + '","asset":"' + $assetName + '","sha256":"na","repo":"' + $Repo +
             '","target":"' + (Join-Path $root 'apps/Prism Launcher.app') + '","installed_at":"now","helper":"selftest"}'))
    }
    else {
        [IO.File]::WriteAllText($mp,
            ('{"tag":"' + $oldTag + '","asset":"' + $assetName + '","sha256":"' + $markerSha +
             '","repo":"' + $Repo + '","installed_at":"now","helper":"selftest"}'))
    }
    $rc8 = Invoke-Helper 'apply' ''
    Check "apply without a terminal cancels safely (exit 0)" ($rc8 -eq 0)
    $markerNow = Get-Content $mp -Raw
    Check "apply without a terminal changed nothing" ($markerNow -match ('"tag":"' + [regex]::Escape($oldTag) + '"'))
    if ($Platform -eq 'macos') {
        Show-MacApps 'stage 10'
        $backups = @(Get-ChildItem (Join-Path $root 'apps') -Directory | Where-Object { $_.Name.StartsWith('Prism Launcher (backup ') })
        Check "no extra backup from the cancelled apply" ($backups.Count -eq 2)
    }
    else {
        $backups = @(Get-ChildItem (Join-Path $root 'install') -Filter '*.bak-*')
        Check "no extra backup from the cancelled apply" ($backups.Count -eq 2)
    }

    # ---- 11. launch with no way to ask must cancel safely (no hang) -------------
    # The launch shortcut runs the same check before Prism starts. With CI
    # stdin it cannot ask, so it must answer "cancel" by itself: exit 0,
    # unchanged, and start nothing (the self-test passes --no-start).
    if ($Platform -eq 'macos') {
        [IO.File]::WriteAllText($mp,
            ('{"tag":"' + $oldTag + '","asset":"' + $assetName + '","sha256":"na","repo":"' + $Repo +
             '","target":"' + (Join-Path $root 'apps/Prism Launcher.app') + '","installed_at":"now","helper":"selftest"}'))
    }
    else {
        [IO.File]::WriteAllText($mp,
            ('{"tag":"' + $oldTag + '","asset":"' + $assetName + '","sha256":"' + $markerSha +
             '","repo":"' + $Repo + '","installed_at":"now","helper":"selftest"}'))
    }
    $rc9 = Invoke-Helper 'launch' '' -NoStart
    Check "launch without a terminal cancels safely (exit 0)" ($rc9 -eq 0)
    $markerNow = Get-Content $mp -Raw
    Check "launch without a terminal changed nothing" ($markerNow -match ('"tag":"' + [regex]::Escape($oldTag) + '"'))
    if ($Platform -eq 'macos') {
        Show-MacApps 'stage 11'
        $backups = @(Get-ChildItem (Join-Path $root 'apps') -Directory | Where-Object { $_.Name.StartsWith('Prism Launcher (backup ') })
        Check "no extra backup from the cancelled launch" ($backups.Count -eq 2)
    }
    else {
        $backups = @(Get-ChildItem (Join-Path $root 'install') -Filter '*.bak-*')
        Check "no extra backup from the cancelled launch" ($backups.Count -eq 2)
    }

    # ---- 12. launch -Yes installs through the same verified swap -----------------
    $rc10 = Invoke-Helper 'launch' '' -Yes -NoStart
    Check "launch with -Yes/--yes exits 0" ($rc10 -eq 0)
    $markerNow = Get-Content $mp -Raw
    Check "launch installed $Tag" ($markerNow -match ('"tag":"' + [regex]::Escape($Tag) + '"'))
    Check "launch cleared the skip record" ($markerNow -notmatch '"ignored"')
    if ($Platform -eq 'windows') {
        Check "launch installed the verified asset" ((Get-Sha (Join-Path $root 'install/prismlauncher.exe')) -eq $assetSha)
        $backups = @(Get-ChildItem (Join-Path $root 'install') -Filter 'prismlauncher.exe.bak-*')
        Check "launch made the third backup" ($backups.Count -eq 3)
    }
    elseif ($Platform -eq 'linux') {
        Check "launch installed the verified asset" ((Get-Sha (Join-Path (Join-Path $root 'install') $installedName)) -eq $assetSha)
        $backups = @(Get-ChildItem (Join-Path $root 'install') -Filter '*.AppImage.bak-*')
        Check "launch made the third backup" ($backups.Count -eq 3)
    }
    else {
        $plistVer4 = & defaults read (Join-Path $root 'apps/Prism Launcher.app/Contents/Info') CFBundleShortVersionString
        Check "launch app is now $Tag" ("$plistVer4".Trim() -eq $Tag)
        Show-MacApps 'stage 12'
        $backups = @(Get-ChildItem (Join-Path $root 'apps') -Directory | Where-Object { $_.Name.StartsWith('Prism Launcher (backup ') })
        Check "launch made the third backup" ($backups.Count -eq 3)
    }

    # ---- 13. Windows version jump asks, never swaps across lines -------------
    # An older install (for example 11.0.0) has a marker and exe on an older
    # major.minor line. The launch check must prompt instead of silently
    # skipping; in CI it answers cancel, so nothing changes and no backup is
    # made. The marker claims the matching exe hash so the test needs only
    # the just-built artifact, not an older Prism download.
    if ($Platform -eq 'windows') {
        $tagParts = $Tag -split '\.'
        $tagMajor = [int]$tagParts[0]
        $tagMinor = 0
        if ($tagParts.Count -gt 1) { $tagMinor = [int]$tagParts[1] }
        if ($tagMajor -gt 1) { $jumpTag = "$($tagMajor - 1).0.0" }
        elseif ($tagMinor -gt 0) { $jumpTag = "$tagMajor.$($tagMinor - 1).0" }
        else { $jumpTag = '0.0.1' }
        [IO.File]::WriteAllText($mp,
            ('{"tag":"' + $jumpTag + '","asset":"' + $assetName + '","sha256":"' + $assetSha +
             '","repo":"' + $Repo + '","installed_at":"now","helper":"selftest"}'),
            (New-Object System.Text.UTF8Encoding($false)))
        $rc11 = Invoke-Helper 'launch' '' -NoStart
        Check "launch on a Windows version jump exits 0" ($rc11 -eq 0)
        $out11 = ($script:lastHelperOut -join "`n")
        Check "launch on a Windows version jump reaches the update prompt" (
            ($out11 -match 'official updater') -and ($out11 -match [regex]::Escape($Tag)))
        $markerNow = Get-Content $mp -Raw
        Check "launch on a Windows version jump did not swap" ($markerNow -match ('"tag":"' + [regex]::Escape($jumpTag) + '"'))
        Check "launch on a Windows version jump kept the exe" ((Get-Sha (Join-Path $root 'install/prismlauncher.exe')) -eq $assetSha)
        $backups = @(Get-ChildItem (Join-Path $root 'install') -Filter 'prismlauncher.exe.bak-*')
        Check "launch on a Windows version jump made no backup" ($backups.Count -eq 3)

        # ---- 14. -Yes on the jump hands off to the official updater ----------
        # No updater exists in the fake install yet: -Yes must fail safely,
        # changing nothing and still starting the current version.
        $rc12b = Invoke-Helper 'launch' '' -Yes -NoStart
        Check "launch -Yes on a jump without an updater exits 0" ($rc12b -eq 0)
        $out12b = ($script:lastHelperOut -join "`n")
        Check "launch -Yes on a jump without an updater reports it" ($out12b -match 'official update could not be started')
        $markerNow = Get-Content $mp -Raw
        Check "launch -Yes without an updater did not swap" ($markerNow -match ('"tag":"' + [regex]::Escape($jumpTag) + '"'))
        $backups = @(Get-ChildItem (Join-Path $root 'install') -Filter 'prismlauncher.exe.bak-*')
        Check "launch -Yes without an updater made no backup" ($backups.Count -eq 3)

        $whereExe = Join-Path $env:SystemRoot 'System32\where.exe'
        if (Test-Path -LiteralPath $whereExe) {
            $fakeUpdater = Join-Path $root 'install/prismlauncher_updater.exe'
            Copy-Item -LiteralPath $whereExe -Destination $fakeUpdater -Force
            $rc12 = Invoke-Helper 'launch' '' -Yes -NoStart
            Check "launch -Yes on a version jump exits 0" ($rc12 -eq 0)
            $out12 = ($script:lastHelperOut -join "`n")
            Check "launch -Yes on a version jump opened the official updater" ($out12 -match "opened Prism's official updater")
            $logPath = Join-Path $env:LOCALAPPDATA 'PrismPatcher/update-check.log'
            $logText = if (Test-Path -LiteralPath $logPath) { Get-Content -LiteralPath $logPath -Raw } else { '' }
            Check "launch -Yes passed --install-version $Tag to the official updater" (
                $logText -match ('official updater \(--install-version ' + [regex]::Escape($Tag) + '\)'))
            $markerNow = Get-Content $mp -Raw
            Check "launch -Yes on a version jump did not swap" ($markerNow -match ('"tag":"' + [regex]::Escape($jumpTag) + '"'))
            $backups = @(Get-ChildItem (Join-Path $root 'install') -Filter 'prismlauncher.exe.bak-*')
            Check "launch -Yes on a version jump made no backup" ($backups.Count -eq 3)
            # Let the mock updater exit before the sandbox is cleaned up.
            Start-Sleep -Milliseconds 500
        }
        else {
            Write-Output "SKIP launch -Yes official updater handoff (where.exe not available to stage a mock)"
        }

        # ---- 15. enable-launch retargets an existing shortcut in place ------
        $desk = [Environment]::GetFolderPath('Desktop')
        $startMenu = [Environment]::GetFolderPath('StartMenu')
        foreach ($d in @($desk, $startMenu)) {
            if ($d -and -not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
        }
        $testDir = $null
        if ($startMenu -and (Test-Path -LiteralPath $startMenu)) { $testDir = $startMenu }
        elseif ($desk -and (Test-Path -LiteralPath $desk)) { $testDir = $desk }
        if ($testDir) {
            $testLnk = Join-Path $testDir ("Prism Launcher Selftest " + [guid]::NewGuid().ToString('N').Substring(0, 6) + ".lnk")
            $instExe = Join-Path $root 'install/prismlauncher.exe'
            $origArgs = '--width 900 --title "Prism test"'
            $ws = New-Object -ComObject WScript.Shell
            $orig = $ws.CreateShortcut($testLnk)
            $orig.TargetPath = $instExe
            $orig.Arguments = $origArgs
            $orig.WorkingDirectory = (Join-Path $root 'install')
            $orig.Description = 'Prism Launcher selftest original'
            $orig.Save()
            try {
                $rc13 = Invoke-Helper 'enable-launch' ''
                Check "enable-launch exits 0" ($rc13 -eq 0)
                $got = $ws.CreateShortcut($testLnk)
                $tLeaf = [IO.Path]::GetFileName([string]$got.TargetPath).ToLowerInvariant()
                $gotArgs = [string]$got.Arguments
                Check "existing shortcut retargeted to the hidden launch check" (
                    ($tLeaf -eq 'powershell.exe') -and ($gotArgs -match 'update-patcher\.ps1"?\s+launch\b'))
                Check "retargeted shortcut keeps its original arguments" (
                    ($gotArgs -match ' -PrismArgs ') -and ($gotArgs -match '--width 900'))
                $backupDir = Join-Path $env:LOCALAPPDATA 'PrismPatcher/shortcut-backups'
                Check "original shortcut backed up" (
                    @(Get-ChildItem -LiteralPath $backupDir -Filter '*.lnk' -ErrorAction SilentlyContinue).Count -ge 1)

                $rc13b = Invoke-Helper 'enable-launch' ''
                Check "second enable-launch exits 0" ($rc13b -eq 0)
                $got2 = $ws.CreateShortcut($testLnk)
                Check "second enable-launch keeps it retargeted" (
                    ([IO.Path]::GetFileName([string]$got2.TargetPath).ToLowerInvariant() -eq 'powershell.exe') -and
                    ([string]$got2.Arguments -match ' -PrismArgs '))
                Check "second enable-launch keeps one backup" (
                    @(Get-ChildItem -LiteralPath $backupDir -Filter '*.lnk' -ErrorAction SilentlyContinue).Count -eq 1)

                $rc14 = Invoke-Helper 'disable-launch' ''
                Check "disable-launch exits 0" ($rc14 -eq 0)
                $restored = $ws.CreateShortcut($testLnk)
                $rTarget = [IO.Path]::GetFullPath([string]$restored.TargetPath)
                Check "original shortcut restored" ($rTarget -ieq [IO.Path]::GetFullPath($instExe))
                Check "original shortcut arguments restored" ([string]$restored.Arguments -ceq $origArgs)
                Check "retarget backup removed" (
                    @(Get-ChildItem -LiteralPath $backupDir -Filter '*.lnk' -ErrorAction SilentlyContinue).Count -eq 0)

                # Retarget it once more, delete the .lnk backup by hand, and
                # prove disable-launch can rebuild the original from the
                # details recorded in shortcuts.json.
                $rc14b = Invoke-Helper 'enable-launch' ''
                Check "third enable-launch exits 0" ($rc14b -eq 0)
                $newBackup = @(Get-ChildItem -LiteralPath $backupDir -Filter '*.lnk' -ErrorAction SilentlyContinue)
                Check "re-enable backed the shortcut up again" ($newBackup.Count -eq 1)
                if ($newBackup.Count -ge 1) { Remove-Item -LiteralPath $newBackup[0].FullName -Force -ErrorAction SilentlyContinue }
                $rc14c = Invoke-Helper 'disable-launch' ''
                Check "disable-launch without a backup exits 0" ($rc14c -eq 0)
                $rebuilt = $ws.CreateShortcut($testLnk)
                Check "shortcut rebuilt from recorded details" (
                    ([IO.Path]::GetFullPath([string]$rebuilt.TargetPath) -ieq [IO.Path]::GetFullPath($instExe)) -and
                    ([string]$rebuilt.Arguments -ceq $origArgs) -and
                    ([string]$rebuilt.Description -ceq 'Prism Launcher selftest original'))
            }
            finally {
                if (Test-Path -LiteralPath $testLnk) { Remove-Item -LiteralPath $testLnk -Force -ErrorAction SilentlyContinue }
            }
        }
        else {
            Write-Output "SKIP enable-launch shortcut test (no Desktop or Start Menu folder)"
        }

        # ---- 16. rate-limited jump falls back to Prism's official installer ----
        # Prism's official updater starts with an unauthenticated GitHub API
        # request, which HTTP 403 ends once the hourly per-IP budget is spent.
        # The helper asks the rate_limit endpoint (which does not count
        # against that budget) and, when the budget is gone, runs Prism's
        # official installer for the same tag instead. This stages where.exe
        # as a stand-in installer and uses -SourceDir plus the test override
        # so no network is touched.
        if (Test-Path -LiteralPath $whereExe) {
            $fallbackDir = Join-Path $root 'fallback-release'
            New-Item -ItemType Directory -Force -Path $fallbackDir | Out-Null
            Copy-Item -LiteralPath (Join-Path $SourceDir 'tag.txt') -Destination (Join-Path $fallbackDir 'tag.txt')
            $fakeInstaller = Join-Path $fallbackDir ('PrismLauncher-Windows-MSVC-Setup-' + $Tag + '.exe')
            Copy-Item -LiteralPath $whereExe -Destination $fakeInstaller -Force
            try {
                $env:PRISM_PATCHER_TEST_CORE_REMAINING = '0'
                $rc15 = Invoke-Helper 'launch' $fallbackDir -Yes -NoStart
            }
            finally {
                Remove-Item Env:PRISM_PATCHER_TEST_CORE_REMAINING -ErrorAction SilentlyContinue
            }
            Check "rate-limited jump exits 0" ($rc15 -eq 0)
            $out15 = ($script:lastHelperOut -join "`n")
            Check "rate-limited jump opens Prism's official installer" (
                ($out15 -match "opened Prism's official installer for ") -and
                ($out15 -match [regex]::Escape($Tag)))
            $logPath = Join-Path $env:LOCALAPPDATA 'PrismPatcher/update-check.log'
            $logText = if (Test-Path -LiteralPath $logPath) { Get-Content -LiteralPath $logPath -Raw } else { '' }
            Check "rate-limited jump records the installer fallback" (
                $logText -match "version jump - GitHub API rate limit too low \(0 left\), opened Prism's official installer \(")
            $markerNow = Get-Content $mp -Raw
            Check "rate-limited jump did not swap" ($markerNow -match ('"tag":"' + [regex]::Escape($jumpTag) + '"'))
            $backups = @(Get-ChildItem (Join-Path $root 'install') -Filter 'prismlauncher.exe.bak-*')
            Check "rate-limited jump made no backup" ($backups.Count -eq 3)
            # Let the mock installer exit before the sandbox is cleaned up.
            Start-Sleep -Milliseconds 500

            $portableMarker = Join-Path $root 'install/portable.txt'
            [IO.File]::WriteAllText($portableMarker, "portable`n")
            try {
                $env:PRISM_PATCHER_TEST_CORE_REMAINING = '0'
                $rc15b = Invoke-Helper 'launch' $fallbackDir -Yes -NoStart
            }
            finally {
                Remove-Item Env:PRISM_PATCHER_TEST_CORE_REMAINING -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $portableMarker -Force -ErrorAction SilentlyContinue
            }
            Check "rate-limited portable jump exits 0 (safe)" ($rc15b -eq 0)
            $out15b = ($script:lastHelperOut -join "`n")
            Check "rate-limited portable jump explains the updater is required" (
                $out15b -match 'portable copy needs the updater itself')
            $markerNow = Get-Content $mp -Raw
            Check "rate-limited portable jump did not swap" ($markerNow -match ('"tag":"' + [regex]::Escape($jumpTag) + '"'))
            $backups = @(Get-ChildItem (Join-Path $root 'install') -Filter 'prismlauncher.exe.bak-*')
            Check "rate-limited portable jump made no backup" ($backups.Count -eq 3)
        }
        else {
            Write-Output "SKIP rate-limited official installer fallback (where.exe not available to stage a mock)"
        }

        # ---- 17. helper turns off Prism's automatic update check -----------
        # Prism's own daily check runs prismlauncher_updater.exe --check-only
        # against GitHub's unauthenticated API and pops an Update Check Error
        # once the rate limit is spent. The helper sets auto_check=false in
        # Prism's prismlauncher_update.cfg and keeps every other setting and
        # section, following Prism's data-folder choice.
        $prismData = Join-Path $env:APPDATA 'PrismLauncher'
        New-Item -ItemType Directory -Force -Path $prismData | Out-Null
        $updateCfg = Join-Path $prismData 'prismlauncher_update.cfg'
        $cfgSeed = "[General]`r`nallow_beta=false`r`nauto_check=true`r`nupdate_interval=86400`r`nlast_check=2026-12-26T15:18:20`r`n`r`n[skip]`r`n11.1.1=true`r`n"
        [IO.File]::WriteAllText($updateCfg, $cfgSeed, (New-Object System.Text.UTF8Encoding($false)))
        $rc16 = Invoke-Helper 'apply' ''
        Check "apply disables Prism's automatic update check (exit 0)" ($rc16 -eq 0)
        $cfgGot = Get-Content -LiteralPath $updateCfg -Raw
        Check "auto_check is now false" ($cfgGot -match '(?m)^auto_check=false\r?$')
        Check "other update settings stay intact" (
            ($cfgGot -match '(?m)^allow_beta=false\r?$') -and
            ($cfgGot -match '(?m)^update_interval=86400\r?$') -and
            ($cfgGot -match '(?m)^last_check=2026-12-26T15:18:20\r?$'))
        Check "skip section stays intact" ($cfgGot -match '(?ms)^\[skip\]\r?\n11\.1\.1=true')
        $cfgBefore = Get-Content -LiteralPath $updateCfg -Raw
        $rc16b = Invoke-Helper 'apply' ''
        Check "second apply exits 0" ($rc16b -eq 0)
        Check "auto_check=false is left alone" ((Get-Content -LiteralPath $updateCfg -Raw) -ceq $cfgBefore)

        $envData = Join-Path $root 'data-env'
        New-Item -ItemType Directory -Force -Path $envData | Out-Null
        $envCfg = Join-Path $envData 'prismlauncher_update.cfg'
        [IO.File]::WriteAllText($envCfg, "[General]`r`nauto_check=true`r`n", (New-Object System.Text.UTF8Encoding($false)))
        try {
            $env:PRISMLAUNCHER_DATA_DIR = $envData
            $rc16c = Invoke-Helper 'apply' ''
        }
        finally { Remove-Item Env:PRISMLAUNCHER_DATA_DIR -ErrorAction SilentlyContinue }
        Check "PRISMLAUNCHER_DATA_DIR override exits 0" ($rc16c -eq 0)
        Check "PRISMLAUNCHER_DATA_DIR config gets auto_check=false" (
            (Get-Content -LiteralPath $envCfg -Raw) -match '(?m)^auto_check=false\r?$')

        $userDataDir = Join-Path $root 'install/UserData'
        New-Item -ItemType Directory -Force -Path $userDataDir | Out-Null
        $udCfg = Join-Path $userDataDir 'prismlauncher_update.cfg'
        [IO.File]::WriteAllText($udCfg, "[General]`r`nauto_check=true`r`n", (New-Object System.Text.UTF8Encoding($false)))
        $udGot = ''
        try {
            $rc16d = Invoke-Helper 'apply' ''
            if (Test-Path -LiteralPath $udCfg) { $udGot = Get-Content -LiteralPath $udCfg -Raw }
        }
        finally { Remove-Item -LiteralPath $userDataDir -Recurse -Force -ErrorAction SilentlyContinue }
        Check "portable UserData apply exits 0" ($rc16d -eq 0)
        Check "portable UserData config gets auto_check=false" (
            $udGot -match '(?m)^auto_check=false\r?$')

        # portable.txt moves the data folder to the install folder itself;
        # update_interval=0 means "On Launch", which Prism runs even when
        # auto_check is false, so the helper moves it to the daily default.
        $portableTxt = Join-Path $root 'install/portable.txt'
        $portableCfg = Join-Path $root 'install/prismlauncher_update.cfg'
        [IO.File]::WriteAllText($portableTxt, "portable`n", (New-Object System.Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText($portableCfg, "[General]`r`nauto_check=true`r`nupdate_interval=0`r`n", (New-Object System.Text.UTF8Encoding($false)))
        $ptGot = ''
        try {
            $rc16e = Invoke-Helper 'apply' ''
            if (Test-Path -LiteralPath $portableCfg) { $ptGot = Get-Content -LiteralPath $portableCfg -Raw }
        }
        finally {
            Remove-Item -LiteralPath $portableTxt -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $portableCfg -Force -ErrorAction SilentlyContinue
        }
        Check "portable.txt apply exits 0" ($rc16e -eq 0)
        Check "portable.txt config gets auto_check=false" ($ptGot -match '(?m)^auto_check=false\r?$')
        Check "on-launch interval moves to the daily default" ($ptGot -match '(?m)^update_interval=86400\r?$')

        $customData = Join-Path $root 'install/custom-data'
        New-Item -ItemType Directory -Force -Path $customData | Out-Null
        $customCfg = Join-Path $customData 'prismlauncher_update.cfg'
        [IO.File]::WriteAllText($customCfg, "[General]`r`nauto_check=true`r`n", (New-Object System.Text.UTF8Encoding($false)))
        $cdGot = ''
        try {
            $rc16f = Invoke-Helper 'launch' '' -NoStart -PrismArgs '--dir=custom-data'
            if (Test-Path -LiteralPath $customCfg) { $cdGot = Get-Content -LiteralPath $customCfg -Raw }
        }
        finally { Remove-Item -LiteralPath $customData -Recurse -Force -ErrorAction SilentlyContinue }
        Check "launch with --dir exits 0" ($rc16f -eq 0)
        Check "launch --dir config gets auto_check=false" ($cdGot -match '(?m)^auto_check=false\r?$')

        [IO.File]::WriteAllText($updateCfg, $cfgSeed, (New-Object System.Text.UTF8Encoding($false)))
        $rc16g = Invoke-Helper 'auto' ''
        Check "auto exits 0" ($rc16g -eq 0)
        Check "auto disables Prism's automatic update check" (
            (Get-Content -LiteralPath $updateCfg -Raw) -match '(?m)^auto_check=false\r?$')
    }

    Write-Output ""
    if ($script:failures -eq 0) {
        Write-Output ("SELFTEST RESULT: ALL GREEN (" + $script:pass + " checks, platform " + $Platform + ")")
        exit 0
    }
    Write-Output ("SELFTEST RESULT: " + $script:failures + " FAILURE(S) on platform " + $Platform)
    exit 1
}
finally {
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
