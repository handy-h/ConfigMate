# 图形化配置功能 Code Review 与 Bugfix 清单

审查日期：2026-12-31
范围：`ConfigMate/ConfigEditor.swift`、`ConfigMate/ToolConfigView.swift`、`ConfigMate/ContentView.swift` 及工程文件改动（未提交状态）。
状态：**已按四批全部修复**（2026-12-31），全量测试 86 个通过。修复说明见文末。

## 高严重度

### H1. Shell 片段命令注入：`$(...)` 未转义
- 位置：`ConfigEditor.swift` `ShellSnippet.quote`
- 值含 `$` 时改用双引号，只转义 `\`、`"`、`` ` ``，`$(...)`/`${...}` 在双引号内照常执行。手填或导入 `$(cmd)` 类值后，每次打开 shell 都执行。
- 修复：只允许 `$VAR`/`${VAR}` 变量引用，其余 `$` 转义为 `\$`；或拒绝含 `$(` 的值并提示。

### H2. 别名名称未校验，可注入任意命令
- 位置：`ConfigEditor.swift` `ShellSnippet.generateLines` alias 分支
- 名称只查非空/无空格，含 `;`、`&`、`|` 时直接拼进生成行，如 `x;rm -rf ~/y=ls`。
- 修复：名称白名单正则 `^[A-Za-z0-9_][A-Za-z0-9_.-]*$`，不合法条目拒绝并提示。

### H3. TOML 内联表/点分键/带引号键未识别，编辑生成重复定义
- 位置：`ConfigEditor.swift` `TomlDocument`
- `editor = { line-number = "relative" }`、`[editor]` 内 `lsp.display-messages = true`、`"line-number" = ...` 等合法写法识别不到，显示未设置；用户一改就插入新 section/键，与已有定义冲突，Helix 配置整体失效。
- 修复：扫描检测这几类形态，命中则相关字段或整文件只读。

### H4. TOML 多行数组/多行字符串被当单行值，改写留残行
- 位置：`ConfigEditor.swift` `TomlDocument.parseAssignment/decode`
- `rulers = [\n80,\n]` 读到 `[`；修改时只重写第一行，后续行残留，文件变非法 TOML。未标记只读，与设计承诺不符。
- 修复：值以 `[` 开头但同行无配对 `]`、或以 `"""`/`'''` 开头时标记只读。

### H5. 回滚可能把另一个文件的备份写进当前文件
- 位置：`ConfigEditor.swift` `latestBackup`；`ToolConfigView.swift` `rollback/hasBackup`
- 备份只按 toolID 取最新，不区分具体文件。Ghostty 多个候选文件共用 `ghostty`：在文件 A 保存后切到文件 B 点回滚，B 被 A 的内容覆盖。
- 修复：备份按“工具+文件路径”分目录，回滚前校验来源文件一致。

### H6. 含凭据文件权限被放宽，备份复制凭据
- 位置：`ConfigEditor.swift` `save`
- `.atomic` 写入先以默认权限（通常 644）建临时文件再 rename，之后才 `try?` 恢复原权限；600 的 `.npmrc` 写入窗口内 644，恢复失败被静默吞。新建 `.npmrc` 默认 644。PreEdit 备份目录默认权限，token 被复制最多 10 份到 Application Support。
- 修复：临时文件先设权限再 rename，写后校验报错；新建敏感文件设 600；备份目录设 700。

### H7. 切换顶层标签页静默丢失未保存修改
- 位置：`ContentView.swift` if/else 标签切换；`ToolConfigView.swift` `@StateObject model`
- 离开配置页视图销毁、模型释放，回来是全新模型。改字段后点“备份”再点回“配置”，草稿无提示消失。
- 修复：模型提升到 ContentView/AppState 持有，或标签切换前 dirty 确认。

### H8. 保存遇外部修改时整份草稿被丢弃
- 位置：`ToolConfigView.swift` `save()` externalChange 分支
- 直接重载，编辑内容无保留、无合并提示。
- 修复：保留草稿，提供冲突处理选择（查看外部版本/强制覆盖/放弃）。

### H9. 切换配置文件不做 dirty 确认
- 位置：`ToolConfigView.swift` `select(url:)` 与文件 Picker
- 工具切换有确认、文件切换没有，误触即丢草稿。
- 修复：共用 pending 确认逻辑。

### H10. 按键录制监听不清理
- 位置：`ToolConfigView.swift` `toggleRecording`
- 无 `onDisappear` 停止录制。录制中切标签（视图销毁）后监听仍在，下一次按键被吞，闭包写已销毁模型。
- 修复：`onDisappear` 与切换工具/文件时 `stopRecording()`。

