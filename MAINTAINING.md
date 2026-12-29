# Maintaining this template

Repositories created from this template are meant to be edited freely - via the
web UI or however you like. This file is for whoever maintains the *original*
template branch itself.

Most days this repo runs itself and you touch nothing. The daily run either
verifies the patch against the newest upstream release and updates one
bookkeeping line (`.state/last-build.json`) - this repository publishes
**nothing** - or, in an already-handled state, just keeps the heartbeat alive.
That bookkeeping commit is expected - remove the `schedule:` block
in the workflow file if you ever want the repo to stay completely silent instead.

## Why the template itself publishes nothing

The template is deliberately binary-free: it is a patch-delivery tool, and the
patched exe is produced by whoever uses it, in their own repository. Two
mechanisms in the workflow enforce that:

- The `Publish release` step is gated on `vars.no_binaries != 'true'`. Set the
  repository **variable** `no_binaries` (not a secret) to `true` on any
  repository that must never host builds - currently only this template.
  Repositories created with **Use this template** start without the variable
  and therefore publish releases there, exactly as their user expects.
- The decision script receives the same flag via `PRISM_PUBLISH` and switches
  to state-driven behavior (catch-up). In publishing repositories it applies
  the stricter rule that a tag only counts as handled if a release for it
  exists in that repository - this covers copies that inherit the template's
  `.state/last-build.json` with no release history of their own.
- The build matrix itself still runs here: it proves the patches keep
  applying to real upstream tags, and then nothing is published. The
  finalize job treats a skipped publish as normal for exactly this reason.

## Editing the template

1. Before authoring any change, absorb the bookkeeping commits first:

   ```
   git fetch public && git merge --ff-only public/main
   ```

2. Make your edits on your own working copy, commit them, then push to your
   public mirror. Web-editor commits on the public mirror will appear under
   whichever account was logged in - avoid that if you want a neutral history.

3. Never force-push the public branch; people create their own projects from it.

## Patch inventory

Every behavioral difference between the built exe and upstream lives in a
public file under `patches/`. The rules:

- One numbered patch file per coherent change (`NNN-short-name.patch`), plain
  unified diff against an exact upstream tag, written to apply after the
  lower-numbered files (the build applies them in sorted name order).
- Every patch is described in two places, kept in step with the code: the
  README section *What the patch changes*, and the release notes produced
  from `docs/release-notes-template.md`. A release shipping a patch that is
  not described in both is a bug.
- No behavior change outside `patches/`: no hidden fork, no source edits in
  the workflow's build step. The release's `source-patches-<tag>.patch`
  bundle is the complete inventory of what the exe differs by.
- Adding one: draft against a throwaway clone of the exact upstream tag,
  apply-test in CI order (`git apply --check` then `git apply`, ascending),
  update README + release-notes template + this list in the same commit,
  then push with the usual fetch/ff-only discipline.
- Any change a downstream copy should receive - a new or edited patch file,
  workflow, script, doc or README fix - also bumps the single-line number in
  `KIT-VERSION` by 1, **in the same commit**. That number is the only signal
  the template-update check in every copy compares (see the README section
  *Keeping your copy in step with the template*), so a kit change without its
  bump is a bug: every copy stays silently out of date.

## Commit identity

This repo intentionally carries no maintainer identity in its history. Use any
neutral commit identity you like locally; nothing here should link to a person.
The automation commits as the standard GitHub Actions identity.

## Provenance

`docs/fingerprint.txt` holds two values that the producer of each bundle uses to
verify their own builds. Both are opaque by design: one is a hash with no public
preimage, the other a public verification key. They are not decoded here and
should not be.

## Multi-platform builds (kit 6, release shape reshaped in kit 9)

Since kit 6 a run builds every platform the official release leads with, in
parallel, and pools them into one release per tag:

- **Windows-MSVC** (`windows-2022`): the bare `PrismLauncher.exe`, a
  drop-in for the official `prismlauncher.exe`, and nothing else. Since
  kit 11 the job skips the tag's Windows packaging action entirely: its
  NSIS installer, portable zip and binary zip were never claimed by the
  kit, and its pinned NSCurl download (a fixed GitHub release fetched on
  every run) was a pure external flake point - it killed a real copy run
  on 2026-10-25 with the compile itself already green. The shipped exe
  is the build tree's own `prismlauncher.exe` - the same recursive
  search every kit-6+ run has used - so nothing the kit claims changes.
  The zip's old job (fresh starts, offline version-jump fallback)
  remains covered by the documented official-first update order: the
  official update owns and rights the Qt runtime files, and the exe
  paste follows it.
- **Linux x86_64** (`ubuntu-24.04`): the AppImage, nothing else - one
  self-contained file that replaces the official AppImage; the platform
  has no version-jump dance because the file carries its own Qt
  runtime. The portable tarball is still built as a side effect and is
  not attached since kit 9. GPG signing inputs stay unset, so the
  AppImage is unsigned (the action warns and continues). Its zsync update
  field points at the copy's own releases; it is harmless and unused here,
  since the in-app updater is official-build territory.
