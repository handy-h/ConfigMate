# ConfigMate 代码审查缺陷修复报告（2026-12-31）

对应审查清单：`docs/bugfix/2026-12-31-code-review.md`（一、二次审查条目与三轮复核补充）。
修复原则：保持原有功能、公开接口与 manifest 格式兼容，不做无关重构；仅修复可确认或可复现的缺陷，并为新增路径补充回归测试。

## 一、验证结果

| 验证项 | 结果 |
| :--- | :--- |
| Debug `build-for-testing` | 通过（Swift 6 语言模式） |
| 单元测试（51 个用例） | 全部通过，0 失败（约 5 秒） |
| `--self-test` 自检 | `SELF-TEST PASS`，退出码 0（修复前在备份阶段 SIGILL 崩溃，退出码 132） |
| Release 构建 | 通过，`arm64 x86_64` 通用包，开启 Hardened Runtime，0 编译警告 |
| `git diff --check` | 无空白/格式错误 |

> 本机 `xcodebuild test` 启动 GUI 测试宿主时，经 LaunchServices 拉起 App 后未注入 XCTest（进程未加载 `XCTest.framework`，无测试连接），约 280 秒后被 SIGTERM 终止；改用 Xcode 自带 `xctest` CLI 直接加载构建产物中的 `ConfigMateTests.xctest` 完成全部用例验证。

## 二、按文件修复汇总

| 文件 | 问题原因概述 | 修复结果 |
| :--- | :--- | :--- |
| `EnvironmentReport.swift` | 空 `Data()` 调用 `reserveCapacity` 后拼接（`output + errorOutput`）触发 macOS Foundation `replaceBytes` 断言崩溃，`launchctl getenv` 空输出时必现；另有探测环境不隔离、双管道串行读取死锁、无超时、`/etc/paths.d` 未拒绝链接/超限文件、机器名/HOME/USER 未脱敏 | 移除两处 `reserveCapacity`；单线程 poll 非阻塞并发排空双管道；版本探测只走可信目录、白名单环境变量、退出码 0 才采信并纳入总预算；`/etc/paths.d` 拒绝链接与超限文件；敏感环境值脱敏 |
| `ConfigMateApp.swift` | `Darwin.flock` 与 SDK `flock` 类型同名导致编译失败；多窗口共享 AppState、退出/关窗无忙碌拦截、Release 暴露自检模式 | 改用 `fcntl(F_SETLK)` 记录锁（崩溃自动释放）；`isTestHost` 增加 `XCTestCase` 类检测；`originalDelegate` 标注 `nonisolated(unsafe)`；单实例 + 单 `Window` 场景；忙碌时拦截退出与关窗；`--self-test`/`--scan-only` 仅 DEBUG 可用 |
| `PathSafety.swift` | Docker `contexts/meta` 内层嵌套 `.ssh` 等敏感目录可绕过白名单；`.env*`、`.p8` 等后缀缺口；白名单先于敏感父目录；路径首尾被有损裁剪 | 除预期 `.docker` 组件外检查全部祖先目录；补全 `.env*`（保留 `.env.example`）、私钥扩展名与前缀；敏感父目录优先；校验不再有损 trim；还原目标做真实路径包含校验 |
| `Redaction.swift` | `${VAR:-明文默认值}` 被误判为纯动态引用而跳过；JSON 中 `https:\/\/user:pass@` 因转义绕过 URL 凭据规则；行首 `export`/fish/YAML 多行、BOM、重复键、正则重复编译等问题 | 收紧 `shellReference`；JSON 字符串按解码后内容执行通用脱敏并做原文范围替换（保留重复键与非敏感格式）；支持 BOM、前缀、多行块、PEM 头、URL query、conda token；热路径正则静态缓存 |
| `BackupEngine.swift` | 备份重读脱敏失败原因被忽略；扫描与备份之间文件变化、残包/同名合并、权限丢失、最终 zip 权限 0644、备份目标自包含 | 脱敏返回 `failureReason` 即中止该文件；备份时重算哈希与权限（0600 保底）；原子临时文件 + 改名，失败清理残包，最终包 0600；排除备份目标目录内的 `ConfigMate-*.zip` |
| `RestoreEngine.swift` | 解压前未做条目/大小预检，存在解压炸弹与路径穿越风险；不校验哈希；先删后拷无回滚；PreRestore 覆盖；`inspect` 不支持取消且失败残留临时目录；已存在目录权限重复计数 | 先解析中央目录预检条目数/总大小/单文件与路径再解压，解压后全树对账（拒符号链接与多余文件），逐文件校验 sha256；拒绝未来 `formatVersion`、重复 ID 与敏感目标；PreRestore 使用 UUID + 原子替换 + 失败回滚；`inspect` 透传取消标志并清理临时解压目录；仅在目录权限实际应用成功时计入统计 |
| `AppState.swift` | 自定义项重叠校验未覆盖当前 home 的 Catalog 路径与 Rime 快照路径；勾选状态被重置；临时目录泄漏；哈希保存误报；主线程阻塞与静默失败 | 换选/完成/失败/退出统一清理临时解压目录；选择新 zip 即失效并清理旧会话；保留原勾选；哈希保存失败单独提示；自定义项后台校验 + 黑名单 + 重叠拦截；失败状态弹窗回滚；支持阶段进度与取消，结果区分文件数与目录数 |
| `Scanner.swift` / `RimeSupport.swift` | 顶层符号链接绕过、Rime 快照脱敏/链接与 `installation_id` 穿越、FIFO 挂死、跳过文件静默丢失、扫描内存驻留；Rime 解析不支持 BOM/CRLF 与过期判断不准确 | 顶层路径 `resolvingSymlinksInPath` 后再过敏感检查；只收集普通文件并返回跳过清单与原因；快照文件走脱敏与链接检查；校验 `installation_id` 与相对 `sync_dir` 边界；处理 BOM/CRLF、注释与单引号转义；按内容哈希与更多文件判断快照过期 |
| `ProcessRunner.swift` | 先读 stdout 再读 stderr 死锁、无超时、只杀子进程、继承 `ZIPOPT`/`NODE_OPTIONS` 等污染环境 | 最小白名单环境；独立进程组；并发后台读取 stdout/stderr；超时/取消时 SIGTERM→SIGKILL 清理整个进程组；防止管道 EOF 拖延超时 |
| `StateStore.swift` / `Models.swift` / `Hashing.swift` | 状态文件损坏后清零覆盖、无 schema 版本；`Int64` 求和溢出；哈希拼接歧义 | Envelope 版本封装、原子写入 0600、损坏文件隔离重命名并阻断覆盖写入、保存失败向上抛出；尺寸非负与上限校验、安全求和；哈希编码消除分隔符歧义 |
| `Catalog.swift` / `L10n.swift` / `ContentView.swift` | macOS 路径遗漏、`XDG_CONFIG_HOME`/`ZDOTDIR` 未识别、确认文案不明确、忙碌未禁用、回车误触发备份、语言/格式化与无障碍问题 | 补全工具路径与受信任 XDG/ZDOTDIR 根；确认框明示项目/文件数与覆盖范围并标红 destructive 按钮；移除默认快捷键；忙碌时禁用列表与底栏；全选仅作用于过滤结果；路径/日期随语言格式化；补无障碍标签与 L10n 回退 |
| `SelfTest.swift` / `ConfigMateTests.swift` | 自检断言假阳性（自抛自接）；旧包仅测解码、脱敏/失败路径/双语/自检覆盖不足 | 独立 expect-throws 并分开测试 standard/Rime；补旧 V1 包真实还原、哈希篡改、ZIP 炸弹/路径、符号链接/FIFO、超时进程组、脱敏矩阵、L10n 全键一致性、launchctl 查询不崩溃等回归用例 |
| `project.pbxproj` / `.gitignore` / `.github/workflows/*` / `README*` / 审查文档 | Swift 5 模式、Release 未固定双架构与 Hardened Runtime、无效工程项、测试产物未忽略、CI 无 self-test、发布无公证与 tag 版本校验、README 表述过时 | `SWIFT_VERSION = 6.0`；Release `ARCHS = arm64 x86_64` 且 `ENABLE_HARDENED_RUNTIME = YES`；清理无效工程项；补全 `.gitignore`；CI 固定 action SHA、加超时与 Debug self-test；release workflow 校验全部 `MARKETING_VERSION`、Developer ID + Hardened Runtime + notarytool + stapler 并处理已存在 Release；同步中英文 README；审查文档追加三轮验证记录 |

