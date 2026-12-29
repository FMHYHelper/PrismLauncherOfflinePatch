#!/usr/bin/env bash
# update-patcher.sh - the update helper for the offline-patched Prism
# Launcher build on Linux (AppImage) and macOS (DMG app swap).
#
# This script is NOT part of the launcher. The patched launcher contains
# exactly the four published patches and nothing else - no updater, no
# phone-home - and that is a promise, not an accident: this helper lives
# outside the app and does, by hand, what a user could do by hand:
# download the newest patched build from a repository's Releases, check
# it against checksums.txt, back the old file up, and swap it in.
#
# Modes:
#   apply          interactive update (the default); asks Update / Cancel /
#                  Skip this Update (--yes skips the questions and installs
#                  even a skipped version)
#   launch         check for a newer patched build, ask Update / Cancel /
#                  Skip this Update when one exists, then start Prism
#                  (the mode a launcher entry runs)
#   auto           non-interactive: update when needed, silent when current
#                  (the mode the optional background timer runs)
#   check          report only: installed version vs. latest release
#   enable-check   set up the optional daily background check
#                  (Linux: a systemd user timer; macOS: not yet)
#   disable-check  remove the background timer again
#   enable-launch  add a "Prism Launcher (patched)" entry that runs the
#                  launch check before Prism starts (Linux)
#   disable-launch remove that entry again
#   status         show what is installed and what the timer is
#
# The source repository is baked in per release (the repo the asset came
# from). Override once with --repo owner/name. All it ever talks to is
# GitHub: release pages and download servers of that one repository.
#
# Files:
#   .update-patcher.json  - marker written next to the installed target; its
#                           ignored field records a version the user chose
#                           to skip (a newer release asks again)
#   *.bak-<timestamp>[-N] - backups; they accumulate, delete old ones by hand
#
# Usage:
#   bash update-patcher.sh [mode] [--repo owner/name] [--dir path]
#        [--app "/Applications/Prism Launcher.app"] [--source-dir path] [--yes]
#        [--no-start]

set -u

MARKER=".update-patcher.json"
ASSET_LINUX="PrismLauncher-Linux-x86_64.AppImage"
STABLE="$HOME/.local/share/prism-patcher"
LOGFILE="$STABLE/update-check.log"
MODE="apply"
REPO='{{SOURCE_REPO}}'
DIR=""
APP=""
SRCDIR=""
TMPD=""
YES=""
NO_START=""
LAUNCH_AFTER=0
# globals the flow functions share:
TAG=""
ASSET_NAME=""
ASSET_URL=""
SUMFILE=""
TARGET=""
MAC_APP=""

cleanup() {
  if [ -n "$TMPD" ] && [ -d "$TMPD" ]; then rm -rf "$TMPD"; fi
  # A launch check exits through several branches, including a failed
  # download. Whatever happened, the user still asked for Prism to open.
  if [ "$LAUNCH_AFTER" = "1" ]; then start_prism; fi
}
trap cleanup EXIT

info() { printf '%s\n' "$*"; }
warn() { printf '  note: %s\n' "$*"; }
die()  {
  printf 'error: %s\n' "$*" >&2
  # From a launch entry there is no terminal to read the message; put it on
  # the desktop so a failed chosen update does not look like a silent hang.
  if [ "$LAUNCH_AFTER" = "1" ]; then notify "Update failed: $*"; fi
  exit 1
}
release_error() { printf 'error: %s\n' "$*" >&2; return 1; }

# ------------------------------------------------------------- arguments ----

while [ $# -gt 0 ]; do
  case "$1" in
    apply|launch|auto|check|enable-check|disable-check|enable-launch|disable-launch|status) MODE="$1"; shift ;;
    --repo)       [ $# -ge 2 ] || die "--repo needs a value";      REPO="$2";   shift 2 ;;
    --dir)        [ $# -ge 2 ] || die "--dir needs a value";       DIR="$2";    shift 2 ;;
    --app)        [ $# -ge 2 ] || die "--app needs a value";       APP="$2";    shift 2 ;;
    --source-dir) [ $# -ge 2 ] || die "--source-dir needs a value"; SRCDIR="$2"; shift 2 ;;
    --yes)        YES=1; shift ;;
    --no-start)   NO_START=1; shift ;;
    *) die "unknown argument: $1 (modes: apply | launch | auto | check | enable-check | disable-check | enable-launch | disable-launch | status)" ;;
  esac
done

if [ -n "$SRCDIR" ] && [ ! -d "$SRCDIR" ]; then die "source dir not found: $SRCDIR"; fi
if [ -z "$SRCDIR" ]; then
  case "$REPO" in
    *'{{'*)
      die "This copy of the helper is not configured with a source repository.
Download update-patcher.sh from the Releases page of a
PrismLauncherOfflinePatch repository - the release-page copy carries its
source already - or pass it once with --repo owner/name."
      ;;
  esac
  [ -n "$REPO" ] || die "no source repository given (use --repo owner/name)"
fi

OS="$(uname -s)"
if [ "$OS" != "Linux" ] && [ "$OS" != "Darwin" ]; then
  die "unsupported platform: $OS (this script covers Linux and macOS)"
fi

# -------------------------------------------------------------- helpers ----

add_log() {
  if [ ! -d "$STABLE" ]; then mkdir -p "$STABLE" 2>/dev/null || return 0; fi
  printf '[%s] %s\n' "$(date -u '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOGFILE" 2>/dev/null || true
}

