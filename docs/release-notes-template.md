Prism Launcher {{TAG}} - offline-patched build (personal-use template)

Built from the launcher's own upstream source - [tag {{TAG}}]({{UPSTREAM_URL}}) - plus the four small patches below. Everything the patches do not touch behaves exactly like the official release of that version.

## What was changed

1. **Offline account creation** (`patches/001-disable-offline-gate.patch`). The *Add offline* button now works without any Microsoft/Mojang account: the launcher no longer demands a signed-in account that owns the game before it opens the dialog. Creating an offline profile is a purely local operation (a UUID derived from `OfflinePlayer:<name>` and a placeholder token) and never contacts Microsoft.

2. **Offline launching** (`patches/002-offline-launch.patch`). Launch with an offline account picked and the game starts in offline mode instead of demo mode - the "you must have at least one Microsoft account" dialog is gone. With an all-offline account list, the instance page's "Download All" button works again (it fetches the same public game files an online launch would - offline launches never download anything by themselves) and the first-run "Add Microsoft account" wizard page is skipped.

3. **Account picker** (`patches/003-offline-account-picker.patch`). Launch with nothing picked and an all-offline account list, and instead of the "you must have a Microsoft account" dead end you get the normal account picker - pick an account and launch. An empty list, or any list containing a Microsoft account, keeps the stock dialog.

4. **Offline launch auto-fetch** (`patches/004-offline-auto-fetch.patch`). When an offline launch would stop on missing game files and the account list is all-offline, the launch downloads what is missing first (libraries, assets - the same public downloads an online launch runs) and then starts the game. It works on the first launch of a fresh install as well. A fully cached launch still runs with no internet at all. A download that cannot complete fails the launch with the stock offline message - there is never a half-fetched launch.

The same rule applies to all four patches: if the account list contains a Microsoft account, the launcher behaves exactly like the official build - stock dialog, stock demo flow, even for Microsoft accounts that do not own Minecraft. The picker and auto-fetch changes apply only when every account is offline; empty lists are untouched. Adding accounts, signing in, and the account list itself are unchanged.

## Platform builds

