# 配置管家 ConfigMate

> **新版已发布**：ConfigMate 已用 Tauri 2 + Rust 重构为跨平台应用（macOS + Linux），请前往 [ConfigMate_Rust](https://github.com/handy-h/ConfigMate_Rust) 下载 v2.0.0。本仓库为 macOS SwiftUI 旧版，不再更新；旧版备份 zip 仍可被新版还原。

[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-blue.svg)](LICENSE)

macOS 原生应用（SwiftUI），自动扫描本机各工具的配置文件，勾选后打包备份为 zip；换新机或重装时可选择备份包、核对项目并确认还原。1.3.0 起新增「配置」页签，可图形化编辑常用工具的高频设置。简体中文 / English 双语界面，跟随系统语言，可在设置中手动切换。当前版本 1.3.0。

## 下载安装

到 [GitHub Releases](https://github.com/handy-h/ConfigMate/releases) 下载最新 `ConfigMate-<版本>.dmg`（macOS 14+，Intel + Apple Silicon 通用包），打开后把 ConfigMate 拖进 Applications。公开分发包使用 **Developer ID Application** 签名并启用 **Hardened Runtime**，app 与 DMG 均经 Apple `notarytool` 公证和 `stapler` 贴票；发布前还会验证最终 `Info.plist` 版本、双架构、签名、Gatekeeper 评估与 DMG 内容。

发版方式：推送与工程 `MARKETING_VERSION` 一致的 `vX.Y.Z` tag，GitHub Actions 自动跑 Debug 单元测试与完整自检、构建通用 Release、签名、公证、生成 DMG 与校验和并发布 Release（见 `.github/workflows/release.yml`）。缺少任何发布证书或公证 secrets 都会直接失败，不会退回发布 ad-hoc / 未公证包；推 main 只跑 CI 测试。

## 功能

- **自动扫描 + 搜索**：内置规则库覆盖 Rime（鼠须管）、fish / zsh / bash / Nushell / Atuin / Starship、Ghostty / kitty / Alacritty / WezTerm / tmux / Zellij、Helix / Neovim / Vim / VS Code / Cursor / Zed / Sublime Text、Git / lazygit / gitui、开发工具设置（Node / Python / Java / Ruby / PHP / Docker / GitHub CLI / Brewfile，见「开发工具配置与脱敏」）、环境变量（见下）、Yazi / btop / bat / mpv / Karabiner / Hammerspoon / AeroSpace 等。列表显示分类、路径、文件数、目录数、大小、最后修改时间，可展开查看每个项目包含的文件；顶部搜索框可按名称或路径过滤（如输入 `fish`）。
- **整文件夹备份**：目录型工具（如 `~/.config/fish`）整个文件夹打包，空子目录（如 `completions/`、`functions/`）也会记录并在还原时重建。少数编辑器是选择性备份：VS Code / Cursor 只备 `settings.json` + `keybindings.json` + `snippets`（避免 `workspaceStorage` 等巨大缓存），Sublime Text 只备 `Packages/User`。
- **自定义项目**：可手动添加家目录内任意文件/目录作为备份项，持久保存；含敏感文件的路径会被拒绝。
- **备份为 zip**：文件名 `ConfigMate-yyyyMMdd-HHmmss.zip`，包内含 `manifest.json`（备份时间、来源机器、每项原始路径、目录清单与 SHA256）和 `environment-report.txt`（环境报告，见下）。
- **按合并语义还原**：选择 zip 后按 manifest 列出项目勾选确认；先重建目录结构，再写文件；覆盖前把现有配置自动另存到 `~/Library/Application Support/ConfigMate/PreRestore/` 下本次操作专属目录。manifest 与 zip 内的路径都做穿越及符号链接校验。旧版（1.0）备份包仍可还原。还原采用**合并**而非镜像语义：只写包内列出的文件/目录，不会把备份后新增、但不在包内的文件自动删除；它们仍可能继续生效，需自行检查。
- **变更提示**：记住上次成功备份时每项的 SHA256（含目录结构），列表标出「自上次备份后有变化 / 未变化 / 从未备份」。
- **敏感文件保护**：SSH、GPG、云凭据、私钥及纯凭据文件不进入备份；`.npmrc`、Docker `config.json` 等已明确支持的配置则在下节所述规则处理后以脱敏形式入包，两类行为不要混为一谈。缓存、日志、`*.bak*`、`.git` 等自动排除。

## 图形化配置（1.3.0 新增）

「配置」页签为七个工具提供精选设置面板：**Ghostty、Helix、npm、Go、kitty、fish、zsh**。不是通用文本编辑器，只开放高频、低风险、语义明确的设置项：

- **保真编辑**：只改动目标行，注释、空行、未知键与顺序原样保留；「未设置（用工具默认值）」与「显式设置」严格区分，恢复默认即删除该行。重复键、内联表、多行值等无法精确建模的写法标记只读，不猜测改写。
- **安全写入**：保存前查看 diff；原文件备份到 `~/Library/Application Support/ConfigMate/PreEdit/`（按文件隔离、权限 700/600），可一键回滚；编辑期间文件被外部修改会冲突提示并保留草稿；写入不离开家目录，凭据行不显示、不进 diff、原样保留。
- **主题与动作下拉**：Ghostty/Helix 主题从本机实际安装的主题中搜索选择（也可手填）；Ghostty/kitty 快捷键带动作列表（含中文说明）与录制式按键输入。
- **fish/zsh 托管片段**：不改写你的脚本，只写 ConfigMate 自己的片段文件（fish 的 `conf.d/configmate.fish`、zsh 的独立文件加 `.zshrc` 引用行）；可只读扫描现有 alias/PATH/EDITOR 等设置并勾选导入，原文件不动。

设计与安全模型见 [docs/gui-config-design.md](docs/gui-config-design.md)。

## 开发工具配置与脱敏

目标是新设备装好工具后还原配置立马能用。「开发工具」分类收录：Node（`.npmrc`、`.yarnrc.yml`、`.yarnrc`、pnpm `rc`、`.bunfig.toml`）、Python（pip.conf、`.condarc`、uv.toml、Poetry config.toml）、Java（`.gradle/gradle.properties`、`.m2/settings.xml`）、Ruby（`.gemrc`、`.bundle/config`）、PHP（Composer `config.json`）、Docker（`.docker/config.json`）、GitHub CLI（`config.yml`）、Homebrew 的 `~/Brewfile`（新机 `brew bundle` 一键装工具）。存在才显示。

这些文件里不少带凭据，处理原则是**脱敏备份**，既不整文件排除、也不明文带 token：

- 备份时把 token/password/auth 相关的值替换为占位符 `__CONFIGMATE_REDACTED__`，覆盖 `_authToken`、`*password*`/`*token*` 键、`<password>` XML、Docker `auths.*.auth` 与 `identitytoken`、Composer 的 `github-oauth`/`http-basic`、URL 内嵌凭据（如 pip `index-url` 里的 `user:pass@`）、Authorization 头等形态；registry 地址等非凭据行原样保留。自定义添加的目录里有这类文件时同样脱敏。
- manifest 记录哪些文件被脱敏；还原写回脱敏版并明确提示重新登录/补填凭据的工具（如 npm、Docker、Maven 私服），不会静默。
- 变更检测按脱敏后内容算哈希，单纯轮换 token 不会误报变化。
- 明确不收的凭据类配置：`.kube/config`、`.aws/`、`.config/gcloud/`、`.azure/`（整份就是凭据，没有可脱敏保留的配置部分）、GitHub CLI 的 `hosts.yml`（含 OAuth token）、Composer 的 `auth.json`、Cargo 的 `credentials.toml`、SSH/GPG——这些请在新机重新登录生成。

脱敏是基于已知文件与文本规则的降低风险措施，不是对所有格式、所有秘密的绝对保证。备份包仍含大量个人配置，应当按敏感数据保管；分享或上传前请检查内容，并使用受控、加密的存储位置。

## 环境变量

分三层处理，都不需要管理员权限：

1. **Shell 变量**：写在 `~/.zshrc`、`~/.config/fish/conf.d/*.fish`、`fish_variables` 等文件里的变量，随 zsh / fish / bash 项目整包备份还原——这本来就是它们生效的地方。
2. **各工具环境文件**：「环境变量」分类单独列出 Go 的 `go env` 文件（`~/Library/Application Support/go/env`，只备这个文件，绝不备同目录的 `telemetry/`）、direnv、mise、Cargo 配置（`~/.cargo/config.toml`，`credentials.toml` 被敏感规则挡住）、rustup `settings.toml`、asdf 的 `.tool-versions` / `.asdfrc`，存在才显示，可勾选备份还原。
3. **系统级清单（仅供核对）**：每次备份在 zip 根目录附 `environment-report.txt`，记录 `/etc/paths`、`/etc/paths.d/*`、`/etc/manpaths(.d)` 的内容、`launchctl getenv` 白名单变量（PATH、JAVA_HOME、GOPATH、GOROOT、ANDROID_HOME、LANG 等），以及 go/node/npm/python3/java/gradle/fish/git/brew 的版本清单，方便新机对照安装。报告只读取有大小上限的普通文件，跳过符号链接、目录、FIFO 与超限文件。版本探测只执行固定的系统 / Homebrew / MacPorts 可信目录中的工具，不搜索用户 PATH 或 `~/Builds`，仅转发最小白名单环境，只接受退出状态 0 的结果，并受单进程超时与总预算限制；因此未收录不等于工具未安装，失败或超时也会明确标注。机器名、HOME、USER 的值及可识别的家目录路径会脱敏，但其余系统路径和版本文本不是通用凭据扫描结果。报告**不会自动还原**——写 `/etc` 和 launchctl 变量需要管理员权限，换新机时对照报告手动设置即可。

## Rime 说明

Rime 只备份**官方同步功能生成的文件**：应用解析 `~/Library/Rime/installation.yaml` 的 `sync_dir` 与 `installation_id`，打包同步快照目录 `sync_dir/<installation_id>/`（含 `*.custom.yaml` 与 `*.userdb.txt` 词库导出），不备份整个 `~/Library/Rime`。若快照比本地 custom 文件旧，备份前会提醒先在鼠须管菜单执行同步。

还原时 `*.custom.yaml` / `user.yaml` / `custom_phrase.txt` 写回 `~/Library/Rime`，`*.userdb.txt` 放回同步快照目录；完成后请在鼠须管菜单执行「重新部署」，再执行一次同步导入词库。快照里的 schema/dict 副本不会写回，避免覆盖更新的 Rime 安装。

## 架构说明

无第三方依赖：zip 打包/解包调用系统 `/usr/bin/zip`、`/usr/bin/unzip`，哈希用 CryptoKit SHA256。应用非沙盒（需要读取家目录各处配置）；本地构建与公开分发的签名要求见「构建」。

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
| `ConfigEditor` | 图形化配置引擎：各工具设置项定义、保真行级解析/改写（key=value、TOML、空格分隔、shell 托管片段）、主题发现、导入扫描、PreEdit 备份与回滚 |
| `ToolConfigView` | 配置页签界面：工具列表、设置表单、diff 预览、快捷键录制、已有设置导入 |
| `ContentView` | SwiftUI 界面：备份/还原/配置三页签、搜索过滤、语言菜单、设置页 |
| `SelfTest` | 仅 Debug 可用的隐藏自检：`--self-test` 假家目录全流程；`--scan-only` 真实家目录只读扫描 |

数据流（备份）：`Scanner` 扫描 → 用户勾选 → `BackupEngine` 复制到 staging 并重建目录 → 写 manifest + 环境报告 → zip。还原按上述**合并语义**写回，外加覆盖前另存与路径校验。

安全模型：应用非沙盒，扫描阶段只读；zip 写到用户选择的目录，同时在系统临时目录创建备份 staging / 还原解压目录，并在 `~/Library/Application Support/ConfigMate/` 保存状态与 PreRestore 副本。临时文件在操作结束或失败时清理。还原目标是家目录内的配置，Rime userdb 例外地写回经校验的 Rime 同步目录；manifest/zip 路径、真实父目录与符号链接均须校验。纯凭据文件会被排除，已知可脱敏配置则脱敏后入包；不写 `/etc`、不改 launchctl、不需要管理员权限。应用限制为单实例、单窗口，避免多个窗口共享状态造成操作串扰。这些措施用于降低风险，不代表对恶意备份包、未知凭据格式或本机全部威胁提供绝对安全保证。

## 构建

需要 Xcode（macOS 14+ 部署目标，Swift 6 语言模式，非沙盒）。下面的 Release 命令显式构建 arm64 + x86_64 通用包；测试目标依赖宿主 app 与 `@testable import`，**只在 Debug 配置运行**：

```sh
open ConfigMate.xcodeproj   # 在 Xcode 中运行
# 通用 Release：
xcodebuild -project ConfigMate.xcodeproj -scheme ConfigMate \
  -configuration Release -derivedDataPath build \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build
# Debug 单元测试：
xcodebuild -project ConfigMate.xcodeproj -scheme ConfigMate \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath build test
```

本地手工构建默认仍是 ad-hoc 签名，并不等于可公开分发的公证包。维护者的公开 Release 必须配置 `DEVELOPER_ID_CERTIFICATE_BASE64`、`DEVELOPER_ID_CERTIFICATE_PASSWORD`、`NOTARYTOOL_APPLE_ID`、`NOTARYTOOL_PASSWORD`、`APPLE_TEAM_ID`；发布 workflow 会完成 Developer ID 签名、Hardened Runtime、notarytool 与 staple，缺项时明确失败。

隐藏自检仅在 **Debug** 构建中提供（用临时假家目录跑扫描→备份→变更检测→还原全流程，含空目录保留与环境报告检查，不碰真实配置）。Release 不包含这些 CLI 模式：

```sh
build/Build/Products/Debug/ConfigMate.app/Contents/MacOS/ConfigMate --self-test   # 全流程自检
build/Build/Products/Debug/ConfigMate.app/Contents/MacOS/ConfigMate --scan-only   # 只读扫描真实家目录并打印
```

## 许可证

[MITNC-1.0](LICENSE)（MIT + NO CLAUDE）