compare_tags() {
  # numeric per-component compare of two Prism tags; prints -1, 0 or 1
  a_raw="$(printf '%s' "$1" | sed -e 's/^[vV]//' -e 's/[^0-9.].*$//' -e 's/\.$//')"
  b_raw="$(printf '%s' "$2" | sed -e 's/^[vV]//' -e 's/[^0-9.].*$//' -e 's/\.$//')"
  oldifs="$IFS"
  IFS='.'
  set -f
  set -- $a_raw; a1="${1:-0}"; a2="${2:-0}"; a3="${3:-0}"
  set -- $b_raw; b1="${1:-0}"; b2="${2:-0}"; b3="${3:-0}"
  set +f
  IFS="$oldifs"
  if [ "$a1" -lt "$b1" ] 2>/dev/null; then printf -- -1; return; fi
  if [ "$a1" -gt "$b1" ] 2>/dev/null; then printf '1'; return; fi
  if [ "$a2" -lt "$b2" ] 2>/dev/null; then printf -- -1; return; fi
  if [ "$a2" -gt "$b2" ] 2>/dev/null; then printf '1'; return; fi
  if [ "$a3" -lt "$b3" ] 2>/dev/null; then printf -- -1; return; fi
  if [ "$a3" -gt "$b3" ] 2>/dev/null; then printf '1'; return; fi
  printf '0'
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  else
    openssl dgst -sha256 -r "$1" | cut -d' ' -f1
  fi
}

expected_sha() { # $1 = asset name; SUMFILE must be set
  # the 'sub' keeps checksums.txt files with Windows line endings readable
  awk -v n="$1" '{ sub(/\r$/, "") } $1 == "SHA256" && $3 == n { print $2; exit }' "$SUMFILE"
}

marker_field() { # $1 = field, $2 = marker path
  sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$2" 2>/dev/null | head -n 1
}

notify() {
  if [ "$OS" = "Linux" ] && command -v notify-send >/dev/null 2>&1; then
    notify-send "Prism Launcher (patched)" "$*" 2>/dev/null || true
  elif [ "$OS" = "Darwin" ] && command -v osascript >/dev/null 2>&1; then
    osascript -e "display notification \"$*\" with title \"Prism Launcher (patched)\"" 2>/dev/null || true
  fi
}

start_prism() {
  # The launch check always ends here. With --no-start (the self-test) it
  # only proves the check path; otherwise the launcher starts detached so
  # the helper can exit.
  [ -n "$NO_START" ] && return 0
  if [ "$OS" = "Darwin" ]; then
    [ -n "$MAC_APP" ] || return 0
    open "$MAC_APP" >/dev/null 2>&1 &
    return 0
  fi
  [ -n "$TARGET" ] || return 0
  if command -v setsid >/dev/null 2>&1; then
    setsid "$TARGET" >/dev/null 2>&1 &
  else
    nohup "$TARGET" >/dev/null 2>&1 &
  fi
}

enable_launch() {
  if [ "$OS" = "Darwin" ]; then
    info "macOS: make a shortcut that runs this command at launch:"
    info "  bash \"$(cd "$(dirname "$0")" && pwd)/update-patcher.sh\" launch"
    info "The launch check works today; a Finder app wrapper is not built yet."
    return 0
  fi
  find_linux_target
  mkdir -p "$STABLE" || die "could not create $STABLE"
  SRC="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
  if [ "$SRC" != "$STABLE/update-patcher.sh" ]; then
    cp "$SRC" "$STABLE/update-patcher.sh" || die "could not copy the script"
  fi
  chmod 755 "$STABLE/update-patcher.sh" 2>/dev/null || true
  mkdir -p "$HOME/.local/share/applications" || die "could not create the application menu folder"
  ENTRY="$HOME/.local/share/applications/prism-launcher-patched.desktop"
  cat > "$ENTRY" <<EOF
[Desktop Entry]
Type=Application
Name=Prism Launcher (patched)
Comment=Check for a newer patched build, then start Prism Launcher
Exec=bash "$STABLE/update-patcher.sh" launch --dir "$(dirname "$TARGET")"
Icon=applications-games
Terminal=false
Categories=Game;
EOF
  chmod 755 "$ENTRY" 2>/dev/null || true
  add_log "launch check enabled for $(dirname "$TARGET")"
  info "Launch check is on: 'Prism Launcher (patched)' is in your application menu."
  info "It asks before updating; Cancel still starts the current version."
}

disable_launch() {
  if [ "$OS" = "Darwin" ]; then
    info "Nothing to remove on macOS; delete the shortcut you made by hand."
    return 0
  fi
  ENTRY="$HOME/.local/share/applications/prism-launcher-patched.desktop"
  if [ -f "$ENTRY" ]; then
    rm -f "$ENTRY"
    add_log "launch check disabled"
    info "Launch entry removed."
  else
    info "Launch check is already off; nothing to do."
  fi
}

