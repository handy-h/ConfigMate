# ConfigMate 代码审查问题清单

- 审查日期：2026-12-31
- 审查对象：v1.1.0，提交 `106f326`（全部代码，约 3000 行 Swift + 工程文件 + README）
- 审查方式：三路并行只读审查（备份/还原与安全核心、扫描/规则库/环境、界面/应用层/工程/测试），致命项已复核源码
- 状态：二次审查新增 N1–N23 已合并；全部问题进入统一修复，完成后逐项更新验证结果
- 二次审查：当前 `2b097dd`；新增 CI/Release 工作流纳入范围，窗口竞态采用单实例 + 单窗口方案

## 致命

### F1. shell 风格凭据脱敏绕过，token 明文进 zip

- 位置：`ConfigMate/Redaction.swift:117`
- 问题：行首键值正则要求行首直接是键名。以下常见写法全部不匹配：
  - `export GITHUB_TOKEN=xxx`（未加引号；引号版靠内联正则勉强覆盖）
  - fish 的 `set -gx MY_TOKEN xxx`
  - `fish_variables` 的 `SETUVAR MY_TOKEN:xxx`
  - Nushell 的 `$env.MY_TOKEN = xxx`
  - direnv `.envrc` 里的 `export ...`
  - YAML 列表项 `- token: xxx`
- 后果：`.zshrc` 里 export 的 token 被原样打包，违背「token 不备份」的承诺；zip 若同步到网盘即泄漏。
- 修复建议：行首允许 `export` / `declare -x` / `local` / `set -gx` / `SETUVAR` / `- ` 等前缀后再匹配键名。

### F2. 顶层符号链接绕过敏感文件拦截，可备份 SSH 私钥

- 位置：`ConfigMate/Scanner.swift:40-56`、`ConfigMate/PathSafety.swift:30`
- 问题：目录内部的符号链接做了跳过（Scanner 162-165 行），但目录项本身、单文件项本身是符号链接时不检查。`~/.npmrc` 若链到 `~/.ssh/id_rsa`，白名单直接放行，私钥内容被读入且脱敏正则不识别 PEM 块，明文进 zip。自定义项同理：`sensitivePaths` 只看词法路径，把私钥链接成 `~/mykey` 即可添加备份；`~/.config/atuin` 链接到 `~/.local/share/atuin` 会带出全量命令历史。
- 修复建议：扫描/添加时对顶层路径做 `resolvingSymlinksInPath` 后再做敏感判断；解析后落在敏感目录或家目录外的一律拒绝。

## 高

### H1. 还原路径只做词法校验，父目录符号链接可写出家目录

- 位置：`ConfigMate/PathSafety.swift:97-105`
- 问题：`destinationURL` 只做 `standardizedFileURL` 词法包含检查，全代码无 `resolvingSymlinksInPath`。`~/.config/fish` 或任一中间组件是链到家目录外的符号链接时，还原会写到链接目标处，PreRestore 的复制/删除同样跟随。
- 修复建议：写入前解析目标父目录真实路径，校验仍在家目录内。

### H2. zip 内符号链接条目未校验

- 位置：`ConfigMate/RestoreEngine.swift:28-37,139`
- 问题：只校验条目名就直接 `unzip -o`。符号链接条目会被创建并留在解压目录；源是链接时 `copyItem` 复制目标内容还是链接本身未经验证，前者可把任意文件读进配置位置，后者使配置位置变成指向任意文件的链接。
- 修复建议：解压后遍历解压目录，删除/拒绝一切符号链接再读 manifest。

### H3. 还原不查敏感路径，构造 manifest 可写敏感位置

- 位置：`ConfigMate/RestoreEngine.swift:50-66`
- 问题：manifest 校验只查路径穿越，不查 `PathSafety.isSensitive`。`originalRelativePath` 写 `.ssh/authorized_keys`、`Library/LaunchAgents/evil.plist` 都能通过并被写入。LaunchAgents 是持久化驻留面。
- 修复建议：还原目标命中敏感规则（.ssh/.gnupg/LaunchAgents 等）时拒绝并计入 skipped 明示。

### H4. Rime 快照扫描不脱敏、不查链接，installation_id 可穿越

- 位置：`ConfigMate/Scanner.swift:92-110`、`ConfigMate/RimeSupport.swift:62`、`ConfigMate/RestoreEngine.swift:80-81`
- 问题：快照文件只过敏感名检查，不走 Redaction；快照内指向 `~/.ssh/id_rsa` 的链接（名字任意）内容会被读出打包。`installation_id: ../../Documents/private` 或 `sync_dir` 指向任意绝对路径时，会把该目录顶层文件当 Rime 项备份，还原时 userdb.txt 也会写到那里。
- 修复建议：校验 installation_id 为单路径组件；快照文件同样过脱敏与链接检查。