- **macOS universal** (`macos-26`; deployment target and Qt come from the
  tag's matrix - 13.0 and 6.11.2 for 12.0.0, 12.0 and 6.9.3 before it): the DMG,
  the easy whole-app route, plus the bare universal binary
  `prismlauncher-macos` staged out of the freshly packaged bundle for
  the drop-in swap route - documented with its one-line arm64 re-sign in
  the README's macOS tutorial. Upstream's action also writes a binary
  zip as a side effect, not attached. The bundle and binary are ad-hoc
  signed (`AdhocSignedApp.entitlements`) and notarization is skipped
  without credentials, and the Sparkle self-updater path stays unused -
  macOS updates are manual replacements on either route.

### How the recipes are read

`scripts/common.ps1` reads each platform's matrix entry out of the tag's own
`build.yml` (`Get-UpstreamPlatformRecipe`) and validates presets against the
tag's `CMakePresets.json`. The preset name is read from the matrix entry
(`cmake-preset:`, older tags) or from the job-level `CMAKE_PRESET:` env
(12.0.0's single cross-platform `ci` preset); the kit's own build job then
passes the vcpkg triplet and macOS architectures that 12.0.0 moved out of
the preset and into the job environment. Strictness when a recipe cannot be
read:

- Windows recipe on a **stable** tag or a **manual** `upstream_ref`: fatal.
  No build, no release, no state advance - the run shows red and retries.
- Windows recipe on a **pre-release**: that pre-release is skipped, so it
  can never block the stable build.
- Linux/macOS recipes anywhere: the platform is skipped with a warning and
  everything else still builds. Upstream restructuring its Linux or macOS
  CI must never cost a copy its Windows exe.

### The `platforms` repository variable

`Settings > Secrets and variables > Actions > Variables > platforms`:
comma or space separated subset of `windows`, `linux`, `macos`; empty or
`all` means all three. A typo degrades gracefully (unknown names are warned
about and ignored; an entirely invalid value builds all platforms instead
of silently building nothing).

Cost picture (standard runners): on a **public** repository all three
platforms are free. On private repositories minutes multiply: Linux 1x,
Windows 2x, macOS 10x - hence the variable.

Two interactions worth knowing:

- `force_rebuild` deletes and recreates a release, so the rebuilt release
  contains only what this run produced. A rebuild while `platforms` excludes
  a platform makes that platform's files vanish until the next unfiltered
  build of the same tag - rebuild unfiltered to restore the full set.
- The publish step no longer lives inside the build jobs: build jobs only
  upload `release-<tag>-<platform>` artifacts, and one `publish` job merges
  them per tag (patch bundle, one checksums.txt, release notes) and creates
  or refreshes the release. A single failed platform turns the run red and
  no tag is advanced in state - the next run rebuilds the whole trio.

## The sync-from-template button (kit 7)

Since kit 7 each copy has a second, manual-only workflow:
**Sync kit files from template** (`workflow_dispatch`). It takes the
template update for the user - the one-click route documented in the nudge
issue - by doing exactly what the issue's terminal commands do: point a
`template` remote at the kit's source, fetch, overlay the kit paths
(`.github/workflows README.md MAINTAINING.md KIT-VERSION docs patches
scripts`), commit as `github-actions[bot]` and push.

Behavioral rules, all in `scripts/sync-kit.ps1`:

- **Manual only.** Plain `workflow_dispatch`, no schedule. Updating a copy
  must stay an explicit act; the nudge keeps carrying the guidance, the
  button just makes acting on it beginner-friendly.
- **Fail loud, unlike the nudge.** A user pressed a button: anything that
  cannot complete is a red run with an explanatory message, not a silent
  warning. Push refusals are sorted into two opposite classes (kit 10):
  a push raced by a build run's state heartbeat - one automatic
  `git pull --rebase` + push retry first (the same rescue the issue text
  teaches); and GitHub's workflow-file rule - a *permanent* refusal (the
  remote rejects any workflow-file push from GITHUB_TOKEN, and the kit's
  overlay always carries workflow files), which is never retried and
  fails with the exact KIT_PUSH_TOKEN setup steps. A refused
  KIT_PUSH_TOKEN (expired or under-scoped token) is reported on its own,
  without the heartbeat retry in between.
- **Idempotent.** Equal or newer versions push nothing and close any
  stale notices; older versions sync and then close EVERY open
  "Template update available" issue (they are all stale the moment the
  push lands; normally there is exactly one, but hand-closed-then-refiled
  churn can leave strays).
- **Overlay semantics identical to the issue commands**: files still in
  the template are refreshed; anything else in the copy is untouched,
  including extra files a user has added inside `patches/` or `docs/`.
  (Known pre-existing wrinkle, shared with the terminal route: files that
  upstream later *removed* from the kit linger until removed by hand -
  the kit avoids removals for exactly this reason.)
- **Cost**: one runner-minute, on demand. The button does not build
  anything; the next build run uses the new kit files.
- The workflow is ASCII-clean, hardcoded to `TEMPLATE_SOURCE:
  FMHYHelper/PrismLauncherOfflinePatch`, and refuses to sync the template
  repository with itself.

### The workflow-file push rule and KIT_PUSH_TOKEN (kit 10)

The kit-9 rollout met the rule for real: a copy's button run synced kit 9
and GitHub refused the push with *"refusing to allow a GitHub App to
create or update workflow ... without workflows permission"*. GITHUB_TOKEN
cannot carry that permission at all - it is absent from the token's scope
table entirely, so no `permissions:` declaration can help - while the
kit's overlay always includes `.github/workflows`. Kit 10 therefore does
what the GitHub docs prescribe for exactly this case: a fine-grained
personal access token (Contents + Workflows read/write, the copy's
repository only) stored as the **secret** `KIT_PUSH_TOKEN`. When the
secret exists, sync-kit.ps1 pushes through a one-shot token-in-URL push
(`https://x-access-token:...@github.com/...` - never written into any
config, never printed, and the runner masks the value regardless); when
it does not exist, the refusal is detected, never race-retried, and the
run fails loud with the setup steps.

- The token path activates only for github.com https remotes; local
  file-path origins (the dry-run rig) keep the plain push, so the rig
  stays representative and nothing network-bound runs there. Rig
  scenarios under a rejecting pre-receive hook prove the
  classification: workflow-file diffs turn red with the setup text after
  exactly one push attempt; non-workflow diffs push green.
- Copies at kit 9 or older run their own button logic and cannot use the
  token at all - their first hop to kit 10 is the terminal route (user
  credentials carry full rights), one time, then the button and the
  token take over. Copies created fresh from the template start at kit
  10 with the logic already in their hands, and their nudge issue leads
  them through the one-time token setup.

### The stale-kit build gate (kit 12)

A copy behind the template no longer builds at all. `decide.ps1` compares
the copy's `KIT-VERSION` against the template's (one unauthenticated
`raw.githubusercontent.com` fetch) and, when the copy is behind, emits
`has_builds=false` - so the build matrix and publish skip through the
existing gates, `finalize` still runs and advances nothing, and the run
stays green. The rule came from a real run: a stale copy's manual rebuild
burned a 30-minute Windows job dying in a flake zone kit 11 had already
removed. Building from an old kit is never worth runner time.

- The skip is loud by design: a `BUILDS SKIPPED` banner in the decide
  log, a `::warning::` annotation, a run-summary line, and the nudge
  issue (which also says builds are paused while behind). The run page
  answers "why did nothing build" without opening any log.
- Fail-open by contract: only a positive, parsed comparison (both
  versions integers, local < remote) skips the run. Network trouble,
  a missing file or an unparseable version builds as before, with a
  warning line. `KIT_UPDATES_OFF` silences the notice but not the gate.
- Bypasses: the template itself never gates (`GITHUB_REPOSITORY` equal
  to `TEMPLATE_SOURCE` - it defines "current"); local batteries with
  `KIT_TEST_RELEASES_FILE` bypass it; the gate itself is testable offline
  via `KIT_TEST_TEMPLATE_KIT_VERSION`; and the repository variable
  `build_if_old` = `true` is the documented emergency hatch (e.g. while
  a broken kit sits at the template's tip and a copy needs builds now).
- Gating lives in `decide` (one runner-minute job) rather than as a
  `needs:` edge on the build job, so no job-skip cascade semantics are
  involved: everything downstream rides the existing has_builds=false
  path that "nothing new upstream" runs have always taken.

### The checkout header override and its fix (kit 13)

The kit-10 token path met a real override in the wild: the copy's button
run had the secret set, printed "Pushing with the KIT_PUSH_TOKEN
credential", rewrote the push URL correctly - and GitHub still refused
the push *as a GitHub App*. The decisive clue was the refusal wording: a
fine-grained PAT refusal says "a fine-grained personal access token";
"GitHub App" means the automatic bot token did the talking. The
mechanism: `actions/checkout` stores the bot token as repo-local config
`http.https://github.com/.extraheader`, and that URL pattern matches
*every* github.com URL - including the rewritten
`https://x-access-token:...@github.com/...` push URL - with its
Authorization header winning over the URL's own credentials. The kit-10
rig never saw it because its origin is a file path, where the header
does not exist; the github.com push had been flagged as the untested
residual, and this was its live exercise.

- Kit 13: `Invoke-KitPush` captures and removes every
  `http.*.extraheader` repo-local entry before a token-path push and
  restores them right after (so the race-retry's `pull --rebase` still
  authenticates as the bot). Values are captured in memory only and are
  never printed; the runner masks them regardless.
- The refusal help is now credential-aware: a GitHub-App refusal with no
  token in use still teaches the PAT setup; with the token in use it
  names the override (kit predates 13) and points at the terminal route
  for the one-time hop. The nudge issue's diagnosis sentence says the
  same. README made no flat "refusal = missing secret" claim and needed
  no change.
- Rig limits: the header mechanics are unit-proven (capture/unset/
  restore against a scratch repo) and the full sync flow is regression-
  proven on the file-path rig; a real github.com token push can only be
  proven live (local rigs have no network), and the next copy to press
  the button on kit 13+ provides that proof for free.

### Release-notes format, runner pins, cron shift (kit 15)

Two maintenance facts this kit locked in, plus housekeeping:

- **GitHub hard-wraps release bodies**: every single newline in a release
  body renders as a line break. The release-notes template therefore keeps
  one paragraph or one list item per line, however long the line gets -
  never hand-wrap text in `docs/release-notes-template.md`. Kit 15 rewrote
  the whole template for exactly this: the old text was wrapped at ~75
  columns, so every paragraph rendered in the release as a stack of short
  chopped lines. The same rewrite moved the macOS re-sign command into an
  inline code span (indented under a list item, it had rendered as plain
  text, not code), switched the headings to `##`, and retold the
  invariance paragraph to match what the patches actually key off (the
  selected account decides the launch; the picker and auto-fetch require
  an all-offline list).
- **Runner and action pins**: the helper jobs run on `ubuntu-24.04`
  instead of `ubuntu-latest`, so the label's migration to a newer Ubuntu
  release cannot change the toolchain under decide/publish/finalize; the
  build matrix already pinned its runners explicitly. Actions bumped:
  checkout v7.0.1, upload-artifact v7.0.2, download-artifact v8.0.2 -
  upload and download always move together, they share the artifact
  service contract. The v5-v8 majors' breaking changes do not reach this
  kit's usage (name + path + if-no-files-found, pattern +
  merge-multiple): Node 24 runtime (hosted runners qualify), digest
  mismatches now failing the download (fail-loud is the wanted
  direction), and opt-in direct upload/download parameters the kit does
  not set. The daily cron moved from `0 6` to `23 6` to sit off the
  top-of-hour scheduling spike. `ilammy/msvc-dev-cmd` stays at v1.13.0 -
  newest, and Node 20 there is only a notice.

### The Linux AppImage wears the official name (kit 17)

Kit 9 shipped the Linux asset as `PrismLauncher-Linux-x86_64-<tag>.AppImage`
(the tag appended to upstream's name). Kit 17 stages it as
`PrismLauncher-Linux-x86_64.AppImage` instead - upstream's own unversioned
name. The reason: an AppImage is its own install, and every menu entry or
Steam shortcut points at the exact path and filename, so a same-name file
swaps in with no rename and no re-pointing. That is the drop-in story the
Windows exe already tells (where the rename trap went the other way:
asset `PrismLauncher.exe` must be renamed to in-place `prismlauncher.exe`);
on Linux kit 17 removes the rename step itself. Backing up the original
stays the user's first step in every tutorial. Releases already published
under the old versioned name keep it; the next build of any tag stages
the new name.

### The sync push could still wear the bot's credential (kit 18)

Kit 13 fixed the first version of this: actions/checkout stores the
job's own bot token as a git config entry, that entry matches every
https://github.com URL (including the personal-token push URL), and its
Authorization value wins - so the sync script removes the entry for the
push and puts it back after. What kit 13 removed was the entry in the
repository's local config file, because that is where checkout v4 kept
it. Kit 15 pinned checkout v7, and checkout v6+ stores the credential
differently: the bytes sit in a runner temp file, and a local
`includeIf.gitdir:` entry wires that file into the config. The old
strip found nothing, the bot credential stayed live, and a copy's
first kit-17 button sync was refused as a GitHub App on 2026-10-28
(its push raced a heartbeat first, so the red run also showed the
retry path working - the refusal only surfaced on push two). Kit 18
makes the strip storage-blind: it sweeps `http.*.extraheader` and
`includeIf.gitdir:` entries in every git config scope (system, global,
local, worktree), then verifies nothing is left before the push and
restores everything afterwards (include pointers go back first, and a
value check keeps a v7-style credential from being doubled into the
local file). If a strip round leaves anything behind, the run fails
loudly naming scopes and keys, never values. The fix ships in the
script the copy runs, so a copy's first hop past kit 16 still needs
the terminal route from the nudge issue; once a sync carrying kit 18
lands, the button works again.

### The nudge issue loses the staircase (kit 19)

GitHub renders issue text with hard line breaks: every hand-wrapped
line in a paragraph becomes its own line in the posted issue. The
update notice's body was written wrapped (the same disease the
release-notes template had before kit 15), so a copy's "Template
update available" issue read as a staircase of mid-sentence lines.
Kit 19 rewrites the body on the rule kit 15 set for release notes: one
paragraph, bullet or numbered step per source line, forever - long
source lines are fine, GitHub wraps them visually at the box width.
Code blocks keep their own line structure. Log-facing texts (the
throw-string help in sync-kit) are deliberately untouched: run logs
print text literally, so their wrapping renders as intended. The body
is also what the kit's own one-paste hop advice quotes, so a fresh
issue doubles as the copy-paste source it always was.

### The finalize heartbeat raced a dispatch (kit 20)

Two heartbeats can conflict even though runs never overlap: the
concurrency group serializes runs, but a run's checkout is frozen at the
commit it was DISPATCHED with. Run #25 (2026-10-28) was dispatched at
18:42:17, while cancelled run #24's finalize was still landing its
heartbeat (18:42:51). Twenty-five minutes later #25's finalize had to
rebase its own heartbeat over that one; both commits rewrite the same
`.state/last-build.json`, the rebase cannot auto-merge, and the step dies
with "error: could not apply ... state: automatic upstream heartbeat".
Publish had already been skipped (a cancelled matrix job keeps the build
job's result off success), so that run also cut no release - two visible
failures from one 34-second dispatch race. Kit 20 closes the window:

- "Update state file" first brings the branch to the live tip
  (`git fetch` + `git merge --ff-only` - a clean tree makes this a pure
  fast-forward, which cannot conflict), so the heartbeat is written on
  whatever main actually is instead of the frozen dispatch sha, and the
  state update reads the tip's state file rather than a stale one.
- "Commit state heartbeat" retries one rejected push: fetch, replay the
  heartbeat with `git rebase -X theirs`, push again. During a rebase
  replay "theirs" is the commit being replayed - this run's fresher
  heartbeat - so a same-file conflict resolves in its favor. A second
  failure stays loud; it can only mean real divergence.
- Rig-proven before shipping on file-path origins (shallow clones
  included): a clone one heartbeat behind fast-forwards cleanly over a
  landed foreign heartbeat (the #25 shape), and a push rejected by a
  second heartbeat landing mid-step recovers through the retry with this
  run's state file winning.
- The operational rule stands: do not dispatch a run while another is
  still finishing. Kit 20 survives the overlap; the queue time is still
  wasted.

### The optional update helper ships with every release (kit 21)

Kit 21 adds `updater/` - an update helper for the patched builds, shipped
as plain release assets and never built into the launcher. The binaries
keep carrying exactly the four patches; the helper is a stand-in for the
user's own hands (download the newest release, check it against
checksums.txt, back the old file up, swap it in), run by the user, on the
user's machine, talking only to the copy's Releases. It exists because the
in-app updater only knows official builds, so updating a patched install
was always a manual paste.

- Assets per release: `update-patcher.ps1`, `update-patcher.sh`, and three
  `.cmd` wrappers, staged by publish.ps1 with `{{SOURCE_REPO}}` replaced by
  `$GITHUB_REPOSITORY` - the helper a release page hands out talks to the
  repository that published it, and an unsubstituted copy (one taken from
  the repository itself instead of the release) refuses to run and says
  so. The helper files are hashed into checksums.txt like everything else,
  and their names sort them to the bottom of the release page on purpose,
  beneath the files that matter daily.
- A marker file (`.update-patcher.json`) next to the installed launcher
  records tag, checksum and source, so later runs can tell "current",
  "older patched build", and "the official update replaced the exe" apart -
  and in the last case the helper re-applies the newest patched build,
  which is the documented routine.
- Windows-only guard: a patched exe is never swapped in across a
  major.minor line difference. The folder's Qt runtime files move only
  with the official update, so on a jump the helper waits, says so, and
  re-applies on its own after the official update ran - the README's
  version-jump procedure, enforced by the helper. Linux and macOS swap
  freely (their builds carry their own runtime) but never downgrade a
  newer official install to an older patched build.
- The optional daily background check is a per-user Windows scheduled task
  or a systemd user timer (no admin rights; removed with
  update-check-disable). On macOS it is deferred to kit 22 - launchd
  cannot be proven from here today - and the script says so instead of
  pretending.
- The gate: the pipeline gained an `updater-selftest` job - the same
  matrix as build, on the same runner types - which assembles a local test
  release from the run's own build artifacts (checksums.txt regenerated in
  the exact format publish writes, tag.txt beside it; no network involved)
  and drives the helper through update, idempotence, tampered-checksums
  refusal, and the background check on/off (Windows + Linux; macOS through
  the manual flow). Publish waits on it, and finalize's --advance now
  needs build success AND selftest success AND publish success (or the
  template's by-design publish skip). A red self-test holds the release,
  exactly like a red build does.
- This is also how macOS gets proof without owning a Mac: the self-test
  runs on a real macOS runner every time a build runs - including the
  template's own daily no-binaries run, which validates the helper daily
  for free.
- sync-kit's `$kitPaths` now carries `updater/`, and .gitattributes pins
  `*.cmd text eol=crlf` - cmd.exe parses the wrappers correctly only with
  CRLF endings, while the PowerShell and bash sides stay LF.

### Update, Cancel, Ignore this update: the helper asks with three answers (kit 22)

Kit 22 replaces the helper's one yes/no question with a three-way choice,
the same on every platform: **Update** (fetch, verify, swap), **Cancel**
(do nothing until the next check), and **Ignore this update** (record the
exact version so it stops being suggested; the next patched release asks
normally again).

- The question is a small windowed dialog on Windows (WinForms), an
  osascript dialog on macOS, a zenity list on Linux where present - with
  the plain terminal as fallback everywhere. Where no question can be
  asked at all (redirected input, a service session, the CI variable set),
  the answer is Cancel. The prompt is the one place the helper must never
  hang or guess: the fallback order is dialog, terminal, cancel.
- Ignore lives on the marker (`ignored`: the tag, plus an `ignored_at`
  timestamp). The scheduled run then logs the skip and stays silent; `check`
  and `status` show the ignored version; `apply` says the version is the
  one that was ignored and names the way past it. The `-Yes` / `--yes`
  flag - declared but unwired in kit 21 - is now that way: skip the
  questions and install even an ignored version.
- Equality only: ignoring 11.2.0 never mutes a later 11.3.0. Installing a
  version clears an ignore of that same version and carries an ignore of
  an older one forward onto the new marker.
- The engines differ on timing on purpose: Windows asks after the download
  and verify (the choice sits inside the existing interactive path), while
  Linux and macOS ask before any download (a declined update costs
  nothing). Both ask only in `apply`; the scheduled `auto` run never
  prompts, so CI and timers stay hang-proof.
- Self-test stages 8-10: auto skips an ignored version and changes
  nothing; apply with -Yes installs it anyway and clears the record; apply
  with no way to ask answers Cancel by itself - exit 0, nothing changed.
  Stage 10 is the no-hang guarantee, run on every build from now on.
- The GUI dialogs themselves stay untested in CI (no display there); what
  CI proves is that every non-interactive route lands on Cancel. The
  macOS background check is still deferred - launchd remains unprovable
  from here - and the kit-22 text changes only retire the "next kit"
  promise the old enable-check lines used to make.
- Kit 28 renamed the visible third answer to **Skip this Update** and
  reused the same `ignored` marker field. The behavior described above
  is unchanged; only the button, prompts, and docs use the new label.

### The self-test's helper capture leaked output into its exit code (kit 23)

The updater-selftest's `Invoke-Helper` returned the helper's whole stdout
alongside the exit code - in PowerShell, everything a function's body
writes to the pipeline rides in the return value unless captured. The
first CI exercise (run #32, 2026-10-31, kit 22's tag 11.1.1 rebuild) died
on all three platforms with "Cannot convert System.Object[] to
System.Boolean" at the very first exit-code check, before a single stage
could assert anything. The helper itself was never at fault; the bug
lived in the test harness kit 21 introduced, and no run had ever executed
it before (the daily no-binaries runs skip the self-test by design, and
run #30 was lost to a runner-acquisition outage).

- `Invoke-Helper` now captures the helper's output and echoes it into the
  job log indented (one "helper|" line per line), so a red stage explains
  itself in the run's own log, and returns only the integer exit code.
  The capture runs under a local ErrorActionPreference of Continue - the
  same native-stderr discipline the helper itself follows.
- Audited in the same pass: every other exit-code comparison in the
  self-test reads either the now-integer returns or `$LASTEXITCODE`
  directly; no other function mixes pipeline output with a return value.
- No shipped file changed: the helper engines, wrappers, and publish
  staging are untouched from kit 22. Only the self-test script, this
  section, and KIT-VERSION move.

### The helper waited on itself, and the log echo leaked again (kit 24)

Run #33 (2026-10-31, kit 23) was the first self-test to reach real stages
on every platform: all three builds were green, Windows even proved
stages 4 and 5, and macOS finally got a runner after run #30's outage.
It also failed all three self-tests, and the logs named two separate
causes. Both are fixed here.

- The kit-23 log echo had the disease it was written to cure: it echoed
  the helper's output with Write-Output from inside Invoke-Helper, so the
  log lines rode in the return value and $rc became an array again - the
  same "Object[] to Boolean" crash as run #32, this time on all three
  platforms. The echo now uses Write-Host, the only in-function print
  that cannot travel in a return value.
- The Windows-only no-op: a Windows version resource carries a fourth
  field. Upstream 11.1.1 sets Launcher_VERSION_NAME4 to "11.1.1.0", so
  the built exe reports 11.1.1.0. Get-NativeVersion returned that whole
  string, the tag compare read it as a newer build than the release tag
  11.1.1, and the helper chose wait-newer-official: silent, exit 0, no
  marker update, no backup - exactly the stage-4 pattern in the run #33
  Windows log (the second run then passed because nothing had changed).
  Get-NativeVersion now trims to the first three fields. Waiting is the
  right move for a genuinely newer official install; "11.1.1.0" is the
  same release as "11.1.1" with a resource-format detail appended.
- The same trim is applied in the Linux/macOS engine's --version parse
  (cut -d. -f1-3) for symmetry, though its builds report three fields
  today.
- The self-test now prints the staged exe's ProductVersion as a "diag|"
  line on Windows before the first update run, so a silent wait explains
  itself in any future log.
- Moved: both engines' native-version read, the self-test's log echo,
  this section, and KIT-VERSION.

### The logs finally talked: two path bugs, a wrong refusal, and an invisible helper (kit 25)

Run #34 (2026-10-31, kit 24) was the first run whose self-test log could
explain itself, and it did: kit-24's echo and diag lines worked on every
platform. Three concrete bugs and one visibility gap came out of it.

- The self-test crashed on the sha checks with a path like
  install\+\prismlauncher.exe - a literal plus directory. Under pwsh 7,
  Join-Path takes additional child parts positionally, so
  "Join-Path $root 'install/' + $name" binds the plus and the name as
  two more path pieces instead of concatenating. The same one-liner had
  been waiting in three checks (stage 4 and the -Yes stage on Linux,
  the tamper check on Windows); all three now build the path with a
  nested Join-Path, which reads the same on PowerShell 5.1 and 7.
- The tampered-checksum stage copied the asset and a broken
  checksums.txt but tag.txt only on macOS. The Windows helper needs
  tag.txt in any source directory, so it refused for the wrong reason
  ("tag.txt missing") and still exited 1 - the check passed while
  proving nothing. The tamper copy now carries tag.txt on every
  platform.
- Windows: the first auto run exited 0, printed nothing, and changed
  nothing - and every silent branch in the engine (current,
  wait-newer-official, wait-jump, ignored, deferred) contradicted the
  staged state, so the branch itself could not be named from the log.
  Two changes close that gap. The engine's Info and Warn now write
  straight to the process stdout with Console.Out instead of
  Write-Host, which rides the console host and did not survive every
  capture chain (a pwsh 7 parent spawning Windows PowerShell 5.1 with
  redirected pipes); the hidden scheduled task prints to nowhere either
  way. And auto now states its decision in one visible line: installed
  version, intact, latest release, chosen action.
- The self-test prints its own ground truth before the first run -
  marker tag, tag.txt tag, and on Windows the exe's version resource,
  the hash equality that decides "intact", and the launcher-running
  check that can defer. On macOS the apps folder is listed into the log
  before each backup-count check: run #34 failed all three of those
  counts while every helper action looked right, and the listing shows
  the real names instead of a bare number.
- Moved: the self-test script (three path fixes, tag.txt in the tamper
  copy, the ground-truth and macOS-listing diagnostics), the Windows
  engine (stdout printing, the auto decision line), this section, and
  KIT-VERSION.

### Two answers small enough to test on a laptop: a case-blind variable and a prefix pattern (kit 26)

Run #36 (2026-11-01, kit 25) left Linux green end to end, and its log
pinned both remaining failures tightly enough that each decomposed
into a few lines of local PowerShell before anything in the kit
changed.

- Windows, all eight red checks: the helper's decision line read
  "auto: installed 11.1.0 (intact: True, via marker) / latest 11.1.1 /
  action current" - it called an outdated install current. The tag
  compare behind that answer returned 0 for every pair, and the cause
  is one PowerShell fact: variable names ignore case. The function
  assigned its parsed array to $a while the parameter was [string]$A -
  the same variable. The array landed in the parameter's slot, the
  parameter's string type flattened it back into one string
  ("11 1 0"), Count read 1, the loop ran once comparing the two chars
  at position 0, and the function answered 0 no matter what came in.
  Traced step by step on a copy of the real body before touching the
  kit. The function now parses into lists named nothing like the
  parameters and compares with a plain loop; the same trace harness
  showed the new body answer -1, 0, and 1 where it should.
- macOS, all three red checks: the backup filters used
  -like 'Prism Launcher (backup *)'. -like must match the whole name,
  and the pattern ends at the closing paren while every real backup
  name continues with ".app" - the filter could never pass, on any
  engine, and only became visible once the helper actually started
  keeping backups. A byte scan cleared invisible characters first;
  the pattern matched the name without ".app" and missed it with.
  The three filters now use ordinal StartsWith, which has no pattern
  layer to disagree; a mirror of the real check counted 0 with -like
  and 1 with StartsWith on the same folder.
- Moved: the Windows engine (the Compare-PrismTags rewrite), the
  self-test script (three backup filters), this section, and
  KIT-VERSION.

### The 12.0.0 recipe moved and the patches moved with it (kit 27)

12.0.0 (2026-12-01) broke every scheduled run at the decide job, in
under twenty seconds, before a compiler started. Two independent
upstream changes, one in the recipe and one in the source:

- The CMake preset moved out of the build matrix. Every tag through
  11.1.1 named its preset per matrix entry (`cmake-preset:`) and kept
  platform presets (`windows_msvc`, `linux`, `macos_universal`) in
  CMakePresets.json. 12.0.0 collapsed the file to one cross-platform
  `ci` preset and names it once in the job environment (`CMAKE_PRESET:
  ci`). The recipe reader now checks the matrix entry first, then the
  job environment, and accepts `ci` as the last validation candidate.
  decide prints the same matrix shape as before: preset ci, Qt 6.11.2,
  macOS deployment 13.0.
- Two things 12.0.0 moved out of the preset into the job environment
  are now set by the kit's own build job: the vcpkg triplet (passed at
  configure time from the VCPKG_TRIPLET the tag's setup-dependencies
  exports; older tags set none and get nothing) and the macOS universal
  architectures (CMAKE_OSX_ARCHITECTURES, matching what the old
  macos_universal preset used to carry). The artifact name is exported
  as well, because the ci preset reads it from the environment.
- Patches 002 and 003 no longer applied to 12.0.0 source: the account
  code kept the same decisions but moved lines, and 12.0.0 rewrote
  decideLaunchMode's ownership scan and the capability check in
  createSetupWizard. Both patches were regenerated against the 12.0.0
  tree; 001 and 004 applied unchanged. All four now apply in order on
  a clean 12.0.0 checkout.
- Why the schedule looked silent: the daily run did fire every day,
  but decide failed before the build matrix existed, so build,
  self-test and publish were skipped and no release appeared. The fix
  ships as kit 27; a copy still on kit 26 skips builds by design until
  it syncs.
- Moved: the recipe reader (preset discovery), the build job
  (triplet, architectures, artifact name), patches 002 and 003, this
  section, and KIT-VERSION.

### The launch check asks before opening Prism (kit 28)

The helper could already update on demand and on a daily schedule, but a
user who only double-clicked Prism never saw it. Kit 28 adds a `launch`
mode to both engines and a one-time shortcut that runs it before the
launcher starts. The helper stays outside the launcher: no new patch, no
code in the binary.

- Windows: `update-launch-enable.cmd` resolves the install folder once,
  copies the helper to `%LocalAppData%\PrismPatcher`, and writes a
  **Prism Launcher (patched)** shortcut to the Desktop and Start Menu.
  The shortcut runs `powershell.exe -WindowStyle Hidden ... launch -Dir
  <install>`; the console stays hidden and the WinForms dialog appears
  over the desktop. `launch-prism.cmd` does the same without a shortcut,
  and `update-launch-disable.cmd` removes the shortcuts.
- Linux: `enable-launch` writes a `prism-launcher-patched.desktop` entry
  that runs `update-patcher.sh launch --dir <install>`; `disable-launch`
  removes it. macOS has the same `launch` mode; `enable-launch` prints
  the command to put in a shortcut or Automator app for now.
- The dialog has exactly three answers: **Update** (focused by default,
  Enter takes it), **Cancel** (close the popup and start the current
  version), and **Skip this Update** (record this exact tag in the
  marker's `ignored` field, start the current version, and do not ask
  again until a newer release appears). A newer release asks again.
- Update runs the same verified path as `apply`: fetch `checksums.txt`,
  download, verify SHA-256, back up the old file, swap, write the marker,
  then start Prism. A failed download or checksum shows a message and
  starts the current version. No network, a version jump that needs the
  official update first, or a newer official install all start the
  current version silently and log the reason.
- `Resolve-InstallDir` now records the folder it found (or was given) in
  `%LocalAppData%\PrismPatcher\settings.json`, so a launch check does not
  ask again. The shell engine already remembers the install through the
  marker beside the AppImage or app.
- Both swap routines now put the old file back if the copy, executable
  bit, or final checksum fails. Before kit 28 a failure after the move
  could leave the folder without a launcher; that matters more when the
  swap runs from the launch shortcut.
- Self-test stages 11 and 12: `launch` with no terminal must cancel and
  change nothing (no hang, no consent-free update); `launch -Yes` /
  `--yes` must install through the same verified swap and leave the new
  marker. Both run with `-NoStart` / `--no-start`, so the sandbox never
  tries to start a dummy launcher.
- The self-test's fake older install assumed the release tag had a
  nonzero patch component. A tag ending in `.0` (`12.0.0`) has no older
  tag in the same line: Windows now records a stale hash instead (same
  line, so the jump rule still lets the update proceed) and Linux/macOS
  use `0.0.1`. Without this, the first `12.0.0` run would read the fake
  install as newer and skip every stage.
- Moved: `updater/update-patcher.ps1`, `updater/update-patcher.sh`,
  `updater/launch-prism.cmd`, `updater/update-launch-enable.cmd`,
  `updater/update-launch-disable.cmd`, `scripts/selftest-helper.ps1`,
  `README.md`, `docs/release-notes-template.md`, this section, and
  KIT-VERSION.

### Same-second backups get their own names (kit 29)

The first `12.0.0` self-test run (run #45, 2026-12-06) built every platform,
then failed the Linux helper self-test on one check: `launch made the third
backup`. Stages 9 and 12 ran inside the same second, so both updates used the
same `*.bak-YYYYMMDD-HHMMSS` name. On Linux the second `mv` replaced the
first backup; the test counted two where it expected three. Windows had the
same latent flaw with a worse symptom: `Move-Item` refuses to overwrite, so
a second update in the same second would have aborted.

Both helpers now keep the timestamp and append `-1`, `-2`, ... when that
path already exists. The marker's `helper` field is `kit-29`; the backup
naming is the only behavior change. The self-test's existing "third backup"
check proves the fix: it must now see three distinct backups even when the
stages finish in one second.

- Changed: `updater/update-patcher.ps1`, `updater/update-patcher.sh`,
  this section, and KIT-VERSION.

### The release notes explain the helper in plain steps (kit 30)

The `12.0.0` release notes carried the kit 28 "Updating later" text, which
was hard-wrapped in the middle of sentences and packed manual updates,
launch shortcuts, skip handling, and background checks into one paragraph.
It was hard to scan on the release page and read like generated filler.

Kit 30 rewrites that section as short lists: one for updating now, one for
checking before launch, then a plain explanation of the three answers and
the background check. It also replaces a few odd phrases elsewhere in the
template ("reliefs switch on", "rights the runtime files", "the launcher
afterwards is yours to configure") with ordinary wording. The text still
says the same things; no behavior changed.

- Changed: `docs/release-notes-template.md`, this section, and KIT-VERSION.

### Force rebuild reaches an already-handled stable (kit 31)

Run #75 on BrentTourville was dispatched for `12.0.0` with
`force_rebuild=true`, but it built nothing and the release kept its old
notes. The force flag was only read inside branches that add a candidate.
When the newest stable was already handled and the kit identity hash had
not changed, the run fell through to "Stable 12.0.0 already handled" and
ignored `-Force` completely.

The final branch now adds the newest stable as a forced candidate when
`-Force` is set. A normal run still skips an existing release, and a new
upstream tag still needs no force. Kit 30 changed only docs and helper
files, neither of which is part of the identity hash, so this was the
first rebuild to hit the untouched final branch.

- Changed: `scripts/decide.ps1`, this section, and KIT-VERSION.

### The launch check covers Windows shortcuts and version jumps (kit 32)

Two gaps remained in the opt-in launch check. It only knew the separate
**Prism Launcher (patched)** shortcuts it created itself, so a user who
kept using the installer's own Desktop or Start Menu shortcut bypassed
the check. And on Windows a version jump (a newer line offered beside an
older install such as 11.0.0) went down the `wait-jump` path, which the
`launch` mode skipped in silence: no prompt appeared, so Update never
offered to run the official updater that moves the Qt runtime first.

- Windows `enable-launch` now retargets every existing `.lnk` under the
  user's Desktop, Start Menu and taskbar pinned folder whose target is
  this install's `prismlauncher.exe`. It keeps the shortcut's name, icon,
  description and arguments (passed to the helper through `-PrismArgs`
  with `ConvertTo-QuotedArgument`) and writes a backup of the original
  `.lnk` under `%LocalAppData%\PrismPatcher\shortcut-backups` plus a
  `shortcuts.json` record with the original target, arguments, working
  directory, icon and description. A second enable refreshes the same
  shortcuts instead of adding backups. If no shortcut points at the exe,
  it still creates the **Prism Launcher (patched)** fallback shortcuts.
- `disable-launch` restores each original `.lnk` from its backup, or
  rebuilds it from the recorded details when the backup was deleted, and
  removes old fallback shortcuts. A failed restore stays recorded for a
  retry; writes to `shortcuts.json` go through a temp-file replace, and
  an unreadable manifest stops the command instead of discarding
  backups.
- The Windows jump prompt now appears in `launch`: Update (or `-Yes`)
  starts the folder's own `prismlauncher_updater.exe` with
  `--install-version <tag>` and does not start the patched exe
  afterwards; Cancel and Skip start the current version, with Skip
  recording the release in the marker. The jump branch never swaps the
  exe or rewrites the marker. Upstream 11.0.0 and 12.0.0 updaters both
  accept `--install-version`; 12.0.0 derives its root and data paths on
  Windows without `--dir`. A missing updater is reported and the current
  version still starts.
- The dialog sizes its label from the message length so the longer jump
  text fits.
- The self-test now points `LOCALAPPDATA` at its sandbox on Windows so
  settings, logs and shortcut backups stay out of the runner profile.
  Stage 13 builds an older-line marker and proves `launch` reaches the
  official-updater prompt without swapping; stage 14 proves `-Yes` fails
  safely with no updater and hands `--install-version <tag>` to a mock
  updater without a swap or backup; stage 15 creates a real shortcut in
  the runner's Start Menu (or Desktop), retargets it, checks arguments
  and backup, re-enables idempotently, restores it, and deletes the
  backup to prove the recorded-details rebuild. The local rig was not
  run for this kit because `enable-launch` writes to the real Start
  Menu/Desktop; CI is the first behavioral run.
- `update-patcher.sh` only bumps its marker `helper` field to `kit-32`.
- Moved: `updater/update-patcher.ps1`, `updater/update-patcher.sh`,
  `scripts/selftest-helper.ps1`, the Windows `.cmd` wrappers, `README.md`,
  `docs/release-notes-template.md`, this section, and KIT-VERSION.

### The helper works when GitHub's API budget is spent (kit 33)

Prism's official updater 12.0.0 fetches the release list from GitHub's
unauthenticated API on startup, even with `--install-version <tag>`. That
budget is 60 requests an hour per IP, and an HTTP 403 ends the updater before
it installs anything. On a spent network the updater log shows
`API rate limit exceeded`, the process exits 1, and the Windows version jump
stalls. The helper's own release lookup used the same API endpoint, so the
rate limit blocked its checks too.

- Both helpers now find the newest release tag from
  `https://github.com/<repo>/releases/latest`, which redirects to
  `/releases/tag/<tag>` without touching the API, and build the asset and
  `checksums.txt` URLs from `releases/download/<tag>/`. PowerShell uses
  `curl.exe -I -L` (falling back to `Invoke-WebRequest`), and the shell script
  uses curl's effective URL or the `Location` header from wget. The update
  check no longer calls `api.github.com`; `apply` shows the release page link
  instead of the API's release body preview.
- On a Windows version jump, `Start-OfficialUpdater` asks
  `https://api.github.com/rate_limit` first. That endpoint does not count
  against the budget; an unknown check keeps the existing updater path. The
  updater pages through releases 30 at a time, so fewer than 5 requests left
  is treated as exhausted. Then the helper downloads Prism's official
  `PrismLauncher-Windows-MSVC-Setup-<tag>.exe` from the upstream release's
  direct asset URL, checks that it is a Windows executable, and starts it with
  `/D=<install folder>`. The installer runs as the official update; the
  helper still never swaps the exe or changes the marker, so the next launch
  offers the patched build. Portable copies (`portable.txt` or a `UserData`
  folder) cannot use the installer and get a message to wait an hour or
  switch networks. When at least 5 requests remain, Update still launches
  the folder's `prismlauncher_updater.exe --install-version <tag>` unchanged.
- `launch` no longer clears the `-Dir` parameter before resolving the
  install folder: the old `$dir = $null` assignment collided with `$Dir`
  because PowerShell names ignore case. A first `launch -Dir ...` call with
  no saved settings used to report that the folder could not be found.
- Marker `helper` fields in both scripts move to `kit-33`. The Windows
  self-test adds stage 16: with the local test release's mock installer and
  `PRISM_PATCHER_TEST_CORE_REMAINING=0`, a jump opens the official installer
  without a swap or backup, and the same jump on a portable-marked folder is
  refused safely. CI remains the behavioral check.
- Changed: `updater/update-patcher.ps1`, `updater/update-patcher.sh`,
  `scripts/selftest-helper.ps1`, `README.md`,
  `docs/release-notes-template.md`, this section, and KIT-VERSION.

### The helper stops Prism's own automatic update check (kit 34)

Prism 12.0.0 on Windows still starts its own updater for a daily automatic
check (`prismlauncher_updater.exe --check-only --dir <data folder> --debug`),
which fetches the release list from GitHub's unauthenticated API. Once the
hourly budget is spent, Prism shows an Update Check Error dialog after the
check fails, even when the helper's launch check and version-jump fallback
worked as designed. The settings live in `prismlauncher_update.cfg` in
Prism's data folder: `auto_check` defaults to true and `update_interval`
defaults to one day. An interval of `0` (On Launch) also runs a check in
Prism's constructor even when `auto_check` is false.

- The Windows helper resolves Prism's data folder the same way Prism does:
  `--dir`/`-d` passed through `-PrismArgs` or remaining arguments, then
  `PRISMLAUNCHER_DATA_DIR`, then a portable `UserData` folder or
  `portable.txt` beside `prismlauncher.exe`, then
  `%APPDATA%\PrismLauncher`.
- `Disable-PrismAutoUpdateCheck` edits only `prismlauncher_update.cfg`: it
  sets `auto_check=false` under `[General]`, keeps every other key, section
  and value, creates the file or section when missing, and moves
  `update_interval=0` to the daily default `86400` so Prism's On Launch
  branch stays quiet too. Writes go through a temp file and atomic replace;
  a failure is logged and never blocks a launch or update. Prism's manual
  Check for Updates menu is unchanged.
- It runs from `apply`, `launch` (before starting Prism or handing off to
  the official updater or installer), `auto`, and `enable-launch`.
- The Windows self-test isolates `APPDATA` inside its sandbox and adds
  stage 17: default data folder, `PRISMLAUNCHER_DATA_DIR`, portable
  `UserData`, `portable.txt` with `update_interval=0`, `launch --dir`, and
  `auto`. It checks that `auto_check=false` is written, other settings and
  `[skip]` stay intact, and a second run leaves the file byte-for-byte
  unchanged. CI remains the behavioral check.
- `update-patcher.sh` only bumps its marker `helper` field to `kit-34`;
  this kit's config change covers the Windows helper, where the reported
  jump and automatic-check failures were seen.
- Changed: `updater/update-patcher.ps1`, `updater/update-patcher.sh`,
  `scripts/selftest-helper.ps1`, `README.md`,
  `docs/release-notes-template.md`, this section, and KIT-VERSION.