ask_choice() { # $1 = version; prints one of: update | cancel | ignore
  # The three answers:
  #   update - fetch, verify and swap now
  #   cancel - do nothing until the next check
  #   ignore - record this exact version so it stops being suggested
  #            (a newer version asks again)
  # A desktop dialog first where one exists, the terminal otherwise, and
  # "cancel" - the answer that changes nothing - whenever no question can
  # be asked at all (CI, or no terminal and no desktop dialog). Never hangs.
  if [ -n "${CI:-}" ]; then printf 'cancel\n'; return; fi
  if [ "$OS" = "Darwin" ] && command -v osascript >/dev/null 2>&1; then
    local btn
    btn="$(osascript -e "display dialog \"Update to $1 now?\" with title \"Prism Launcher (patched)\" buttons {\"Update\", \"Cancel\", \"Skip this Update\"} default button \"Update\"" 2>/dev/null |
      sed -n 's/.*button returned://p')"
    case "$btn" in
      Update)              printf 'update\n'; return ;;
      "Skip this Update")  printf 'ignore\n'; return ;;
      Cancel)              printf 'cancel\n'; return ;;
      *) ;;  # osascript could not show a dialog - ask in the terminal
    esac
  fi
  if [ "$OS" = "Linux" ] && command -v kdialog >/dev/null 2>&1; then
    local pick rc
    pick="$(kdialog --title 'Prism Launcher (patched)' --menu "Update to $1 now?" \
      update 'Update' cancel 'Cancel' skip 'Skip this Update' 2>/dev/null)"
    rc=$?
    if [ "$rc" -eq 0 ]; then
      case "$pick" in
        update) printf 'update\n'; return ;;
        skip)   printf 'ignore\n'; return ;;
        *)      printf 'cancel\n'; return ;;
      esac
    fi
    if [ "$rc" -eq 1 ]; then printf 'cancel\n'; return; fi
    # any other kdialog failure (no display) - try the next dialog
  fi
  if [ "$OS" = "Linux" ] && command -v zenity >/dev/null 2>&1; then
    local pick rc
    pick="$(zenity --list --title 'Prism Launcher (patched)' --text "Update to $1 now?" \
      --column Choice 'Update' 'Cancel' 'Skip this Update' 2>/dev/null)"
    rc=$?
    if [ "$rc" -eq 0 ]; then
      case "$pick" in
        Update)              printf 'update\n'; return ;;
        "Skip this Update")  printf 'ignore\n'; return ;;
        *)                   printf 'cancel\n'; return ;;
      esac
    fi
    if [ "$rc" -eq 1 ]; then printf 'cancel\n'; return; fi
    # any other zenity failure (no display) - ask in the terminal
  fi
  if [ ! -t 0 ]; then printf 'cancel\n'; return; fi
  printf 'Update to %s now? [Enter = update, s = skip this update, anything else = cancel] ' "$1"
  local answer
  read -r answer || { printf 'cancel\n'; return; }
  case "$answer" in
    [Ss]|sk*|Sk*|SK*)    printf 'ignore\n' ;;
    [Nn]|n*|[Cc]|c*)     printf 'cancel\n' ;;
    *)                   printf 'update\n' ;;
  esac
}

write_ignore() { # $1 = marker path; TAG is the version to record
  # Records "the user chose to skip this exact version" on the marker,
  # keeping every field it already carries.
  local mpath="$1" old_tag asset_ sha_ repo_ target_ at_ helper_
  old_tag="$(marker_field tag "$mpath" || true)"
  asset_="$(marker_field asset "$mpath" || true)"
  sha_="$(marker_field sha256 "$mpath" || true)"
  repo_="$(marker_field repo "$mpath" || true)"
  target_="$(marker_field target "$mpath" || true)"
  at_="$(marker_field installed_at "$mpath" || true)"
  helper_="$(marker_field helper "$mpath" || true)"
  printf '{"tag":"%s","asset":"%s","sha256":"%s","repo":"%s","target":"%s","installed_at":"%s","helper":"%s","ignored":"%s","ignored_at":"%s"}\n' \
    "$old_tag" "$asset_" "$sha_" "$repo_" "$target_" "$at_" "$helper_" \
    "$TAG" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" > "$mpath" \
    || die "could not write the marker file"
}

fetch() { # $1 = url, $2 = output file
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 -o "$2" "$1" || die "download failed: $1"
  else
    wget -qO "$2" "$1" || die "download failed: $1"
  fi
}

# ---- release info ----------------------------------------------------------
# sets TAG, ASSET_NAME, ASSET_URL. With --source-dir the "release" is a local
# directory (assets + checksums.txt + tag.txt): used by the kit's self-test
# and rigs; no network involved.

get_latest_tag() {
  # GitHub redirects /releases/latest to /releases/tag/<tag>. Following
  # that redirect does not use GitHub's API, so an exhausted API budget
  # cannot block the update check.
  local url="https://github.com/$REPO/releases/latest" final="" hdrs=""
  if command -v curl >/dev/null 2>&1; then
    final="$(curl -fsSIL --connect-timeout 5 --max-time 20 -o /dev/null -w '%{url_effective}' "$url" 2>/dev/null)" || final=""
  fi
  if [ -z "$final" ] && command -v wget >/dev/null 2>&1; then
    hdrs="$(wget --server-response --spider --max-redirect=0 --timeout=20 --tries=1 \
      -U 'prism-patch-update-helper' "$url" 2>&1 || true)"
    final="$(printf '%s\n' "$hdrs" | sed -n 's/^[[:space:]]*[Ll]ocation:[[:space:]]*//p' \
      | tail -n 1 | tr -d '\r')"
  fi
  case "$final" in
    */releases/tag/*) ;;
    *) return 1 ;;
  esac
  final="${final#*/releases/tag/}"
  final="${final%%[?#]*}"
  final="${final%/}"
  [ -n "$final" ] || return 1
  printf '%s' "$final"
}