### H5. 敏感名规则有缺口

- 位置：`ConfigMate/PathSafety.swift:12-24`
- 问题：只挡精确名 `.env`，`.env.local` / `.env.production` / `.envrc` 不挡（DATABASE_URL 等未必被脱敏）；扩展名缺 `.p8`（Apple AuthKey）、`.ppk`、`.kdbx`、`.ovpn`（内嵌私钥）、`.keytab`。出现在 `.config/<tool>` 或自定义目录里会明文进包。改名的私钥文件（如 `mykey.txt`）无内容检测。
- 修复建议：`.env*` 前缀一律敏感（保留 .env.example）；补扩展名；文本内容加 PEM 私钥头检测。

### H6. 还原不校验哈希，缺文件也报成功

- 位置：`ConfigMate/Models.swift:73`、`ConfigMate/RestoreEngine.swift:102,119`、`ConfigMate/AppState.swift:153-169`
- 问题：manifest 每文件有 sha256 但还原从不校验，zip 损坏/被篡改会静默还原错误内容。源文件缺失只记 skipped，全部 skipped、还原 0 个文件时仍弹「还原完成」（如 Rime 项在无同步设置的新机上还原）。
- 修复建议：还原前逐文件校验 sha256；restored=0 或有 skipped 时标题改为「部分完成/未还原任何文件」。

### H7. 还原中途失败无回滚，且先删后拷；失败报告误导

- 位置：`ConfigMate/RestoreEngine.swift:135-139`、`ConfigMate/AppState.swift:172-177`
- 问题：先 `removeItem(target)` 再 `copyItem(source)`，拷贝失败时原文件已不在原位；任一文件抛错即中断，已还原的不回滚；界面只报「还原失败」，不说已覆盖多少、失败文件、PreRestore 在哪，用户以为没动过。
- 修复建议：同目录临时文件原子替换；失败时报告已还原数、失败文件与 PreRestore 路径。

### H8. 操作中途退出应用无拦截

- 位置：`ConfigMate/ConfigMateApp.swift:21-28`、`ConfigMate/AppState.swift:9`
- 问题：无 `applicationShouldTerminate` 处理，`isBusy` 不参与退出决策。还原/备份中按 Cmd+Q 或关窗口，还原逐文件覆盖中途被杀，配置新旧混合且用户不知道写到哪。
- 修复建议：`isBusy` 时退出弹确认或延迟终止。

### H9. 重叠项目还原时 PreRestore 原件被覆盖丢失

- 位置：`ConfigMate/RestoreEngine.swift:71-72,130-133`、`ConfigMate/AppState.swift:202`
- 问题：自定义项与内置项重叠（如自加 `~/.config/fish`）或 manifest 重复条目时同一目标还原两次；第二次先删掉第一次保存的原始配置，再把第一次还原后的内容存为「原件」，回滚依据丢失。PreRestore 目录名只有秒级时间戳，同秒两次还原互相覆盖。
- 修复建议：PreRestore 目录加 UUID；preserved 已存在时不删除、改名保存；备份侧禁止与内置/已有项路径重叠的自定义项。

### H10. 脱敏的其他系统性遗漏

- 位置：`ConfigMate/Redaction.swift:25-28,74-78,89,117`、`ConfigMate/Scanner.swift:197-208`
- 问题：
  - 文件 >4MB、非 UTF-8（UTF-16 的 .npmrc）直接原样备份；
  - 值正则在空格处截断，`password = my secret phrase` 只脱敏第一个词；
  - 多行形态全漏：YAML 块标量 `token: |` 下一行、XML `<password>` 跨行、Maven `<passphrase>` 不在元素名单；
  - 键名缺 `passphrase`、裸 `bearer`/`cookie`/`session`/`signingKey`；
  - URL 查询串 `?token=`、conda `https://conda.anaconda.org/t/<token>/` 路径内 token 不处理。
- 修复建议：超限/不可解码的已知凭据类文件排除而非原样备份；值整体匹配到行尾/引号闭合；补多行处理与键名/URL 形态。

### H11. 还原解压临时目录从不清理

- 位置：`ConfigMate/AppState.swift:112-180`、`ConfigMate/RestoreEngine.swift:32-42`
- 问题：`inspect` 解压到 `/tmp/ConfigMateRestore-<UUID>`，还原完成/换选 zip/放弃/退出时都不删除（只有 SelfTest 手工删）。每次选 zip 都留一份完整配置副本，磁盘与隐私双泄漏。
- 修复建议：换选/完成/退出时删除 `session.extractedDirectory`。

### H12. 每次扫描勾选重置为全选