Every platform the official release supports is built from the same tag, each with the compiler and Qt configuration the official build of that platform uses (read from the tag's own CI files). None of the builds are code-signed - this kit has no signing credentials on any platform - so verify downloads with `checksums.txt` below.

- **Windows** (`PrismLauncher.exe`): drop-in replacement for the `prismlauncher.exe` inside an existing official install; see the steps under Install below. Windows SmartScreen may warn about an unsigned exe - "More info", then "Run anyway" after checking the checksum.
- **Linux / Steam Deck** (`PrismLauncher-Linux-x86_64.AppImage`): one self-contained file, named exactly like the official AppImage it replaces - keep a backup of the original (rename it to `.bak`), drop the patched file in its place, and your menu entry or Steam shortcut keeps working untouched. It carries its own Qt runtime, so unlike Windows there is no version-jump dance at all. Make it executable (`chmod +x`) if the browser stripped that, then run it. On a Steam Deck, desktop mode.
- **macOS, full app** (`PrismLauncher-macOS-{{TAG}}.dmg`): the easy route - open it and drag the app to Applications, replacing the official copy. Ad-hoc signed on macOS 12 and newer; Gatekeeper asks on the first launch - right-click the app and choose *Open*, or use *Open Anyway* under System Settings > Privacy & Security on Apple Silicon.
- **macOS, drop-in binary** (`prismlauncher-macos`): the bare patched universal binary, for an existing official installation. Replace the official `prismlauncher` inside the app's `Contents/MacOS` (keep a backup of the original). Apple refuses the first launch of the swapped bundle - signature behavior, not corruption - so re-sign the bundle once with `codesign --force --deep -s - "/Applications/Prism Launcher.app"`.

## Updating later

Every release also includes the optional update helper: plain-text scripts that stay outside the launcher. The launcher itself still contains only the four patches above. The helper downloads the newest patched build from this repository, checks it against `checksums.txt`, keeps the current file as a backup, and swaps the new one in. It is run by hand unless you turn on one of the options below.

To update now:

- **Windows:** put `update-patcher.ps1` and `update-prism.cmd` in the same folder and double-click `update-prism.cmd`.
- **Linux / Steam Deck:** run `bash update-patcher.sh`.
- **macOS:** run `bash update-patcher.sh`; it downloads the DMG, verifies it, and replaces the app.

To check for an update before Prism starts:

- **Windows:** run `update-launch-enable.cmd` once. It retargets your existing Prism Launcher shortcuts so they run the check first, keeping their names, icons and arguments and saving the originals under `%LocalAppData%\PrismPatcher` for `update-launch-disable.cmd`; if no shortcut points at the install, it creates a **Prism Launcher (patched)** shortcut on the Desktop and in the Start Menu instead. The shortcut checks for a newer build and, if one exists, asks **Update / Cancel / Skip this Update** with Update selected. On a version jump that needs the official update first, Update opens Prism's official updater for that version; when GitHub's API rate limit is spent or nearly spent, Update downloads and opens Prism's official Windows installer for that version instead. The next launch offers the patched build either way. Double-clicking `prismlauncher.exe` directly still skips the check. The helper also turns off Prism's own automatic update check in `prismlauncher_update.cfg` so the built-in updater does not call GitHub's rate-limited API on startup; turning it back on in Prism's settings lasts until the helper runs again, and Prism's manual Check for Updates menu still works. `launch-prism.cmd` does the same check without changing or creating a shortcut.
- **Linux:** `bash update-patcher.sh enable-launch` adds a **Prism Launcher (patched)** entry to the application menu. `bash update-patcher.sh disable-launch` removes it.
- **macOS:** run `bash update-patcher.sh launch` from a shortcut or an Automator app. `enable-launch` prints the command to use.

**Update** installs the new build. **Cancel** leaves the current install alone; in the launch check, Prism then starts as usual. **Skip this Update** does the same and records that release, so the helper stays quiet about it until a newer one appears. `update-patcher.ps1 apply -Yes` on Windows, or `bash update-patcher.sh apply --yes` on Linux and macOS, installs without asking, even a release you skipped before.

On a Windows version jump that needs the official update first, the launch check asks the same three choices. **Update** opens Prism's official updater for the new version, or Prism's official Windows installer for that version when GitHub's API rate limit is spent or nearly spent. The helper itself never swaps the exe or changes the marker; **Cancel** starts the current version, and **Skip this Update** starts it and records the release. Portable Windows copies need the official updater itself, so they are told to wait an hour or switch networks and try again. Once the official update has run, the next launch offers the patched build.

A daily background check is available on Windows (`update-check-enable.cmd`) and Linux (`bash update-patcher.sh enable-check`). macOS does not have one yet, so there the helper runs only when you start it.

## Install

Official first, patched file second - the same order on every platform:

1. Have the official release of the same version installed the ordinary way (Windows installer or official portable zip; the upstream AppImage; the official DMG), and quit the launcher if it is running.
2. Put this release's file on top:
   - Windows: replace the official `prismlauncher.exe` with the attached `PrismLauncher.exe`, keeping a backup of the original.
   - Linux: replace the official AppImage file with the attached one (same name - keep a backup of the original first, and `chmod +x` the new file if the browser stripped the bit).
   - macOS: drag the DMG over Applications, or swap the attached `prismlauncher-macos` into `Contents/MacOS` of the official app and run the re-sign line above.
3. After that, the launcher is yours to set up. The built-in updater may later offer official builds; if it does, install the official update first (it refreshes the runtime files on big version jumps), then put this release's patched file back.

## Provenance

- Base source: the upstream tag above (shallow clone pinned to the tag).
- Patch set: exactly the text in the attached `source-patches-{{TAG}}.patch` (the publicly readable files under `patches/`, concatenated).
- Sha256 of every file: `checksums.txt`.
- Compiler and Qt versions: per platform, the same recipe the official build of that tag uses (read from the tag's own CI configuration).

License: GPL-3.0-only, same as upstream. Rebuild with the upstream source and the attached patch. Personal use - don't ship this as your own launcher.