get_release() {
  if [ -n "$SRCDIR" ]; then
    [ -f "$SRCDIR/tag.txt" ] || { release_error "tag.txt missing in $SRCDIR"; return 1; }
    TAG="$(tr -d ' \r\n' < "$SRCDIR/tag.txt")"
    if [ "$OS" = "Linux" ]; then ASSET_NAME="$ASSET_LINUX"; else ASSET_NAME="PrismLauncher-macOS-$TAG.dmg"; fi
    [ -f "$SRCDIR/$ASSET_NAME" ] || { release_error "this test release has no $ASSET_NAME"; return 1; }
    ASSET_URL="$SRCDIR/$ASSET_NAME"
    return 0
  fi
  command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || \
    { release_error "need curl or wget to reach GitHub"; return 1; }
  TAG="$(get_latest_tag)" || \
    { release_error "could not read the latest release tag for $REPO from GitHub (no release published, or no network)"; return 1; }
  if [ "$OS" = "Linux" ]; then ASSET_NAME="$ASSET_LINUX"; else ASSET_NAME="PrismLauncher-macOS-$TAG.dmg"; fi
  ASSET_URL="https://github.com/$REPO/releases/download/$TAG/$ASSET_NAME"
}

# ---- Linux: locate, download, verify, swap ------------------------------------

find_linux_target() {
  if [ -n "$DIR" ]; then
    [ -f "$DIR/$ASSET_LINUX" ] || die "no $ASSET_LINUX in $DIR"
    TARGET="$DIR/$ASSET_LINUX"
    return 0
  fi
  # the recorded marker knows where it installed - the normal case after
  # the first manual run
  for d in "$HOME/Applications" "$HOME/.local/bin" "$HOME/bin" "$HOME/Desktop"; do
    if [ -f "$d/$ASSET_LINUX" ] && [ -f "$d/$MARKER" ]; then
      TARGET="$d/$ASSET_LINUX"
      return 0
    fi
  done
  if [ "$MODE" = "auto" ] || [ "$MODE" = "launch" ]; then
    die "cannot locate the patched AppImage (no --dir, no marker). Run 'bash update-patcher.sh apply' once first."
  fi
  info "Where is your patched AppImage? Common spots:"
  info "  $HOME/Applications/$ASSET_LINUX"
  printf 'path (file or folder, empty = %s): ' "$HOME/Applications/$ASSET_LINUX"
  read -r answer
  d="${answer:-$HOME/Applications/$ASSET_LINUX}"
  if [ -f "$d" ]; then TARGET="$d"; return 0; fi
  if [ -f "$d/$ASSET_LINUX" ]; then TARGET="$d/$ASSET_LINUX"; return 0; fi
  die "no AppImage found at $d"
}

install_linux() {
  TARGET_DIR="$(dirname "$TARGET")"
  TMPD="$(mktemp -d "$TARGET_DIR/.update-patcher.tmp-XXXXXX")" || die "could not create a temp dir next to the AppImage"
  if [ -n "$SRCDIR" ]; then
    SUMFILE="$SRCDIR/checksums.txt"
    cp "$SRCDIR/$ASSET_NAME" "$TMPD/$ASSET_NAME" || die "copy from the test release failed"
  else
    info "  downloading $ASSET_NAME + checksums.txt ..."
    fetch "$ASSET_URL" "$TMPD/$ASSET_NAME"
    fetch "https://github.com/$REPO/releases/download/$TAG/checksums.txt" "$TMPD/checksums.txt"
    SUMFILE="$TMPD/checksums.txt"
  fi
  EXPECTED="$(expected_sha "$ASSET_NAME")"
  [ -n "$EXPECTED" ] || die "checksums.txt has no entry for $ASSET_NAME"
  GOT="$(sha256_of "$TMPD/$ASSET_NAME")"
  if [ "$GOT" != "$EXPECTED" ]; then
    die "checksum mismatch for $ASSET_NAME - expected $EXPECTED, got $GOT. Nothing was changed."
  fi
  info "  checksum verified."
  if [ -f "$TARGET" ]; then
    BACKUP="$TARGET.bak-$(date '+%Y%m%d-%H%M%S')"
    # Two updates in the same second still get distinct backups.
    local bak_base="$BACKUP" bak_n=1
    while [ -e "$BACKUP" ]; do
      BACKUP="$bak_base-$bak_n"
      bak_n=$((bak_n + 1))
    done
    mv "$TARGET" "$BACKUP" || die "could not move the current AppImage aside"
    info "  old file kept as $(basename "$BACKUP")"
  fi
  if ! cp "$TMPD/$ASSET_NAME" "$TARGET"; then
    [ -n "${BACKUP:-}" ] && [ -f "$BACKUP" ] && mv "$BACKUP" "$TARGET"
    die "could not place the new AppImage (the old one was put back)"
  fi
  if ! chmod 755 "$TARGET"; then
    rm -f "$TARGET"
    [ -n "${BACKUP:-}" ] && [ -f "$BACKUP" ] && mv "$BACKUP" "$TARGET"
    die "could not set the executable bit (the old one was put back)"
  fi
  GOT="$(sha256_of "$TARGET")"
  if [ "$GOT" != "$EXPECTED" ]; then
    rm -f "$TARGET"
    [ -n "${BACKUP:-}" ] && [ -f "$BACKUP" ] && mv "$BACKUP" "$TARGET"
    die "the swapped file does not match the checksum - the old one was put back"
  fi
  # an ignore of an OLDER version carries forward; installing the ignored
  # version itself is what clears it
  OLD_IGN="$(marker_field ignored "$TARGET_DIR/$MARKER" || true)"
  if [ "$OLD_IGN" = "$TAG" ]; then OLD_IGN=""; fi
  if [ -n "$OLD_IGN" ]; then
    printf '{"tag":"%s","asset":"%s","sha256":"%s","repo":"%s","target":"%s","installed_at":"%s","helper":"kit-34","ignored":"%s"}\n' \
      "$TAG" "$ASSET_NAME" "$GOT" "$REPO" "$TARGET" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$OLD_IGN" > "$TARGET_DIR/$MARKER" \
      || die "could not write the marker file"
  else
    printf '{"tag":"%s","asset":"%s","sha256":"%s","repo":"%s","target":"%s","installed_at":"%s","helper":"kit-34"}\n' \
      "$TAG" "$ASSET_NAME" "$GOT" "$REPO" "$TARGET" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" > "$TARGET_DIR/$MARKER" \
      || die "could not write the marker file"
  fi
  info "  done - the patched launcher is now $TAG. Menu entries and Steam links"
  info "  keep working: the file name never changed."
  add_log "updated to $TAG"
}