- 位置：`ConfigMate/AppState.swift:60`
- 问题：取消勾选某项后点「重新扫描」，或备份/还原完成、增删自定义项触发的自动扫描，都会把勾选重置为全部可选。下一次备份可能带上用户明确不想备的项目。
- 修复建议：保留仍存在项目的原勾选，仅新项目默认勾选。

### H13. FIFO 让扫描永久挂起；不可读文件静默丢弃

- 位置：`ConfigMate/Scanner.swift:149-152,173-212`
- 问题：不查文件类型，目录里有 FIFO 时 size=0 走小文件分支，`Data(contentsOf:)` 打开即阻塞，扫描线程挂死、`isBusy` 永不复位。权限不足的文件/子目录静默消失，备份不完整无提示。
- 修复建议：只收普通文件（`.isRegularFileKey`）；收集跳过清单并在 UI 报告。

### H14. zip 已生成但哈希保存失败时报「备份失败」

- 位置：`ConfigMate/AppState.swift:87-105`
- 问题：`createBackup` 成功后 `saveLastBackupHashes` 抛错走进同一 catch。备份已落盘却报失败，误导重复备份，变更提示与实际备份不一致。
- 修复建议：哈希保存失败单独提示「备份已完成，但变更记录保存失败」。


## 中

### M1. 扫描与备份竞态，manifest 哈希与包内容不一致

- 位置：`ConfigMate/Scanner.swift:203`、`ConfigMate/BackupEngine.swift:53-58`、`ConfigMate/AppState.swift:89-93`
- 脱敏内容扫描时定格，非脱敏文件备份时才拷贝；扫描后文件被改，zip 是新内容、manifest 是旧 sha256，旧哈希还被存为「上次备份」，变更提示失真；文件被换成链接/敏感内容也照单全收。修复：备份时重读校验哈希，不一致中止或以备份时内容重算。

### M2. 解压无大小/条目上限，zip 炸弹可填满磁盘

- 位置：`ConfigMate/RestoreEngine.swift:27-37`
- 读 manifest 前全量解压，无总大小/条目数/单文件上限。修复：先 `unzip -Z` 汇总，超限拒绝。

### M3. ProcessRunner 管道死锁；环境探测阻塞

- 位置：`ConfigMate/ProcessRunner.swift:19-20`、`ConfigMate/EnvironmentReport.swift:119-138,189-214`
- 先读 stdout 到 EOF 再读 stderr，stderr 超约 64KB 且 stdout 未关闭时互等，无超时。版本探测等进程结束才读管道，输出超缓冲假死到 8 秒超时；9 个工具多候选串行最坏阻塞数分钟；`terminate()` 只杀直接子进程，孙进程可残留；搜索目录含 PATH 相对条目与 `~/Builds/Runtimes/*/*/bin`，备份时无提示执行其中同名程序。修复：双管道并发读、加超时、只探测可信目录、总预算、杀进程组。

### M4. 备份失败留残包；同名竞态合并旧 zip

- 位置：`ConfigMate/BackupEngine.swift:87-96`
- 先查同名不存在再 `zip -r`，zip 对已存在归档是更新合并而非覆盖；检查与执行间同名出现（双开、同秒两次备份）会并入旧包保留陈旧条目；zip 中途失败半成品留在目标目录，外观与正常备份无异。修复：临时名写入、成功改名、失败删残包。

### M5. 权限丢失

- 位置：`ConfigMate/BackupEngine.swift:55`
- 脱敏内容 `Data.write` 默认 0644 落 staging，`.npmrc`/docker config 原本 0600 还原后变 0644，用户补填 token 后仍全局可读；目录权限不记录，`~/.config/fish` 的 0700 新机重建为 0755。修复：manifest 记录文件/目录 posix 权限并按记录设置，脱敏文件至少 0600。

### M6. 还原是合并不是镜像，旧文件残留未明示

- 位置：`ConfigMate/RestoreEngine.swift`（整体语义）
- 还原只写 manifest 内文件，备份后新增文件（如 `conf.d/` 后加脚本）还原后仍在并继续生效，「还原到旧状态」不成立。修复：确认文案明示合并语义，或提供可选镜像模式（删除多余文件进 PreRestore）。

### M7. 整文件夹误收历史/状态/大目录且默认全选

- 位置：`ConfigMate/PathSafety.swift:55-59`、`ConfigMate/AppState.swift:60`
- 排除名单只有 cache/logs 等少数名：Nushell `history.txt` 命令历史、mpv `watch_later/` 与 cookies.txt、`.vim` undodir（撤销文件含内容历史）/swap/插件目录可达数百 MB。默认勾选全部、无大小上限警告。修复：补排除项，单项超阈值默认不勾选并提示。

### M8. 自定义项校验不足