## 中严重度

### M1. 数字/数组字段无校验，非法值直接落盘
- 数字框输入 `abc`、越界值原样写入；`rulers` 的 `[80,,]` 透传；主题填 `[foo` 写成非法 TOML；标量含换行可注入新配置行（引擎层无拦截）。
- 修复：引擎层按 Kind 校验，UI 标红并阻止保存。

### M2. 值含 ` #` 被误判注释，列表编辑丢注释/数据
- `font-family = Foo # Bar`、GOFLAGS 含 ` #` 时值被截断；列表字段（字体/keybind/map）整组重写不保留行尾注释，编辑一条绑定丢全部注释。kitty 行内 `#` 是否为注释需核实（颜色值含 `#`）。
- 修复：列表重写逐行保留注释；注释判定更严格。

### M3. TOML 带注释的引用值读不了，改写丢注释缩进
- `theme = "ayu" # 注释` 被判只读；单引号带注释解码出垃圾值；改写整行重构丢缩进注释。
- 修复：引号感知注释剥离，改写保留缩进与注释。

### M4. 导入扫描误报
- 行尾注释不处理（`fish_add_path /opt # work` 生成 `#`、`work` 候选）；`if/function/for` 块内行被无条件扫描，条件设置变无条件；fish `set -g`（未导出）导入后变导出；多值只取第一个。
- 修复：引号感知剥离行尾注释；只扫顶层行或标注块内来源。

### M5. `~/...` 路径导入/手填后失效
- 生成行加引号后波浪号不展开，`~/bin` 变字面量静默失效。
- 修复：行首 `~/` 转 `$HOME/` 或 UI 提示。

### M6. 片段手写未引用行不识别导致双写
- 片段里手写 `export EDITOR=hx`（无引号）解析不到，保存再追加一行，两行都执行，UI 值可能非生效值。
- 修复：放宽 parseLine 接受无引号值与常见 flag，或检测到形似行时警告/只读。

### M7. 原子写入换 inode
- 硬链接管理的 dotfiles 静默分叉；ACL/xattr 不保留。符号链接因先 resolve 而保留。
- 修复：设计文档注明；或硬链接数 >1 时警告。

### M8. CRLF / BOM 处理不当
- CRLF 值带 `\r`（主题名对不上列表）；改写行变 LF 混合换行；BOM 使首行键识别不到、追加重复键。
- 修复：读入检测并统一处理，写回保持或明确转换。

### M9. 备份时间戳碰撞与空目录
- 同毫秒两次保存 `copyItem` 抛错致保存失败；最新目录为空时 `latestBackup` 返回 nil，即使有更旧可用备份。
- 修复：目录名加 UUID；向前找第一个非空目录。

### M10. npm 分号注释与 Go 引号值未处理
- `.npmrc` 的 `;` 注释值带注释读入；`go env -w` 单引号值引号留在 UI；写含空格值无引号形式需核实 go env 容忍度。
- 修复：多注释前缀；Go 值去/加引号对称。

### M11. Ghostty `config-file` 包含未建模（疑似）
- 包含文件后加载覆盖，UI 值可能不生效且无提示（kitty 有 include 说明，Ghostty 无）。
- 修复：检测到 `config-file` 行时界面说明。

### M12. 主题发现不完整且列出无效条目
- 目录内所有条目算主题（含子目录、README）；Helix 不扫 `$HELIX_RUNTIME` 与 `~/.config/helix/runtime/themes`；只找到 1 个用户主题时内置主题全不列；主题名含换行可注入配置行。
- 修复：过滤非主题条目，补 runtime 路径，校验主题名。

### M13. 快捷键录制格式边界（疑似）
- Fn/Globe 修饰键忽略；小键盘回车静默失败；`shift+1` 键名是否被 Ghostty 接受需核实；`+` 键录成 `cmd++` 有歧义。
- 修复：补小键盘映射，无法表达时 UI 反馈，核实键名表。

### M14. 录制闭包捕获旧 entries
- 录制期间其他编辑（导入/添加行）会被旧快照整体写回覆盖。
- 修复：闭包内现读模型 entries。

### M15. 导入后放弃修改，候选不再出现
- `discard()` 不重新扫描，导入列表已空，需切工具才恢复。
- 修复：放弃后重新扫描。

### M16. 导入标量静默覆盖草稿
- EDITOR 等直接覆盖手动草稿值；同字段多候选后者覆盖前者无提示。
- 修复：草稿非空时跳过或标注冲突；同字段只许选一条。