# ---- macOS: locate, mount, verify, swap ---------------------------------------

find_mac_target() {
  if [ -n "$APP" ]; then
    [ -d "$APP" ] || die "app bundle not found: $APP"
    MAC_APP="$APP"
    return 0
  fi
  for a in "/Applications/Prism Launcher.app" "$HOME/Applications/Prism Launcher.app"; do
    if [ -d "$a" ]; then MAC_APP="$a"; return 0; fi
  done
  if [ "$MODE" = "auto" ] || [ "$MODE" = "launch" ]; then
    die "cannot find Prism Launcher.app. Run 'bash update-patcher.sh apply' once (it remembers)."
  fi
  printf 'path of the installed app (empty = /Applications/Prism Launcher.app): '
  read -r answer
  a="${answer:-/Applications/Prism Launcher.app}"
  [ -d "$a" ] || die "no app bundle at $a"
  MAC_APP="$a"
}

install_macos() {
  APP_DIR="$(dirname "$MAC_APP")"
  TMPD="$(mktemp -d "${TMPDIR:-/tmp}/prism-patcher.XXXXXX")" || die "could not create a temp dir"
  if [ -n "$SRCDIR" ]; then
    DMG="$SRCDIR/$ASSET_NAME"
    SUMFILE="$SRCDIR/checksums.txt"
  else
    info "  downloading $ASSET_NAME + checksums.txt ..."
    fetch "$ASSET_URL" "$TMPD/$ASSET_NAME"
    fetch "https://github.com/$REPO/releases/download/$TAG/checksums.txt" "$TMPD/checksums.txt"
    DMG="$TMPD/$ASSET_NAME"
    SUMFILE="$TMPD/checksums.txt"
  fi
  EXPECTED="$(expected_sha "$ASSET_NAME")"
  [ -n "$EXPECTED" ] || die "checksums.txt has no entry for $ASSET_NAME"
  GOT="$(sha256_of "$DMG")"
  if [ "$GOT" != "$EXPECTED" ]; then
    die "checksum mismatch for $ASSET_NAME - expected $EXPECTED, got $GOT. Nothing was changed."
  fi
  info "  checksum verified."
  info "  mounting the DMG ..."
  MOUNT_OUT="$(hdiutil attach -nobrowse -readonly "$DMG")" || die "hdiutil could not mount the DMG"
  VOL="$(printf '%s\n' "$MOUNT_OUT" | awk -F'\t' '/\/Volumes\// {print $NF}' | tail -n 1)"
  if [ -z "$VOL" ]; then die "could not find the mounted volume"; fi
  SRC_APP="$(find "$VOL" -maxdepth 1 -type d -iname '*.app' | head -n 1)"
  if [ -z "$SRC_APP" ]; then
    hdiutil detach "$VOL" >/dev/null 2>&1 || true
    die "no .app inside the DMG"
  fi
  info "  found $(basename "$SRC_APP") - swapping into $APP_DIR ..."
  BACKUP="${MAC_APP%.app} (backup $(date '+%Y%m%d-%H%M%S')).app"
  # Two updates in the same second still get distinct backups.
  local bak_base="${BACKUP%.app}" bak_n=1
  while [ -e "$BACKUP" ]; do
    BACKUP="$bak_base-$bak_n.app"
    bak_n=$((bak_n + 1))
  done
  mv "$MAC_APP" "$BACKUP" || { hdiutil detach "$VOL" >/dev/null 2>&1 || true; die "could not move the current app aside"; }
  if command -v ditto >/dev/null 2>&1; then
    ditto "$SRC_APP" "$MAC_APP" || { rm -rf "$MAC_APP"; mv "$BACKUP" "$MAC_APP"; hdiutil detach "$VOL" >/dev/null 2>&1 || true; die "copy failed; the old app was put back"; }
  else
    cp -R "$SRC_APP" "$MAC_APP" || { rm -rf "$MAC_APP"; mv "$BACKUP" "$MAC_APP"; hdiutil detach "$VOL" >/dev/null 2>&1 || true; die "copy failed; the old app was put back"; }
  fi
  NEWVER="$(defaults read "$MAC_APP/Contents/Info" CFBundleShortVersionString 2>/dev/null || true)"
  hdiutil detach "$VOL" >/dev/null 2>&1 || { sleep 2; hdiutil detach "$VOL" >/dev/null 2>&1 || warn "the DMG volume may still be mounted (eject it by hand)"; }
  if [ "$NEWVER" != "$TAG" ]; then
    rm -rf "$MAC_APP"
    mv "$BACKUP" "$MAC_APP"
    die "the installed app reports version '$NEWVER', expected '$TAG'; the old app was put back"
  fi
  # an ignore of an OLDER version carries forward; installing the ignored
  # version itself is what clears it
  OLD_IGN="$(marker_field ignored "$APP_DIR/$MARKER" || true)"
  if [ "$OLD_IGN" = "$TAG" ]; then OLD_IGN=""; fi
  if [ -n "$OLD_IGN" ]; then
    printf '{"tag":"%s","asset":"%s","sha256":"%s","repo":"%s","target":"%s","installed_at":"%s","helper":"kit-34","ignored":"%s"}\n' \
      "$TAG" "$ASSET_NAME" "$GOT" "$REPO" "$MAC_APP" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$OLD_IGN" > "$APP_DIR/$MARKER" \
      || die "could not write the marker file"
  else
    printf '{"tag":"%s","asset":"%s","sha256":"%s","repo":"%s","target":"%s","installed_at":"%s","helper":"kit-34"}\n' \
      "$TAG" "$ASSET_NAME" "$GOT" "$REPO" "$MAC_APP" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" > "$APP_DIR/$MARKER" \
      || die "could not write the marker file"
  fi
  info "  old app kept as $(basename "$BACKUP")"
  info "  done - the patched launcher is now $TAG."
  info "  Files fetched by a script carry no quarantine mark, so Gatekeeper"
  info "  should not ask at the next launch."
  add_log "updated to $TAG"
}