- 位置：`ConfigMate/AppState.swift:192-201`
- 只查相对路径和敏感名：选 `~/Library` 会整包收 Keychains/Cookies/Mail；与内置项重叠不拦截，同一文件备两份、还原互相覆盖（见 H9）。修复：黑名单目录 + 重叠提示。

### M9. 搜索框回车直接开始备份

- 位置：`ConfigMate/ContentView.swift:83-85,128-136,314-317`
- 备份按钮绑 `.keyboardShortcut(.defaultAction)`，搜索聚焦按 Return 触发备份；还原页同理先弹确认。修复：去掉 defaultAction 或搜索聚焦时禁用。

### M10. 忙碌时列表仍可操作，状态脱节

- 位置：`ConfigMate/ContentView.swift:124,157-164,179-185,282-288`、`ConfigMate/AppState.swift:215-219`
- 选目录/勾选/移除自定义/还原勾选未 `.disabled(state.isBusy)`；忙碌时移除自定义项改了数据后 `scan()` 被守卫吞掉，在途操作失败时列表长期显示已删除项目。修复：忙碌时禁用列表与底部栏，或操作结束无条件重扫。

### M11. 添加自定义目录主线程全量枚举

- 位置：`ConfigMate/AppState.swift:197`、`ConfigMate/Scanner.swift:225-237`
- `sensitivePaths` 在主线程同步枚举整棵树、收集全部命中才返回；选 `~/Library` 或含 node_modules 的目录界面冻结数秒到数分钟，无进度无取消。修复：后台任务、命中即早退。

### M12. 自定义项目保存失败静默吞掉；StateStore 损坏清零

- 位置：`ConfigMate/AppState.swift:211,217`、`ConfigMate/StateStore.swift:27-52`
- `try? store.saveCustomItems` 失败无感知，项目重启后消失；状态文件解码失败返回空，下次保存覆盖损坏文件，自定义项永久丢失；无 schema 版本。修复：失败弹错回滚；损坏时改名隔离并提示。

### M13. 错误信息与项目名不随界面语言

- 位置：`ConfigMate/AppState.swift:104,135,176`、`ConfigMate/Models.swift:195-200`、`ConfigMate/Catalog.swift`、`ConfigMate/ContentView.swift:267,323-325`
- 自有错误英文硬编码，Foundation 错误跟系统语言而非手动切换；英文界面仍显示 `Rime（鼠须管）`、`Go 环境`、`Cargo 配置` 与中文「字节」；备份时间显示原始 ISO 字符串。修复：错误带文案键、项目名走文案键、formatter 注入当前语言。

### M14. 还原确认框信息不足且默认全选

- 位置：`ConfigMate/AppState.swift:128`、`ConfigMate/ContentView.swift:38-43`
- 选 zip 后默认勾选全部；确认框只说「现有配置会被覆盖」，不报项目数/文件数，按钮无 destructive 角色。修复：列出覆盖范围，按钮标红。

### M15. manifest formatVersion 与重复 id 不校验

- 位置：`ConfigMate/RestoreEngine.swift:50-66`、`ConfigMate/ContentView.swift:280`、`ConfigMate/AppState.swift:128`
- 未来版本包被静默按旧格式还原；重复 id 两行同勾同取消、还原写两遍。修复：拒绝未知 formatVersion 与重复 id/路径。

### M16. 正式包内含隐藏 CLI 模式

- 位置：`ConfigMate/ConfigMateApp.swift:12-18`、`ConfigMate/SelfTest.swift:210-227`
- `--self-test`/`--scan-only` 在 Release 同样生效、任意位置命中；`--scan-only` 向 stdout 打印真实配置清单与路径；`--self-test` 写临时目录并执行 zip/unzip 与版本探测。`open --args --self-test` 启动窗口一闪退出无提示。修复：`#if DEBUG` 包裹或拆独立工具，README 同步。

### M17. 备份无进度无取消

- 位置：`ConfigMate/AppState.swift:80-108`
- 只有转圈，环境探测最坏拖数分钟（见 M3），用户只能强退，叠加 H8 产生半成品。修复：阶段进度 + 取消。

### M18. Rime 快照过期判断漏报为主

- 位置：`ConfigMate/RimeSupport.swift:67-79`
- 只比 `*.custom.yaml` 与快照最新 mtime：词库新学词、`custom_phrase.txt`、`user.yaml` 改动不提醒；云盘重下载使 mtime 变新掩盖过期；仅 touch custom 会误报。修复：纳入更多文件，优先内容哈希比对。

### M19. installation.yaml 解析容错缺口

- 位置：`ConfigMate/RimeSupport.swift:14-40`
- 行尾注释不剥离、缩进嵌套同名键被接受且后者覆盖、单引号 `''` 转义未处理。失败方向安全（不可用）但误报。修复：剥离注释、只认顶层键。

### M20. 还原 Rime 时 userdb 可能静默跳过

