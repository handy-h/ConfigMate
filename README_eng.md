# ConfigMate （配置管家）

> **New version available**: ConfigMate has been rebuilt as a cross-platform app (macOS + Linux) with Tauri 2 + Rust. Download v2.0.0 from [ConfigMate_Rust](https://github.com/handy-h/ConfigMate_Rust). This repository is the legacy macOS SwiftUI version and is no longer updated; backup zips created by it can still be restored by the new version.

[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-blue.svg)](LICENSE)

A native macOS app (SwiftUI) that automatically scans config files of common tools and backs the ones you pick into a zip archive. On a new machine or after a reinstall, choose an archive, review its items, and confirm the restore. Bilingual UI (Simplified Chinese / English) following the system language, with a manual switch in Settings. Since 1.3.0, a Config tab edits common settings of popular tools graphically. Current version: 1.3.0.

## Download

Get the latest `ConfigMate-<version>.dmg` from [GitHub Releases](https://github.com/handy-h/ConfigMate/releases) (macOS 14+, universal Intel + Apple Silicon) and drag ConfigMate into Applications. Public builds are signed with **Developer ID Application**, use **Hardened Runtime**, and both the app and DMG are notarized with Apple `notarytool` and stapled. The release gate also checks the final `Info.plist` version, both architectures, signatures, Gatekeeper assessment, and the app inside the DMG.

Releases are automated: pushing a `vX.Y.Z` tag matching the project's `MARKETING_VERSION` runs Debug unit tests and the full self-test, builds the universal Release app, signs and notarizes it, creates the DMG with checksums, and publishes a GitHub Release (see `.github/workflows/release.yml`). Missing signing or notarization secrets fail the workflow explicitly; there is no ad-hoc or unnotarized fallback. Pushes to main only run CI tests.

## Features

- **Automatic scan + search**: built-in catalog covering Rime (Squirrel), fish / zsh / bash / Nushell / Atuin / Starship, Ghostty / kitty / Alacritty / WezTerm / tmux / Zellij, Helix / Neovim / Vim / VS Code / Cursor / Zed / Sublime Text, Git / lazygit / gitui, development tool settings (Node / Python / Java / Ruby / PHP / Docker / GitHub CLI / Brewfile — see below), environment files (below), Yazi / btop / bat / mpv / Karabiner / Hammerspoon / AeroSpace, and more. The list shows category, paths, file/folder counts, size and last-modified time; expand an item to see its files. The search field filters by name or path (try `fish`).
- **Whole-folder backups**: directory-based tools (e.g. `~/.config/fish`) are archived as a whole folder, empty subdirectories (`completions/`, `functions/`, …) included and recreated on restore. A few editors are selective on purpose: VS Code / Cursor take only `settings.json` + `keybindings.json` + `snippets` (avoiding huge caches like `workspaceStorage`), Sublime Text only `Packages/User`.
- **Custom items**: add any file/folder inside your home directory as a backup item; saved persistently. Paths containing sensitive files are refused.
- **Zip backups**: named `ConfigMate-yyyyMMdd-HHmmss.zip`, containing `manifest.json` (time, source machine, original paths, directory list and SHA256 per item) and `environment-report.txt` (below).
- **Merge-style restore**: pick a zip, review and select items from the manifest; directory structure is rebuilt before files are written; existing configs are first saved to an operation-specific directory under `~/Library/Application Support/ConfigMate/PreRestore/`. Manifest/zip paths and symlinks are validated. Backups made by v1.0 still restore. Restore **merges rather than mirrors**: it writes only files/directories listed in the archive and does not delete newer files that are absent from that archive. Such files can remain active and need your review.
- **Change hints**: remembers each item's SHA256 from the last successful backup (directory structure included) and marks items as changed / unchanged / never backed up.
- **Secret protection**: SSH, GPG, cloud credentials, private keys, and pure-credential files are excluded. Explicitly supported files such as `.npmrc` and Docker `config.json` follow the separate redaction rules below and enter only in redacted form; these are deliberately different behaviors. Caches, logs, `*.bak*` files and `.git` are excluded automatically.

## Graphical config editor (new in 1.3.0)

The Config tab provides curated settings panels for seven tools: **Ghostty, Helix, npm, Go, kitty, fish, and zsh**. It is not a generic text editor; only frequent, low-risk, well-understood settings are exposed:

- **Faithful editing**: only target lines change; comments, blank lines, unknown keys and ordering are preserved. "Unset (tool default)" is distinct from "explicitly set"; resetting to default deletes the line. Duplicate keys, inline tables, multi-line values and other forms that cannot be modeled exactly are marked read-only instead of guessed.
- **Safe writes**: review a diff before saving; the original file is backed up under `~/Library/Application Support/ConfigMate/PreEdit/` (per-file, 700/600 permissions) with one-click rollback; external changes during editing raise a conflict and keep your draft; writes never leave the home directory, and credential lines are never shown, never enter the diff, and are preserved byte-for-byte.
- **Theme and action pickers**: Ghostty/Helix themes are searched from themes actually installed on this machine (custom names still allowed); Ghostty/kitty keybindings offer an action list with descriptions plus press-to-record key input.
- **Managed shell snippets**: your own scripts are never rewritten. fish gets `conf.d/configmate.fish`; zsh gets its own snippet file plus a reference line in `.zshrc`. Existing alias/PATH/EDITOR settings can be scanned read-only and imported selectively, originals untouched.

See [docs/gui-config-design.md](docs/gui-config-design.md) for the design and safety model.

## Development tool settings & redaction

The goal: install the tools on a new machine, restore, and everything works. The Development category collects Node (`.npmrc`, `.yarnrc.yml`, `.yarnrc`, pnpm `rc`, `.bunfig.toml`), Python (pip.conf, `.condarc`, uv.toml, Poetry config.toml), Java (`.gradle/gradle.properties`, `.m2/settings.xml`), Ruby (`.gemrc`, `.bundle/config`), PHP (Composer `config.json`), Docker (`.docker/config.json`), GitHub CLI (`config.yml`), and Homebrew's `~/Brewfile` (one `brew bundle` on the new machine). Shown only when present.

Several of these carry credentials. The rule is **redacted backup** — neither excluding the whole file nor archiving plain-text tokens:

- At backup time, token/password/auth values are replaced with the placeholder `__CONFIGMATE_REDACTED__`, covering `_authToken`, `*password*`/`*token*` keys, `<password>` XML, Docker `auths.*.auth` and `identitytoken`, Composer `github-oauth`/`http-basic`, URL-embedded credentials (e.g. `user:pass@` in pip's `index-url`), Authorization headers, and more; non-secret lines such as registry URLs are kept verbatim. The same redaction applies inside custom-added folders.
- The manifest records which files were redacted; restore writes the redacted version and explicitly lists what needs signing in again / refilling (npm, Docker, Maven private repos, …) — never silently.
- Change detection hashes the redacted content, so rotating a token alone does not report a change.
- Deliberately not collected (pure-credential configs with nothing worth keeping after redaction): `.kube/config`, `.aws/`, `.config/gcloud/`, `.azure/`, GitHub CLI `hosts.yml` (OAuth token), Composer `auth.json`, Cargo `credentials.toml`, SSH/GPG — sign in again on the new machine instead.

Redaction is a rule-based risk reduction, not an absolute guarantee for every format or every secret. Archives still contain personal configuration: treat them as sensitive data, inspect them before sharing or uploading, and use controlled, encrypted storage.

## Environment variables

Handled in three layers, none needing admin rights:

1. **Shell variables** defined in `~/.zshrc`, `~/.config/fish/conf.d/*.fish`, `fish_variables`, etc. are backed up and restored with the zsh / fish / bash items — that is where they take effect anyway.
2. **Per-tool environment files**: the Environment category lists the Go env file (`~/Library/Application Support/go/env` only, never the sibling `telemetry/`), direnv, mise, Cargo config (`~/.cargo/config.toml`; `credentials.toml` is blocked by the secret rules), rustup `settings.toml`, and asdf `.tool-versions` / `.asdfrc`. Shown only when present; selectable like any other item.
3. **System-level snapshot (reference only)**: every backup zip contains `environment-report.txt` at its root, recording `/etc/paths`, `/etc/paths.d/*`, `/etc/manpaths(.d)`, allowlisted `launchctl getenv` variables (PATH, JAVA_HOME, GOPATH, GOROOT, ANDROID_HOME, LANG, …), and a go/node/npm/python3/java/gradle/fish/git/brew version list. Only size-bounded regular files are read; symlinks, directories, FIFOs, and oversized files are skipped. Version probes execute only from fixed trusted system/Homebrew/MacPorts locations—not user PATH or `~/Builds`—forward a minimal environment allowlist, accept only exit status 0, and have per-process timeouts plus a total budget. A missing entry therefore does not prove the tool is absent; failures and timeouts are marked as such. Machine name, HOME, USER, and recognizable home-directory paths are redacted, but the remaining system paths and version text are not the output of a general-purpose secret scanner. The report is **not restored automatically**; use it as a manual checklist on the new machine.

## About Rime

Rime is backed up through its **official sync output only**: the app parses `sync_dir` and `installation_id` from `~/Library/Rime/installation.yaml` and archives the sync snapshot `sync_dir/<installation_id>/` (including `*.custom.yaml` and `*.userdb.txt` lexicon exports) instead of the whole `~/Library/Rime`. If the snapshot is older than your local custom files, you are warned to run Rime sync first.

On restore, `*.custom.yaml` / `user.yaml` / `custom_phrase.txt` go back to `~/Library/Rime` and `*.userdb.txt` goes back to the sync snapshot; then choose Redeploy in the Squirrel menu and run sync once to import the lexicon. Schema/dict copies in the snapshot are not written back, avoiding overwrites of a newer Rime installation.

## Architecture

No third-party dependencies: archiving shells out to the system `/usr/bin/zip` and `/usr/bin/unzip`; hashing uses CryptoKit SHA256. The app is non-sandboxed because it must read configs across the home directory; see Build for local versus public signing requirements.

| Module | Responsibility |
|---|---|
| `Catalog` | Built-in scan rules: category order, each item's name/relative paths/kind; whole-folder vs selective trade-offs live here |
| `Scanner` | Scans the home directory against the catalog; produces items with file lists, directory lists (empty dirs included), sizes, mtimes, hashes and change status; Rime uses the sync-snapshot path |
| `BackupEngine` | Copies selected items to a temp staging area (rebuilding directory structure), writes `manifest.json` + `environment-report.txt`, zips with the system tool |
| `RestoreEngine` | Validates zip entries and manifest paths, extracts, rebuilds directories, writes files back, saves PreRestore copies first |
| `EnvironmentReport` | Builds the environment report: `/etc/paths(.d)`, `/etc/manpaths(.d)`, `launchctl getenv` variables and tool versions |
| `Redaction` | Credential redaction: replaces token/password/auth values in text configs with a placeholder; scan hash, zip content and restore all use the redacted form |
| `RimeSupport` | Parses `installation.yaml`, locates the sync snapshot, detects staleness, decides restore targets |
| `PathSafety` | Safety rules: secret detection, generic exclusions (caches/logs/*.bak), relative-path validation and home containment (traversal protection) |
| `Hashing` | SHA256 for files and whole items (item hash includes directory structure) |
| `StateStore` | Local state: last-backup hashes, custom items, PreRestore directory (Application Support) |
| `L10n` | zh/en string table; follows the system or a manual preference, effective immediately |
| `AppState` | UI state and action orchestration: scan, selection, backup, restore, custom items |
| `ConfigEditor` | Graphical config engine: per-tool setting definitions, faithful line-level parsing/rewriting (key=value, TOML, space-separated, shell snippets), theme discovery, import scanning, PreEdit backup and rollback |
| `ToolConfigView` | Config tab UI: tool list, settings form, diff preview, key recording, existing-settings import |
| `ContentView` | SwiftUI UI: backup/restore/config tabs, search filtering, language menu, settings |
| `SelfTest` | Debug-only hidden checks: `--self-test` fake-home full cycle; `--scan-only` read-only scan of the real home |

Data flow (backup): `Scanner` → user selection → `BackupEngine` staging + directory rebuild → manifest + environment report → zip. Restore writes with the **merge semantics** above, plus PreRestore saving and path validation.

Security model: the non-sandboxed app scans read-only. It writes zips where the user chooses, creates backup staging / restore extraction directories in the system temporary directory, and stores state plus PreRestore copies under `~/Library/Application Support/ConfigMate/`. Temporary files are cleaned up on completion and failure. Restore targets configuration inside the home directory, except that Rime userdb exports return to the validated Rime sync folder. Manifest/zip paths, real parent paths, and symlinks are validated. Pure-credential files are excluded; known redactable configs enter only after redaction. The app never writes `/etc` or launchctl and needs no admin rights. It is limited to a single instance and single window to prevent shared-state operations from crossing windows. These measures reduce risk; they are not an absolute security guarantee against malicious archives, unknown credential formats, or every local threat.

## Build

Requires Xcode (macOS 14+ deployment target, Swift 6 language mode, non-sandboxed). This Release command explicitly builds an arm64 + x86_64 universal binary. The test target depends on the host app and `@testable import`, so tests are supported **only in the Debug configuration**:

```sh
open ConfigMate.xcodeproj   # run from Xcode
# Universal Release:
xcodebuild -project ConfigMate.xcodeproj -scheme ConfigMate \
  -configuration Release -derivedDataPath build \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build
# Debug unit tests:
xcodebuild -project ConfigMate.xcodeproj -scheme ConfigMate \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath build test
```

A manual local build still defaults to ad-hoc signing; it is not a notarized public distribution. Maintainers must configure `DEVELOPER_ID_CERTIFICATE_BASE64`, `DEVELOPER_ID_CERTIFICATE_PASSWORD`, `NOTARYTOOL_APPLE_ID`, `NOTARYTOOL_PASSWORD`, and `APPLE_TEAM_ID` for public releases. The workflow performs Developer ID signing, Hardened Runtime, notarytool, and staple checks, and fails explicitly when any credential is missing.

Hidden self-check modes are available only in **Debug** builds (full scan → backup → change detection → restore against a temporary fake home, including empty-directory preservation and the environment report; real configs are not touched). Release builds do not include these CLI modes:

```sh
build/Build/Products/Debug/ConfigMate.app/Contents/MacOS/ConfigMate --self-test   # full cycle
build/Build/Products/Debug/ConfigMate.app/Contents/MacOS/ConfigMate --scan-only   # read-only scan of the real home
```

## License

[MITNC-1.0](LICENSE) (MIT + NO CLAUDE)