# ---- background check (Linux systemd user timer; macOS: not yet) ---------------

enable_check() {
  if [ "$OS" = "Darwin" ]; then
    info "The background check is not available on macOS yet (still planned)."
    info "The manual update works today: run this script without arguments."
    return 0
  fi
  command -v systemctl >/dev/null 2>&1 || die "systemctl not found - the background check needs systemd"
  find_linux_target
  mkdir -p "$STABLE" || die "could not create $STABLE"
  SRC="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
  if [ "$SRC" != "$STABLE/update-patcher.sh" ]; then
    cp "$SRC" "$STABLE/update-patcher.sh" || die "could not copy the script"
  fi
  chmod 755 "$STABLE/update-patcher.sh" 2>/dev/null || true
  mkdir -p "$HOME/.config/systemd/user" || die "could not create the systemd user dir"
  EXTRA=""
  case "$REPO" in *'{{'*) ;; *) EXTRA="--repo $REPO" ;; esac
  TDIR="$(dirname "$TARGET")"
  cat > "$HOME/.config/systemd/user/prism-patch-update.service" <<EOF
[Unit]
Description=Prism Launcher patched-build update check
[Service]
Type=oneshot
ExecStart=$STABLE/update-patcher.sh auto --dir "$TDIR" $EXTRA
EOF
  cat > "$HOME/.config/systemd/user/prism-patch-update.timer" <<EOF
[Unit]
Description=Daily check for patched Prism Launcher updates
[Timer]
OnCalendar=daily
RandomizedDelaySec=45m
Persistent=true
[Install]
WantedBy=timers.target
EOF
  systemctl --user daemon-reload || die "systemctl --user daemon-reload failed (needs a desktop session)"
  systemctl --user enable --now prism-patch-update.timer || die "could not enable the timer"
  add_log "background check enabled (daily, randomized by 45m, catch-up when the machine was off)"
  info "Background check is on: a systemd user timer runs this script daily in"
  info "auto mode. On Linux the swap is safe even while the launcher runs - the"
  info "new version starts at the next launch. It stays silent about a version"
  info "you chose to skip. Everything it does lands in"
  info "  $LOGFILE"
  info "Remove it anytime: bash update-patcher.sh disable-check"
}

disable_check() {
  if [ "$OS" = "Darwin" ]; then
    info "Nothing is installed on macOS yet; nothing to remove."
    return 0
  fi
  if systemctl --user disable --now prism-patch-update.timer 2>/dev/null; then
    add_log "background check disabled"
    info "Background timer removed."
  else
    info "Background check is already off; nothing to do."
  fi
  rm -f "$HOME/.config/systemd/user/prism-patch-update.service" \
        "$HOME/.config/systemd/user/prism-patch-update.timer"
  systemctl --user daemon-reload 2>/dev/null || true
}

# ------------------------------------------------------------------ main ----