- 位置：`ConfigMate/RimeSupport.swift:85-88`
- 新机未配 sync_dir 时 restoreTarget 为 nil，词库不还原，仅出现在 skipped 列表易被忽略。修复：还原前检测并明确提示先配置同步目录。

### M21. 脱敏内容全量驻留内存；扫描性能

- 位置：`ConfigMate/Scanner.swift:198,203`、`ConfigMate/Redaction.swift:147-155`
- 每 ≤4MB 文件整读内存，命中脱敏内容保留到备份完成，内存与文件总量成正比；`Redaction.replace` 每行重编译正则（5 万行约 30 万次编译）；每次重扫全量哈希无 mtime/size 缓存、无进度无取消。修复：正则 static 缓存；只对凭据类文件保留内容；哈希缓存。

### M22. environment-report 泄露/健壮性

- 位置：`ConfigMate/EnvironmentReport.swift:61-90,106-111`
- `/etc/paths.d/*` 整文件无大小上限读入，条目是链接到大文件/敏感文件会一并进 zip；报告含机器名、HOME、USER。风险低但应加上限并跳过链接。

### M23. 规则库 macOS 路径遗漏（功能性）

- 位置：`ConfigMate/Catalog.swift:99-105`
- pnpm 实际 `~/Library/Preferences/pnpm/rc`、Poetry `~/Library/Application Support/pypoetry/`、pip 另有 `~/Library/Application Support/pip/pip.conf`，现规则只有 .config 版；Gradle 漏 `~/.gradle/init.d/` 镜像脚本；Docker 漏 `~/.docker/contexts/meta`；VS Code/Cursor 不收扩展清单与 profiles；tmux 漏 `~/.tmux/plugins`。与「装好工具立马能用」有差距。

## 低

### L1. 界面细节

- 「全选」忽略搜索过滤（`ContentView.swift:79-82`）。
- 备份目录从 UserDefaults 恢复后不验存在，目录被删/硬盘未挂载仍显示旧路径（`AppState.swift:32-34`）。
- `WindowGroup` 多窗口共享同一 AppState，alert 与勾选互相干扰（`ConfigMateApp.swift:26-28`，疑似需验证）。
- 大列表每类重算过滤、每行新建 DateFormatter、展开渲染全部文件行，数千文件时可能掉帧（`ContentView.swift:103-114,198,202-216,241-248`，疑似需验证）。
- 无障碍标签缺失：语言菜单与勾选框 VoiceOver 读不出用途（`ContentView.swift:64-68,157-164,282-288`）。
- L10n 自动模式只看首选语言：首选法语次选简中时显示英文，繁中用户被给简中（`L10n.swift:16-19`）。

### L2. 备份目标选在被备份目录内会自我包含

- 上一份 zip 被下一份打包，体积滚雪球。修复：目标落在选中项路径内时警告，或排除 `ConfigMate-*.zip`。

### L3. 文件名含换行时 zip 条目校验误判

- 位置：`ConfigMate/RestoreEngine.swift:28-32`。按行切分 `unzip -Z1` 输出，合法换行文件名被拆成两条，可能误拒或漏检。

### L4. itemHash 拼接歧义（理论性）

- 位置：`ConfigMate/Hashing.swift:26-31`。`path\tsha` 换行拼接，路径含制表符/换行可构造不同文件集同哈希，影响仅变更提示误判。

### L5. StateStore 并发

- 双开 app 时自定义项/哈希 last-writer-wins，一边增删被另一边覆盖。单机单开影响小。

### L6. 扫描-备份大小写冲突（疑似需验证）

- 大小写不敏感卷上同目录仅大小写不同的两个文件，staging 复制会冲突报错。

## 工程配置

### P1. Swift 语言模式停在 5.0

- `project.pbxproj` 四处 `SWIFT_VERSION = 5.0`，`Task.detached` 捕获非 Sendable 类型的并发问题在 Swift 6 模式会报错，现被掩盖。

### P2. 签名 ad-hoc、无 Hardened Runtime、无 Team

- 自构建自用无碍；产物经网络/U 盘到另一台 Mac 会被 Gatekeeper 拦截且无公证路径。README 已写「自己构建使用」，属已知取舍。

### P3. 通用架构无显式保证（疑似需验证）

- Debug 设 `ONLY_ACTIVE_ARCH = YES`，Release 未显式设 `ARCHS`；README 构建命令不带 ARCHS，产物双架构依赖 Xcode 默认。修复：Release 显式 `ARCHS = arm64 x86_64`。

### P4. 测试目标靠宿主 app 运行

- `TEST_HOST/BUNDLE_LOADER` 指向 ConfigMate.app，跑测试启动 app 本体；`ENABLE_TESTABILITY` 只在 Debug，Scheme 切 Release 跑测试 `@testable import` 失败。修复：拆逻辑 framework，或注明测试只跑 Debug。