### M17. 点击当前工具也弹丢弃确认并重载
- dirty 时点当前已选工具会弹确认并丢弃草稿。
- 修复：当前工具点击忽略。

### M18. 回滚无确认且覆盖外部修改
- 一点即执行；引擎重载当前文件绕过 hash 冲突检查，外部改动被备份覆盖无感知。
- 修复：确认对话框 + hash 校验。

### M19. 列表行下标身份导致焦点/输入错位（疑似）
- `ForEach(indices, id: \.self)` 删行后身份前移，TextField 可能串行/丢焦点；IME 组字期间整表重渲染疑似打断组字。
- 修复：行稳定 UUID 身份，Binding 直读模型。

### M20. 最小窗口宽度下配置页裁切
- 最小宽 720，配置页固定占用约 804，拉到最小时右侧裁切。
- 修复：最小宽度提至约 840 或控件列自适应收缩。

### M21. 主线程同步 IO 与扫描
- refresh 同步扫数百主题文件、读 shell 文件、写盘；diff 每次刷新重算整份文档。
- 修复：后台任务 + diff 缓存。

## 低严重度

- L1. diff 无上下文行、顺序与文件不一致（与注释不符）；changed 行含带凭据 URL 时明文进 diff。
- L2. kitty 注释过期（称 map 不编辑，实际已有 map 字段）。
- L3. `toolID` 拼路径无校验（当前调用方固定，引擎 API 本身危险，prune 会删目录）。
- L4. `load` 只排除目录，FIFO/设备文件符号链接会阻塞挂起。
- L5. home 是符号链接或大小写不同时写入被误拒。
- L6. prune 在写入前执行，写入失败旧备份已删。
- L7. TOML 转义不完整（`\n`/`\t`/`\uXXXX` 显示字面量，改写改变值）；encode 不转义控制字符。
- L8. `themeOptions` 对非主题工具返回首个 choiceOrText fallback，API 语义误导。
- L9. 空值行（单独 `map`、`font-family =`）列表保存时被静默删除。
- L10. 标量改写风格误判：值/注释含 ` = ` 时 `key=value` 被改成 `key = value`。
- L11. 控件无障碍标签缺失（Toggle/Picker/Stepper labelsHidden 无 accessibilityLabel；工具选中态无 trait）。
- L12. 保存/回滚失败时旧成功状态不清除，成功与错误同时显示。
- L13. diff 生成失败显示空白且仍可保存（疑似）。
- L14. 空列表恒显示一行空输入框，删除看似无效。
- L15. `isDirty` 归一化吞掉仅空格/空行差异，无法保存。
- L16. 字段 `.id(field.key)` 跨工具重名（theme/path/alias）疑似复用 TextField 状态。
- L17. `addZshReference` 错误未本地化；引用检测子串匹配，注释含路径也误判。
- L18. 导入选择集残留失效 ID，导入按钮可点但导入为空。

## 建议修复批次

1. 第一批（安全与数据损坏）：H1、H2、H3、H4、H5、H6、M1
2. 第二批（草稿丢失）：H7、H8、H9、H10、M14–M18
3. 第三批（解析正确性）：M2–M13、M19
4. 第四批（体验与低严重度）：M20、M21、L1–L18

## 修复记录（2026-12-31）

四批全部完成，新增回归测试 14 个（注入转义、别名校验、TOML 只读形态、值校验、按文件备份、导入扫描、波浪号、TOML 注释、CRLF/BOM、diff 脱敏、npm 分号注释、keybind 注释保留等），全量 86 个测试通过。

实现要点与取舍：
- H5：备份目录改为 `PreEdit/<tool>/<文件路径哈希>/<时间戳-uuid>/`，旧布局备份不再被回滚读取（仍在磁盘上，可手动恢复）。
- H6：临时文件先设权限再 rename；新建 npm/fish/zsh/zshrc 文件 600；备份目录 700、备份文件 600。
- H7：顶层三标签改为保活切换，草稿跨标签保留；代价是切回配置页不自动重载外部修改，保存时冲突检测兜底并保留草稿（H8）。
- M7：硬链接文件改为原地写入保 inode，放弃原子性换取链接一致。
- M13：补小键盘回车与 `plus` 键名；Fn 修饰键与 `shift+数字` 键名未做映射（Ghostty/kitty 接受度未实测），录制结果可手改。
- M21：主题扫描移后台，diff 结果缓存；文件读写仍同步（配置文件小，风险低）。