case "$MODE" in

  check)
    get_release || exit 1
    if [ "$OS" = "Linux" ]; then
      find_linux_target
      MPATH="$(dirname "$TARGET")/$MARKER"
    else
      find_mac_target
      MPATH="$(dirname "$MAC_APP")/$MARKER"
    fi
    INSTALLED="$(marker_field tag "$MPATH" || true)"
    info "Latest patched release:  $TAG   (source: $REPO)"
    if [ -n "$INSTALLED" ]; then
      info "Installed here:          $INSTALLED (marker)"
    else
      info "Installed here:          unknown (no marker yet - run apply once)"
    fi
    if [ -n "$INSTALLED" ] && [ "$(compare_tags "$INSTALLED" "$TAG")" != "-1" ]; then
      info "This install is up to date."
    elif [ "$(marker_field ignored "$MPATH" || true)" = "$TAG" ]; then
      info "The update to $TAG is the one you chose to skip -"
      info "'apply --yes' installs it anyway."
    else
      info "An update is available - run: bash update-patcher.sh apply"
    fi
    ;;

  apply)
    # Interactive update. The question comes before any download (a declined
    # update costs nothing), with three answers: update now, cancel, or
    # ignore this exact version. --yes skips the question and installs even
    # an ignored version.
    get_release || exit 1
    if [ "$OS" = "Linux" ]; then
      find_linux_target
      MPATH="$(dirname "$TARGET")/$MARKER"
    else
      find_mac_target
      MPATH="$(dirname "$MAC_APP")/$MARKER"
    fi
    if [ -z "$YES" ] && [ "$(marker_field ignored "$MPATH" || true)" = "$TAG" ]; then
      info "You chose to skip $TAG, so the helper does not suggest it again."
      info "The next patched release will ask normally. To install this one anyway:"
      info "  bash update-patcher.sh apply --yes"
      info "Nothing was changed."
      exit 0
    fi
    info "Latest patched release: $TAG (source: $REPO)"
    info "What changed: https://github.com/$REPO/releases/tag/$TAG"
    info ""
    if [ "$OS" = "Linux" ]; then
      info "Target: $TARGET"
      info "The swap is safe while the launcher runs (it executes from its own"
      info "mounted copy); the new version starts at the next launch."
    else
      info "Target: $MAC_APP"
    fi
    if [ -n "$YES" ]; then choice="update"; else choice="$(ask_choice "$TAG")"; fi
    case "$choice" in
      update)
        if [ "$OS" = "Darwin" ] && [ -z "$YES" ] && \
           pgrep -f "Prism Launcher.app/Contents/MacOS" >/dev/null 2>&1; then
          info "  Prism Launcher is running. Close it, then press Enter (Ctrl+C to abort)."
          read -r dummy || true
        fi
        if [ "$OS" = "Linux" ]; then install_linux; else install_macos; fi ;;
      ignore)
        if [ -f "$MPATH" ]; then
          write_ignore "$MPATH"
          info "  $TAG will not be suggested again (a newer version still asks;"
          info "  'apply --yes' installs it anyway)."
          add_log "update $TAG skipped (user choice)"
        else
          info "  nothing was changed (there is no marker to remember the skip)."
        fi ;;
      *) info "cancelled; nothing changed." ;;
    esac
    ;;

  launch)
    # Runs before Prism starts. A newer patched build asks with the three
    # choices; anything else (no update, no network, a newer official
    # install) just starts the current launcher. LAUNCH_AFTER makes the
    # EXIT trap start Prism even when a chosen update fails partway (and
    # makes die() put its message on the desktop).
    LAUNCH_AFTER=1
    if [ "$OS" = "Linux" ]; then
      find_linux_target
      MPATH="$(dirname "$TARGET")/$MARKER"
    else
      find_mac_target
      MPATH="$(dirname "$MAC_APP")/$MARKER"
    fi
    if [ "$OS" = "Darwin" ] && pgrep -f "Prism Launcher.app/Contents/MacOS" >/dev/null 2>&1; then
      exit 0
    fi
    if ! get_release; then
      add_log "launch check skipped: could not read the latest release"
      exit 0
    fi
    INSTALLED="$(marker_field tag "$MPATH" || true)"
    MSHA="$(marker_field sha256 "$MPATH" || true)"
    if [ "$OS" = "Linux" ]; then
      CURSHA="$(sha256_of "$TARGET")"
      INTACT="$([ "$CURSHA" = "$MSHA" ] && printf 'yes' || printf 'no')"
    else
      CURVER="$(defaults read "$MAC_APP/Contents/Info" CFBundleShortVersionString 2>/dev/null || true)"
      INTACT="$([ "$CURVER" = "$INSTALLED" ] && printf 'yes' || printf 'no')"
    fi
    if [ "$INTACT" = "yes" ] && [ -n "$INSTALLED" ] && [ "$(compare_tags "$INSTALLED" "$TAG")" != "-1" ]; then
      exit 0
    fi
    if [ "$INTACT" != "yes" ]; then
      if [ "$OS" = "Darwin" ]; then
        NATIVE="$CURVER"
      elif command -v timeout >/dev/null 2>&1; then
        NATIVE="$(timeout 8 "$TARGET" --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)*' | head -n 1 | cut -d. -f1-3 || true)"
      else
        NATIVE="$("$TARGET" --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)*' | head -n 1 | cut -d. -f1-3 || true)"
      fi
      if [ -n "$NATIVE" ] && [ "$(compare_tags "$NATIVE" "$TAG")" = "1" ]; then
        add_log "launch: official $NATIVE is newer than $TAG; starting current"
        exit 0
      fi
    fi
    if [ "$(marker_field ignored "$MPATH" || true)" = "$TAG" ] && [ -z "$YES" ]; then
      add_log "launch: $TAG skipped (user choice)"
      exit 0
    fi
    info "Latest patched release: $TAG (installed: ${INSTALLED:-unknown})"
    if [ -n "$YES" ]; then choice="update"; else choice="$(ask_choice "$TAG")"; fi
    case "$choice" in
      update)
        if [ "$OS" = "Linux" ]; then install_linux; else install_macos; fi
        ;;
      ignore)
        if [ -f "$MPATH" ]; then
          write_ignore "$MPATH"
          info "  $TAG will not be suggested again (a newer version still asks)."
          add_log "launch: update $TAG skipped (user choice)"
        else
          info "  nothing was changed."
        fi
        ;;
      *)
        add_log "launch: update $TAG cancelled"
        ;;
    esac
    exit 0
    ;;

  auto)
    # Non-interactive: silent when current, updates when it can, defers with
    # a notification when a swap must wait. Needs the marker from a first
    # manual run (or the --dir/--app flag).
    get_release || exit 1
    if [ "$OS" = "Linux" ]; then
      find_linux_target
      MPATH="$(dirname "$TARGET")/$MARKER"
    else
      find_mac_target
      MPATH="$(dirname "$MAC_APP")/$MARKER"
    fi
    INSTALLED="$(marker_field tag "$MPATH" || true)"
    MSHA="$(marker_field sha256 "$MPATH" || true)"
    if [ -z "$INSTALLED" ]; then
      add_log "no marker at $MPATH - run apply once first"
      info "auto mode needs a first manual run to learn the install location."
      info "Run: bash update-patcher.sh apply"
      exit 0
    fi
    if [ "$OS" = "Linux" ]; then
      CURSHA="$(sha256_of "$TARGET")"
      INTACT="$([ "$CURSHA" = "$MSHA" ] && printf 'yes' || printf 'no')"
    else
      # on macOS the marker's sha256 is the DMG's, so integrity is judged by
      # the app's own reported version instead
      CURVER="$(defaults read "$MAC_APP/Contents/Info" CFBundleShortVersionString 2>/dev/null || true)"
      INTACT="$([ "$CURVER" = "$INSTALLED" ] && printf 'yes' || printf 'no')"
    fi
    if [ "$INTACT" != "yes" ]; then
      # the file changed underneath the marker: a manual replace, or the
      # official update ran. Never downgrade a NEWER official install to an
      # older patched build - that would break nothing on Linux/macOS (their
      # builds carry their own runtime), but it would confuse the version
      # bookkeeping; wait for the copy to publish the matching patched build.
      if [ "$OS" = "Darwin" ]; then
        NATIVE="$CURVER"
      else
        NATIVE="$(timeout 15 "$TARGET" --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)*' | head -n 1 | cut -d. -f1-3 || true)"
      fi
      if [ -n "$NATIVE" ] && [ "$(compare_tags "$NATIVE" "$TAG")" = "1" ]; then
        add_log "official $NATIVE is newer than the newest patched build ($TAG); waiting"
        exit 0
      fi
      add_log "the target no longer matches the marker (installed $INSTALLED); re-applying $TAG"
    fi
    if [ "$INTACT" = "yes" ] && [ "$(compare_tags "$INSTALLED" "$TAG")" != "-1" ]; then
      exit 0   # current; the scheduled run ends here without a peep
    fi
    if [ "$(marker_field ignored "$MPATH" || true)" = "$TAG" ]; then
      # the user said no to exactly this version; the scheduled run stays
      # silent until a NEWER release asks
      add_log "update $TAG skipped: it is the version you chose to skip (apply --yes installs it anyway)"
      exit 0
    fi
    if [ "$OS" = "Darwin" ] && pgrep -f "Prism Launcher.app/Contents/MacOS" >/dev/null 2>&1; then
      notify "Update to $TAG is ready - close Prism, then run the update script"
      add_log "update $TAG deferred: the launcher was running"
      info "deferred - will try again on the next scheduled run."
      exit 0
    fi
    if [ "$OS" = "Linux" ]; then install_linux; else install_macos; fi
    notify "Prism Launcher (patched) updated to $TAG"
    ;;

  enable-check)  enable_check ;;
  disable-check) disable_check ;;
  enable-launch) enable_launch ;;
  disable-launch) disable_launch ;;

  status)
    info "Source repository:  $REPO"
    get_release || exit 1
    if [ "$OS" = "Linux" ]; then
      find_linux_target
      MPATH="$(dirname "$TARGET")/$MARKER"
    else
      find_mac_target
      MPATH="$(dirname "$MAC_APP")/$MARKER"
    fi
    INSTALLED="$(marker_field tag "$MPATH" || true)"
    info "Latest release:     $TAG"
    if [ -n "$INSTALLED" ]; then info "Installed:          $INSTALLED (marker)"; else info "Installed:          unknown (no marker)"; fi
    IGN="$(marker_field ignored "$MPATH" || true)"
    if [ -n "$IGN" ]; then info "Skipped version:    $IGN"; fi
    if [ "$OS" = "Linux" ]; then
      ST="$(systemctl --user is-enabled prism-patch-update.timer 2>/dev/null || true)"
      info "Background timer:   ${ST:-not installed}"
    else
      info "Background timer:   not yet on macOS"
    fi
    info "Log:                $LOGFILE"
    ;;

  *)
    die "unknown mode '$MODE'. Use: apply | launch | auto | check | enable-check | disable-check | enable-launch | disable-launch | status"
    ;;
esac