### P5. 工程无效设置

- knownRegions 含 Base 但无 Base.lproj；`SWIFT_EMIT_LOC_STRINGS = YES` 但无 String Catalog。

### P6. .gitignore 缺测试产物

- 无 `*.xcresult`、`*.xccheckout`、`.xcode.env.local`，跑测试/覆盖率后易误提交。

## 测试盲区与假测试

### T1. AppState 与 UI 零测试

- 忙碌守卫、勾选重置（H12）、语言持久化、备份/还原成功失败分支全无覆盖。

### T2. 双语只测了一个键

- `ConfigMateTests.swift:393-398` 只断言 `tab.backup`；无「所有键双语齐全」一致性测试，缺键原样返回键名不会被发现；`auto` 模式未测。

### T3. 「旧版备份包仍可还原」只测解码

- `ConfigMateTests.swift:206-222` 只验 manifest decode，未做旧包实际还原；未断言 `redactedFiles == []`，另一用例注释声称已覆盖实际断言缺失，属半假测试。

### T4. 脱敏宣称远超测试覆盖

- README 列 yarn/bun/gradle/composer/bundler/Authorization 等形态，单测只覆盖 .npmrc、Docker、settings.xml、pip URL 四种。

### T5. 无失败路径测试

- 备份目录不可写、还原中途失败、全部跳过、重复 id/未来 formatVersion、哈希保存失败、哈希不符、zip 炸弹、符号链接各形态、FIFO 均无用例。

## README 与代码不一致

### D1. 脱敏表述自相矛盾

- README:15 说「含 token/secret 的文件完全不进入扫描列表」，README:23 说 .npmrc 等脱敏后进入列表；实际是后者。

### D2. 安全模型表述过满

- README:65「只在用户选定的目录写 zip」不实：还写 Application Support（状态、PreRestore）与临时目录（staging、还原解压且不清理，见 H11）；「还原只写家目录内」未提解压临时目录。

### D3. 「一键还原」与实际不符

- README:5 宣称一键还原，实际选 zip→勾选→确认三步，Rime 还需手动重新部署+同步。

### D4. 构建命令不保证通用包

- 见 P3。

## 核实过没问题的

- 命令注入：zip/unzip/launchctl 均参数数组调用、无 shell，条目名不进命令行。
- 词法路径穿越：manifest 与 zip 条目的 `..`/绝对路径/`~` 校验本身完整，问题只在符号链接层（H1/H2）。
- 哈希口径：脱敏文件扫描哈希、manifest、变更检测三处一致按脱敏后内容算，token 轮换不误报——前提是脱敏没漏（F1/H10）。
- 环境报告 launchctl 只取白名单变量名，无凭据泄漏面。
- 文案键无缺失；备份/扫描重复点击被 `isBusy` 挡住；扫描/备份/还原在 `Task.detached` 不堵主线程。

---

# 二次审查新增问题

## 高

### N1. 合法 JSON 提前返回，绕过通用脱敏

- 位置：`Redaction.swift:33-35,166-199`。
- 合法 JSON 经结构化处理后直接 return，不再执行 URL、Authorization 等通用规则；VS Code `http.proxy` 的 `user:password@` 可明文入包，即使同文件另有 token 被脱敏也一样。
- 修复：结构化处理后仍执行通用规则，或将通用规则纳入 JSON 字符串递归；添加代理凭据测试。

### N2. Yarn `npmAuthIdent` 不脱敏

- 位置：`Catalog.swift:96-100`、`Redaction.swift:50-54,105-117`。
- `.yarnrc.yml` 的 registry 用户名/密码字段 `npmAuthIdent` 不在任何敏感键规则中。
- 修复：覆盖 `authident` 及 quoted/unquoted 形态，添加 Yarn 测试。

### N3. `$`、`%`、`{{` 开头的真实密码被当成引用

- 位置：`Redaction.swift:139-144,175-179`。
- JSON 无 shell 展开语义，`{"password":"$3cret"}` 仍会原样保留。
- 修复：按格式识别完整引用，JSON 字面值 fail closed。

### N4. UTF-8 BOM 使首行 token 绕过

- 位置：`Redaction.swift:25-45,117-125`。
- BOM 保留为 U+FEFF，导致首行未加引号的 `.npmrc` token 不匹配行首规则。
- 修复：解码后处理 BOM，添加首行凭据测试。

### N5. Info-ZIP 环境变量可注入选项或外部命令

- 位置：`ProcessRunner.swift:8-18`。
- 子进程继承 `ZIPOPT`/`ZIP`/`UNZIPOPT`/`UNZIP`/`ZIPINFOOPT`/`ZIPINFO`；可改变备份/解包行为，Info-ZIP `-T/-TT` 还可指定测试命令。前提是本地启动环境被污染，不是恶意 zip 直接利用。
- 修复：为所有外部进程设置最小环境并增加污染环境测试。

