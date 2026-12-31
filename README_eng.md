# ConfigMate （配置管家）

[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-blue.svg)](LICENSE)

A native macOS app (SwiftUI) that automatically scans config files of common tools, backs the ones you pick into a zip archive, and restores them on a new machine or after a reinstall. Bilingual UI (Simplified Chinese / English) following the system language, with a manual switch in Settings. Current version: 1.1.0.

## Download

Get the latest `ConfigMate-<version>.dmg` from [GitHub Releases](https://github.com/handy-h/ConfigMate/releases) (macOS 14+, universal Intel + Apple Silicon) and drag ConfigMate into Applications. The build is ad-hoc signed and not notarized by Apple; if Gatekeeper blocks the first launch, right-click the app and choose Open, or run `xattr -dr com.apple.quarantine /Applications/ConfigMate.app`.

Releases are automated: pushing a `vX.Y.Z` tag matching the project's `MARKETING_VERSION` runs unit tests, builds the universal app, creates the DMG with checksums and publishes a GitHub Release (see `.github/workflows/release.yml`); pushes to main only run CI tests.

## Features

- **Automatic scan + search**: built-in catalog covering Rime (Squirrel), fish / zsh / bash / Nushell / Atuin / Starship, Ghostty / kitty / Alacritty / WezTerm / tmux / Zellij, Helix / Neovim / Vim / VS Code / Cursor / Zed / Sublime Text, Git / lazygit / gitui, development tool settings (Node / Python / Java / Ruby / PHP / Docker / GitHub CLI / Brewfile — see below), environment files (below), Yazi / btop / bat / mpv / Karabiner / Hammerspoon / AeroSpace, and more. The list shows category, paths, file/folder counts, size and last-modified time; expand an item to see its files. The search field filters by name or path (try `fish`).
- **Whole-folder backups**: directory-based tools (e.g. `~/.config/fish`) are archived as a whole folder, empty subdirectories (`completions/`, `functions/`, …) included and recreated on restore. A few editors are selective on purpose: VS Code / Cursor take only `settings.json` + `keybindings.json` + `snippets` (avoiding huge caches like `workspaceStorage`), Sublime Text only `Packages/User`.
- **Custom items**: add any file/folder inside your home directory as a backup item; saved persistently. Paths containing sensitive files are refused.
- **Zip backups**: named `ConfigMate-yyyyMMdd-HHmmss.zip`, containing `manifest.json` (time, source machine, original paths, directory list and SHA256 per item) and `environment-report.txt` (below).
- **Restore**: pick a zip, review and select items from the manifest; directory structure is rebuilt before files are written; existing configs are first saved to `~/Library/Application Support/ConfigMate/PreRestore/<timestamp>/`. All manifest/zip paths are validated against directory traversal. Backups made by v1.0 still restore.
- **Change hints**: remembers each item's SHA256 from the last successful backup (directory structure included) and marks items as changed / unchanged / never backed up.
- **Secret protection**: SSH, GPG, cloud credentials and token/secret/credential files never enter the scan list; caches, logs, `*.bak*` files and `.git` are excluded automatically.

## Development tool settings & redaction

The goal: install the tools on a new machine, restore, and everything works. The Development category collects Node (`.npmrc`, `.yarnrc.yml`, `.yarnrc`, pnpm `rc`, `.bunfig.toml`), Python (pip.conf, `.condarc`, uv.toml, Poetry config.toml), Java (`.gradle/gradle.properties`, `.m2/settings.xml`), Ruby (`.gemrc`, `.bundle/config`), PHP (Composer `config.json`), Docker (`.docker/config.json`), GitHub CLI (`config.yml`), and Homebrew's `~/Brewfile` (one `brew bundle` on the new machine). Shown only when present.

Several of these carry credentials. The rule is **redacted backup** — neither excluding the whole file nor archiving plain-text tokens:

- At backup time, token/password/auth values are replaced with the placeholder `__CONFIGMATE_REDACTED__`, covering `_authToken`, `*password*`/`*token*` keys, `<password>` XML, Docker `auths.*.auth` and `identitytoken`, Composer `github-oauth`/`http-basic`, URL-embedded credentials (e.g. `user:pass@` in pip's `index-url`), Authorization headers, and more; non-secret lines such as registry URLs are kept verbatim. The same redaction applies inside custom-added folders.
- The manifest records which files were redacted; restore writes the redacted version and explicitly lists what needs signing in again / refilling (npm, Docker, Maven private repos, …) — never silently.
- Change detection hashes the redacted content, so rotating a token alone does not report a change.
- Deliberately not collected (pure-credential configs with nothing worth keeping after redaction): `.kube/config`, `.aws/`, `.config/gcloud/`, `.azure/`, GitHub CLI `hosts.yml` (OAuth token), Composer `auth.json`, Cargo `credentials.toml`, SSH/GPG — sign in again on the new machine instead.

## Environment variables

Handled in three layers, none needing admin rights:

1. **Shell variables** defined in `~/.zshrc`, `~/.config/fish/conf.d/*.fish`, `fish_variables`, etc. are backed up and restored with the zsh / fish / bash items — that is where they take effect anyway.
2. **Per-tool environment files**: the Environment category lists the Go env file (`~/Library/Application Support/go/env` only, never the sibling `telemetry/`), direnv, mise, Cargo config (`~/.cargo/config.toml`; `credentials.toml` is blocked by the secret rules), rustup `settings.toml`, and asdf `.tool-versions` / `.asdfrc`. Shown only when present; selectable like any other item.
3. **System-level snapshot (reference only)**: every backup zip contains `environment-report.txt` at its root, recording `/etc/paths`, `/etc/paths.d/*`, `/etc/manpaths(.d)`, common `launchctl getenv` variables (PATH, JAVA_HOME, GOPATH, GOROOT, ANDROID_HOME, LANG, …), and a go/node/npm/python3/java/gradle/fish/git/brew version list (best-effort probe, missing tools marked) so the same tools can be installed on the new machine. It is **not restored automatically** — writing `/etc` or launchctl variables needs admin rights; use it as a checklist on the new machine. The restore tab notes when a backup contains the report.

## About Rime

Rime is backed up through its **official sync output only**: the app parses `sync_dir` and `installation_id` from `~/Library/Rime/installation.yaml` and archives the sync snapshot `sync_dir/<installation_id>/` (including `*.custom.yaml` and `*.userdb.txt` lexicon exports) instead of the whole `~/Library/Rime`. If the snapshot is older than your local custom files, you are warned to run Rime sync first.

On restore, `*.custom.yaml` / `user.yaml` / `custom_phrase.txt` go back to `~/Library/Rime` and `*.userdb.txt` goes back to the sync snapshot; then choose Redeploy in the Squirrel menu and run sync once to import the lexicon. Schema/dict copies in the snapshot are not written back, so a newer Rime installation is never overwritten.

## Architecture

No third-party dependencies: archiving shells out to the system `/usr/bin/zip` and `/usr/bin/unzip`; hashing uses CryptoKit SHA256. Non-sandboxed (it must read configs across the home directory), build it yourself.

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
| `ContentView` | SwiftUI UI: backup/restore tabs, search filtering, language menu, settings |
| `SelfTest` | Hidden checks: `--self-test` fake-home full cycle; `--scan-only` read-only scan of the real home |

Data flow (backup): `Scanner` → user selection → `BackupEngine` staging + directory rebuild → manifest + environment report → zip. Restore is the reverse, plus PreRestore saving and path validation throughout.

Security model: non-sandboxed but read-only while scanning, writes zips only where the user chose; restore writes only inside the home directory (except the Rime userdb returning to the sync folder), with traversal validation on both manifest and zip entries; SSH/GPG/token files are excluded at both the catalog and `PathSafety` layers (except known redactable dev-tool configs, which enter the archive only redacted); custom items get the same redaction/blocking; never writes `/etc` or launchctl, never needs admin rights.

## Build

Requires Xcode (macOS 14+ deployment target, universal Intel + Apple Silicon, non-sandboxed, build it yourself):

```sh
open ConfigMate.xcodeproj   # run from Xcode
# or from the command line:
xcodebuild -project ConfigMate.xcodeproj -scheme ConfigMate -configuration Release build
xcodebuild -project ConfigMate.xcodeproj -scheme ConfigMate test
```

Hidden self-check modes (full scan → backup → change detection → restore cycle against a temporary fake home, including empty-directory preservation and the environment report; never touches real configs):

```sh
ConfigMate.app/Contents/MacOS/ConfigMate --self-test   # full cycle
ConfigMate.app/Contents/MacOS/ConfigMate --scan-only   # read-only scan of the real home
```

## License

[MITNC-1.0](LICENSE) (MIT + NO CLAUDE)