## 三、无法确认或可能影响现有行为的风险

1. **CI 上的 `xcodebuild test` 未在远端实测**：本机 `testmanagerd`/LaunchServices 宿主注入链路异常导致 `xcodebuild test` 卡死（非断言失败），本机以 `xctest` CLI 完成验证。GitHub Actions 干净环境通常可正常注入，建议关注首次 CI 运行结果。
2. **Developer ID 签名与公证未实机验证**：本地只有 ad-hoc 签名能力，`release.yml` 的证书导入、公证、staple 与 GitHub Release API 分支需配置 Apple 凭据并推送 tag 后确认。
3. **脱敏收紧带来的预期行为变化**：
   - `${VAR:-secret}` 这类含默认值/备选值的 shell 展开不再视为纯动态引用，敏感键下整体替换为占位符，还原后需重新填写（fail-closed 取舍）。
   - JSON 字符串解码后做通用凭据脱敏，正文中带 `user:pass@` 链接或形似 `token=xxx` 的普通文本也会被替换，可能多脱敏少量非凭据文本。
4. **还原语义与前置条件**：还原仍为**合并**而非镜像删除（已在确认框明示）；还原根目录必须为已存在目录；PreRestore 与临时解压目录会短暂写入磁盘，界面与 README 已说明。
5. **UI 与窗口行为**：核心守卫与校验有测试覆盖，多显示器/Space 下的窗口唤起、VoiceOver 朗读、关窗与 Cmd+Q 的真实弹窗交互建议在桌面端手工确认。

## 四、版本说明

- `1.1.0` → `1.2.0`（`MARKETING_VERSION`），`CURRENT_PROJECT_VERSION` `2` → `3`。
- 本版本为缺陷修复与安全加固版本，manifest 格式与旧版备份包保持兼容。