## 中

### N6. 白名单先于敏感父目录判断

- `PathSafety.swift:26-40`：`~/.ssh/.npmrc`、`~/.aws/.npmrc`、`~/.ssh/.docker/config.json` 可绕过敏感目录拒绝。敏感祖先判断应优先，白名单限精确路径。

### N7. 路径首尾空白被裁剪，可能覆盖错误文件

- `PathSafety.swift:76-104`、`BackupEngine.swift:48-64`、`RestoreEngine.swift:97-139`：合法的 `settings ` 被静默写成 `settings`。路径校验不得有损修改文件名。

### N8. manifest 文件项可为目录并递归还原

- `RestoreEngine.swift:96-104,123-140`：`fileExists` 接受目录，`copyItem` 会复制 manifest 未列出的整棵树。必须验证普通文件并精确对账解压内容。

### N9. manifest size 求和溢出崩溃

- `Models.swift:70-75,91`、`ContentView.swift:294`：两个极大 Int64 即可在 UI reduce 中 trap。需校验非负、实际上限、真实大小及安全求和。

### N10. 最终 zip 权限未限制

- `BackupEngine.swift:87-100`：本机 umask 022 最小实测生成 0644；共享目录下可被其他本地用户读取。临时包和最终包显式 0600。

### N11. 版本探测转发完整环境

- `EnvironmentReport.swift:141-143,156-168,193-198`：`NODE_OPTIONS`、Java agent 选项及凭据变量全部传给外部工具。改为环境白名单。

### N12. 带引号的动态引用被误脱敏

- `Redaction.swift:105-113`：`export GITHUB_TOKEN="$GITHUB_TOKEN"` 被 inline 正则直接替换，还原后破坏动态取密。所有路径统一按语法判断引用。

### N13. JSON 脱敏折叠重复键

- `Redaction.swift:167-199`：任一秘密触发整体重建后，非敏感重复键只保留一个。优先文本范围替换；无法保留语义时明确拒绝。

### N14. Rime installation.yaml 不支持 CRLF

- `RimeSupport.swift:17-39`：字段残留 `\r`，带引号值无法去引号，最终定位错误快照。统一处理 CRLF/BOM。

### N15. 忽略 XDG_CONFIG_HOME / ZDOTDIR

- `Catalog.swift:31-67`、`Scanner.swift:40-44`：自定义配置根目录下 fish/zsh 等整项漏备。支持受信任根目录并处理家目录边界。

### N16. SelfTest 路径安全断言假阳性

- `SelfTest.swift:186-201`：主动抛出的失败被自己的 catch 捕获并打印 ok；首个 Rime 项还未走其声称测试的标准路径校验。封装正确 expect-throws 并分开测试 Rime/standard。

### N17. 完整自检与 Release 产物不在发布门禁

- `.github/workflows/ci.yml`、`release.yml`：只跑 Debug XCTest，不运行 self-test 或最终 app 冒烟。纳入 CI，最终 Release 做冒烟与签名/公证检查。

### N18. 新 zip 检查失败后旧会话仍可执行

- `AppState.swift:112-138`：A 成功后选择损坏 B，失败仍保留 A 的可执行会话。选择开始即失效并清理旧会话，失败不可继续还原。

## 低 / 工程

### N19. 版本探测不检查退出状态

- `EnvironmentReport.swift:165-214`：错误文本可当版本并阻止后续候选。仅接受正常退出 0。

### N20. tag 检查未验证最终 Release 版本

- `release.yml:22-31`：`grep -m1` 只读首个配置。构建后读取最终 Info.plist 比对 tag。

### N21. 已存在 Release 只替换资产

- `release.yml:74-103`：说明不更新、草稿不发布，API 查询失败也混入不存在分支。显式处理各状态。

### N22. 新发布产物未忽略

- `.gitignore`：补 `*.dmg`、`checksums.txt`、`release-notes.md` 等。

### N23. 目录-only 还原显示 0 文件

- `AppState.swift:153-169`：结果忽略 restoredDirectoryCount。展示目录数并区分合法目录-only 与真正无操作。

## 待实机验证的窗口竞态及决策

### W1. 多窗口可能确认 A 却还原 B

- 位置：`ConfigMateApp.swift`、`ContentView.swift:38-40`、`AppState.swift:127-150`。
- 多窗口共享 AppState，但 confirmationDialog 属各窗口，执行读取可变化的全局 restoreSession。
- 决策：采用**单实例 + 单窗口**，禁止第二进程及 WindowGroup 多窗口；同时让确认/执行绑定会话标识，形成双层防护。

