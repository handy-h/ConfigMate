# 配置管家 ConfigMate

[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-blue.svg)](LICENSE)

macOS 原生应用（SwiftUI），自动扫描本机各工具的配置文件，勾选后打包备份为 zip，换新机或重装时一键还原。简体中文 / English 双语界面，跟随系统语言，可在设置中手动切换。当前版本 1.1.0。

## 下载安装

到 [GitHub Releases](https://github.com/handy-h/ConfigMate/releases) 下载最新 `ConfigMate-<版本>.dmg`（macOS 14+，Intel + Apple Silicon 通用包），打开后把 ConfigMate 拖进 Applications。本包为 ad-hoc 签名、未经 Apple 公证，首次打开若被 Gatekeeper 拦截，请右键点击应用选择「打开」，或执行 `xattr -dr com.apple.quarantine /Applications/ConfigMate.app`。

发版方式：推送与工程 `MARKETING_VERSION` 一致的 `vX.Y.Z` tag，GitHub Actions 自动跑单元测试、构建通用包、生成 DMG 与校验和并发布 Release（见 `.github/workflows/release.yml`）；推 main 只跑 CI 测试。

## 功能

- **自动扫描 + 搜索**：内置规则库覆盖 Rime（鼠须管）、fish / zsh / bash / Nushell / Atuin / Starship、Ghostty / kitty / Alacritty / WezTerm / tmux / Zellij、Helix / Neovim / Vim / VS Code / Cursor / Zed / Sublime Text、Git / lazygit / gitui、开发工具设置（Node / Python / Java / Ruby / PHP / Docker / GitHub CLI / Brewfile，见「开发工具配置与脱敏」）、环境变量（见下）、Yazi / btop / bat / mpv / Karabiner / Hammerspoon / AeroSpace 等。列表显示分类、路径、文件数、目录数、大小、最后修改时间，可展开查看每个项目包含的文件；顶部搜索框可按名称或路径过滤（如输入 `fish`）。
- **整文件夹备份**：目录型工具（如 `~/.config/fish`）整个文件夹打包，空子目录（如 `completions/`、`functions/`）也会记录并在还原时重建。少数编辑器是选择性备份：VS Code / Cursor 只备 `settings.json` + `keybindings.json` + `snippets`（避免 `workspaceStorage` 等巨大缓存），Sublime Text 只备 `Packages/User`。
- **自定义项目**：可手动添加家目录内任意文件/目录作为备份项，持久保存；含敏感文件的路径会被拒绝。
- **备份为 zip**：文件名 `ConfigMate-yyyyMMdd-HHmmss.zip`，包内含 `manifest.json`（备份时间、来源机器、每项原始路径、目录清单与 SHA256）和 `environment-report.txt`（环境报告，见下）。
- **还原**：选择 zip 后按 manifest 列出项目勾选确认；先重建目录结构，再写文件；覆盖前把现有配置自动另存到 `~/Library/Application Support/ConfigMate/PreRestore/<时间戳>/`。manifest 与 zip 内的路径都做穿越校验，不会写出家目录。旧版（1.0）备份包仍可还原。
- **变更提示**：记住上次成功备份时每项的 SHA256（含目录结构），列表标出「自上次备份后有变化 / 未变化 / 从未备份」。
- **敏感文件保护**：SSH、GPG、云凭据与含 token/secret/credential 的文件完全不进入扫描列表；缓存、日志、`*.bak*`、`.git` 等自动排除。

## 开发工具配置与脱敏

目标是新设备装好工具后还原配置立马能用。「开发工具」分类收录：Node（`.npmrc`、`.yarnrc.yml`、`.yarnrc`、pnpm `rc`、`.bunfig.toml`）、Python（pip.conf、`.condarc`、uv.toml、Poetry config.toml）、Java（`.gradle/gradle.properties`、`.m2/settings.xml`）、Ruby（`.gemrc`、`.bundle/config`）、PHP（Composer `config.json`）、Docker（`.docker/config.json`）、GitHub CLI（`config.yml`）、Homebrew 的 `~/Brewfile`（新机 `brew bundle` 一键装工具）。存在才显示。

这些文件里不少带凭据，处理原则是**脱敏备份**，既不整文件排除、也不明文带 token：

- 备份时把 token/password/auth 相关的值替换为占位符 `__CONFIGMATE_REDACTED__`，覆盖 `_authToken`、`*password*`/`*token*` 键、`<password>` XML、Docker `auths.*.auth` 与 `identitytoken`、Composer 的 `github-oauth`/`http-basic`、URL 内嵌凭据（如 pip `index-url` 里的 `user:pass@`）、Authorization 头等形态；registry 地址等非凭据行原样保留。自定义添加的目录里有这类文件时同样脱敏。
- manifest 记录哪些文件被脱敏；还原写回脱敏版并明确提示重新登录/补填凭据的工具（如 npm、Docker、Maven 私服），不会静默。
- 变更检测按脱敏后内容算哈希，单纯轮换 token 不会误报变化。
- 明确不收的凭据类配置：`.kube/config`、`.aws/`、`.config/gcloud/`、`.azure/`（整份就是凭据，没有可脱敏保留的配置部分）、GitHub CLI 的 `hosts.yml`（含 OAuth token）、Composer 的 `auth.json`、Cargo 的 `credentials.toml`、SSH/GPG——这些请在新机重新登录生成。

## 环境变量

分三层处理，都不需要管理员权限：

1. **Shell 变量**：写在 `~/.zshrc`、`~/.config/fish/conf.d/*.fish`、`fish_variables` 等文件里的变量，随 zsh / fish / bash 项目整包备份还原——这本来就是它们生效的地方。
2. **各工具环境文件**：「环境变量」分类单独列出 Go 的 `go env` 文件（`~/Library/Application Support/go/env`，只备这个文件，绝不备同目录的 `telemetry/`）、direnv、mise、Cargo 配置（`~/.cargo/config.toml`，`credentials.toml` 被敏感规则挡住）、rustup `settings.toml`、asdf 的 `.tool-versions` / `.asdfrc`，存在才显示，可勾选备份还原。
3. **系统级清单（仅供核对）**：每次备份在 zip 根目录附 `environment-report.txt`，记录 `/etc/paths`、`/etc/paths.d/*`、`/etc/manpaths(.d)` 的内容、`launchctl getenv` 常见变量（PATH、JAVA_HOME、GOPATH、GOROOT、ANDROID_HOME、LANG 等），以及 go/node/npm/python3/java/gradle/fish/git/brew 的版本清单（尽力探测，找不到会标注），方便新机对照安装。它**不会自动还原**——写 `/etc` 和 launchctl 变量需要管理员权限，换新机时对照报告手动设置即可。还原页会提示包内有这份报告。

## Rime 说明

Rime 只备份**官方同步功能生成的文件**：应用解析 `~/Library/Rime/installation.yaml` 的 `sync_dir` 与 `installation_id`，打包同步快照目录 `sync_dir/<installation_id>/`（含 `*.custom.yaml` 与 `*.userdb.txt` 词库导出），不备份整个 `~/Library/Rime`。若快照比本地 custom 文件旧，备份前会提醒先在鼠须管菜单执行同步。

还原时 `*.custom.yaml` / `user.yaml` / `custom_phrase.txt` 写回 `~/Library/Rime`，`*.userdb.txt` 放回同步快照目录；完成后请在鼠须管菜单执行「重新部署」，再执行一次同步导入词库。快照里的 schema/dict 副本不会写回，避免覆盖更新的 Rime 安装。

## 架构说明

无第三方依赖：zip 打包/解包调用系统 `/usr/bin/zip`、`/usr/bin/unzip`，哈希用 CryptoKit SHA256。非沙盒（需要读家目录各处配置），自己构建使用。

| 模块 | 职责 |
|---|---|
| `Catalog` | 内置扫描规则库：分类顺序、每项的名称/相对路径/类型；整文件夹与选择性备份的取舍在这里定义 |
| `Scanner` | 按规则扫描家目录，产出可展示项目：文件清单、目录清单（含空目录）、大小、修改时间、内容哈希、变更状态；Rime 走同步快照专用路径 |
| `BackupEngine` | 把勾选项复制到临时 staging（重建目录结构）、写 `manifest.json` 与 `environment-report.txt`、调用系统 zip 打包 |
| `RestoreEngine` | 校验 zip 条目与 manifest 路径、解压、按 manifest 重建目录并写回文件、覆盖前另存 PreRestore |
| `EnvironmentReport` | 生成环境报告：`/etc/paths(.d)`、`/etc/manpaths(.d)`、`launchctl getenv` 变量与工具版本清单 |
| `Redaction` | 凭据脱敏：把文本配置里的 token/password/auth 值替换为占位符，扫描哈希、zip 内容与还原口径一致 |
| `RimeSupport` | 解析 `installation.yaml`、定位同步快照、判断快照是否过期、决定还原目标路径 |
| `PathSafety` | 安全规则：敏感文件判定、通用排除（缓存/日志/*.bak）、相对路径校验与家目录包含检查（防路径穿越） |
| `Hashing` | 文件与整项的 SHA256（整项哈希含目录结构，增删空目录也算变化） |
| `StateStore` | 本地状态持久化：上次备份哈希、自定义项目、PreRestore 目录（存 Application Support） |
| `L10n` | 简中/英文文案表；跟随系统或手动切换，运行时立即生效 |
| `AppState` | UI 状态与动作编排：扫描、勾选、备份、还原、自定义项目增删 |
| `ContentView` | SwiftUI 界面：备份/还原双页签、搜索过滤、语言菜单、设置页 |
| `SelfTest` | 隐藏自检：`--self-test` 假家目录全流程；`--scan-only` 真实家目录只读扫描 |

数据流（备份）：`Scanner` 扫描 → 用户勾选 → `BackupEngine` 复制到 staging 并重建目录 → 写 manifest + 环境报告 → zip。还原是逆过程，外加覆盖前另存与全程路径校验。

安全模型：应用非沙盒但只读扫描、只在用户选定的目录写 zip；还原只写家目录内（Rime 的 userdb 写回同步目录除外）、manifest/zip 路径双重穿越校验；SSH/GPG/token 类文件在规则库与 `PathSafety` 两层都被排除（已知可脱敏的开发工具配置除外，脱敏后才入包），自定义添加同样脱敏或拦截；不写 `/etc`、不改 launchctl、不需要管理员权限。

## 构建

需要 Xcode（macOS 14+ 部署目标，Intel + Apple Silicon 通用架构，非沙盒，自己构建使用）：

```sh
open ConfigMate.xcodeproj   # 在 Xcode 中运行
# 或命令行：
xcodebuild -project ConfigMate.xcodeproj -scheme ConfigMate -configuration Release build
xcodebuild -project ConfigMate.xcodeproj -scheme ConfigMate test
```

隐藏自检模式（用临时假家目录跑扫描→备份→变更检测→还原全流程，含空目录保留与环境报告检查，不碰真实配置）：

```sh
ConfigMate.app/Contents/MacOS/ConfigMate --self-test   # 全流程自检
ConfigMate.app/Contents/MacOS/ConfigMate --scan-only   # 只读扫描真实家目录并打印
```

## 许可证

[MITNC-1.0](LICENSE)（MIT + NO CLAUDE）