## 二次审查对原条目的校准

1. **H4 提升为致命**：快照链接可与 F2 一样泄漏 SSH 私钥；installation_id 还必须拒绝 `.`/`..`，相对 sync_dir 的 `..` 也需边界校验。
2. **P2 提升为高严重度发布阻断**：现已公开 DMG 下载，不能再用“自构建取舍”解释；公开分发采用 Developer ID、Hardened Runtime、公证及 staple，不再指导递归删除 quarantine。
3. **P3/D4 部分已解决**：release workflow 已显式双架构并 lipo 检查；工程和手工构建命令仍需补齐。
4. **M1 补充**：还原失败分支不重扫，会继续使用旧 ScannedItem/redactedContent；成功与失败均使快照失效。
5. **H6/M20**：目录-only 是合法成功；当前 UI 只有 skipped 数量，没有文件列表，需展示路径和原因。
6. **H8**：退出与关窗口分别验证；需同时阻止忙碌退出和忙碌关窗后继续隐写。
7. **词法校验表述**：`validateZipEntry("/")` 当前会接受；未证明可穿越，但“绝对路径校验完整”表述应修正。

## 二次验证记录

- 二次审查后、修复前运行 23 个 XCTest，全部通过；证明的是现有测试有效执行，不代表上述路径被覆盖。
- 新增问题修复时必须补相应回归测试，不能用原测试全绿替代验证。

## 三轮复核补充修复与最终验证（2026-12-31）

在一、二次审查对应改动（未提交工作区）基础上，复核并修复了以下遗漏：

- `ConfigMateApp.swift`：单实例锁改用 `fcntl(F_SETLK)`（原 `Darwin.flock` 与 `flock` 类型同名导致编译失败）；测试宿主识别补充 `NSClassFromString("XCTestCase")`；`MainWindowDelegateProxy.originalDelegate` 标注 `nonisolated(unsafe)` 消除 Swift 6 隔离告警。
- `EnvironmentReport.swift`：修复 P0 运行时崩溃——对未写入字节的空 `Data()` 调用 `reserveCapacity` 后再执行 `output + errorOutput`，在当前 macOS Foundation 触发 `__DataStorage.replaceBytes` 断言（SIGILL，`--self-test` 在 `launchctl getenv` 空输出时必现）；移除 `runVersionTool` 与 `paths.d` 读取处的 `reserveCapacity`。新增 `testEnvironmentReportQueriesLaunchctlWithoutCrashing`。
- `PathSafety.swift`：`.npmrc` 与 Docker 白名单路径逐一检查所有祖先目录（跳过预期的 `.docker` 本身），修复 `.docker/contexts/meta` 内部嵌套 `.ssh` 等敏感目录绕过。
- `Redaction.swift`：收紧 `shellReference` 花括号语法（`${VAR:-明文默认值}` 不再视为纯动态引用而泄露默认值）；JSON 字符串按解码后内容执行通用凭据脱敏（覆盖 `https:\/\/user:pass@` 等合法转义）且保持范围替换不折叠重复键。
- `BackupEngine.swift`：备份重读脱敏返回 `failureReason` 时中止该文件而非忽略失败原样写出。
- `RestoreEngine.swift`：`inspect` 支持 `shouldCancel` 取消并在失败后清理临时解压目录；目录权限实际设置成功后才累加已还原目录数（仅新建目录按 0755 默认设置，不重复计入已存在目录）。
- `AppState.swift`：还原文件选择入口透传取消标志；自定义项重叠检查纳入当前 home 的 Catalog 路径与 Rime 快照路径（适配 N15 环境根目录）。
- `ConfigMateTests.swift`：旧版 V1 归档还原测试补齐模拟 `home` 目录创建（对齐还原根目录必须已存在的校验），新增 Docker 内层敏感目录、`${VAR:-secret}`、JSON 转义代理凭据、备份脱敏失败不落盘等回归用例。

验证结果：
- Debug `build-for-testing` 与 Release（`arm64 x86_64` 通用包、Hardened Runtime）构建均通过，Release 0 编译警告。
- 本机 `xcodebuild test` 的 GUI 测试宿主启动失败（LaunchServices 启动的应用未收到 XCTest 注入参数/环境，280 秒后因未建立连接被 SIGTERM 终止，属本机 `testmanagerd` 启动链路问题）。改用 `xctest` CLI 直接加载构建产物的测试包：51 个用例全部通过（0 失败，约 5 秒）。
- Debug 产物 `--self-test` 运行通过（`SELF-TEST PASS`，退出码 0，修复前在 backup 阶段 SIGILL 崩溃退出码 132）。
- 未在本机验证：GitHub Actions 的 `xcodebuild test` 与 Developer ID 签名/公证流程（依赖 CI 环境与 Apple 开发者凭据）。
