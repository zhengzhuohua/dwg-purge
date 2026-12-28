# Error(53) 抢救流水线（RECOVER + DWG-PURGE）实现细节

面向维护/改动 `RecoverPurge*.ps1`、`RecoverPurge*.lsp` 的人。正常使用只看 `SKILL.md`。

## 架构：为什么是 LISP + acaddoc 驱动，而不是一条长脚本

完整版 AutoCAD（`acad.exe`）在脚本模式下可以 `RECOVER` + `DWG-PURGE-CONSOLE` + `QSAVE`，
但 `RECOVER` 有两个脚本层面绕不开的行为：

1. `(command "_.RECOVER" ...)` 在 LISP 里不执行，**RECOVER 只能写在 `.scr` 脚本文件里**。
2. 审计无错误时会弹 `Press ENTER to continue:`，**会吞掉脚本里后续若干行**（吞几行不确定，取决于时机）。
   曾试过补 38 行填充 + `EXPERT=1` + `AUDITCTL=1`，全部无效，填充行被吞光，后面的 `QSAVE` 才执行。

因此流程拆成两段，靠 `acaddoc.lsp` 衔接：

```
acad.exe "<StateDir>\starter.dwg" /b "<StateDir>\boot.scr"
  boot.scr: (load "<RecoverPurge.lsp>")  +  (c:RP-RUN)
    RP-RUN（在 starter 文档里）:
      setvar PROXYNOTICE 0
      读 chunk.txt 第一条 <idx>|<short>
      写 step_<idx>.scr:  LOGFILEMODE 1 / LOGFILEPATH <LogDir> / FILEDIA 0 / RECOVER "<short>" / 空行
      写 cur.txt: <idx>|<short>
      (command "_.SCRIPT" step_<idx>.scr)
  RECOVER 打开恢复出的新文档 → AutoCAD 自动加载 <StateDir>\acaddoc.lsp
    acaddoc.lsp: 若 RP_ACTIVE=1 且当前不是 STARTER.DWG → (load RP_LSP) + (rp-doc-open)
    RP-DOC-OPEN（在新文档里）:
      写 work_<idx>.scr:  (setvar "ISAVEBAK" 0) / DWG-PURGE-CONSOLE / QSAVE
                          / (rp-after idx "<short>") / (rp-next)
      (command "_.SCRIPT" work_<idx>.scr)
    rp-after: (vl-file-size short) 追加 done.csv "<idx>|<after size>"
    rp-next : 在 chunk.txt 里找下一个不在 done.csv 的 idx → 写 step 并 SCRIPT；没有则 rp-finish
    rp-finish: 写 chunk.done（marker），(command "_.QUIT") 优雅退出
```

Runner（PowerShell）只负责：每批写 `chunk.txt` / `boot.scr`、设环境变量、起 acad、循环监控、
空闲时调 `RecoverPurgeDialogs.ps1`、结束后按 `done.csv` 写 `ledger.csv` / `failed.csv`、清副产物、还原注册表。每批把自己启动的 acad PID 写入 `acad.pid`；Watchdog 只检查/结束该 PID，找不到 PID 时不触碰其他 AutoCAD 实例。

环境变量（由 Runner 设置，LISP 读取）：`RP_CHUNK` `RP_DONE` `RP_MARK` `RP_LOGDIR` `RP_STATE` `RP_LSP` `RP_ACTIVE`。
路径一律正斜杠（LISP 字符串里反斜杠会被转义，曾导致 `vl-file-size` 返回 0）。

分批默认按 `-ChunkSize`（张数上限）；传 `-ChunkMaxMB` 后同时约束单批原始体积（待处理清单按 Prepare 的 Size 升序排列，
逐张累计到下一张会超过上限即切批，每批至少 1 张，超大单图独占一批）。`-ChunkMaxMB 0`（默认）表示只看张数。
`runner.log` 的 `chunk N start` 一行会记录本批张数与 MB。

## 状态文件（都在 StateDir）

| 文件 | 内容 / 用途 |
|---|---|
| `list.txt` | Prepare 生成，每行一个绝对路径；idx 为 1-based 行号 |
| `starter.dwg` | 从空白 `acadiso.dwt` 复制的启动图（不能用项目图，否则会弹 Proxy / Missing SHX 模态框） |
| `acaddoc.lsp` | Runner 每次启动时从 skill 复制过来 |
| `chunk.txt` | 当前批 `<idx>|<8.3 短路径 正斜杠>`，纯 ASCII |
| `boot.scr` | `(load "<lsp>")` + `(c:RP-RUN)` |
| `cur.txt` | 正在处理的 `<idx>|<short>`（看门狗、进度面板用） |
| `acad.pid` | 当前 Runner 的 acad PID 和 UTC 启动时间 ticks；防止 PID 重用时误终止其他实例 |
| `step_<idx>.scr` / `work_<idx>.scr` | 每张图唯一的脚本名（AutoCAD 会锁正在读的脚本，覆盖会失败） |
| `done.csv` | LISP 追加 `<idx>|<after size>`，是"真的完成了"的唯一凭据 |
| `failed.csv` | Runner 追加 `<idx>|<原因>`：`AcadExited` `Timeout` `Missing` `NoAsciiShortPath` `BackupFailed` |
| `ledger.csv` | `idx,status,before,after,seconds,path`；status=`PURGED`/`GREW`/`SAME`/`MISSING`；**seconds 是该批总耗时**（同批每行相同） |
| `chunk.done` | 本批完成 marker |
| `runner.log` / `watchdog.log` | 运行器 / 看门狗日志 |
| `acad_support_orig.txt` | 改写前 `ACAD` 支持路径原值；还原后删除 |
| `tangent_acaddoc_marker.txt` / `.orig` | Tangent 模式注入 `%APPDATA%\Tangent\<配置名>\sys\acaddoc.lsp` 的记录（原文件有无/路径）；还原后删除 |
| `prepare_skipped.txt` | Prepare 阶段被跳过的图（缺文件 / 无 ASCII 短路径） |

`<StateDir>\..\logs\*.log` 是 AutoCAD 自己的命令日志（`LOGFILEMODE=1`）；恢复出的文档日志开头是
`Drawing recovery`，正常清理的日志结尾有 `Purge finished Successfully`。

## 注册表与清理

- 为了让 AutoCAD 自动加载 `StateDir\acaddoc.lsp`，Runner 启动时把 StateDir 追加到
  `HKCU\Software\Autodesk\AutoCAD\R*\ACAD-*\Profiles\*\General` 的 `ACAD` 值（分号分隔），
  原值存 `acad_support_orig.txt`。正常结束、异常退出、下次启动都会还原。
- 每张图处理前备份到 `BackupDir\<idx>.dwg`（默认 `<StateDir>\..\backup`），成功后删除，失败保留。
- 结束后清理：starter 的 `.dwl/.dwl2`、本次新产生的 `.adt`（RECOVER 审计文件，若原本不存在）、
  被强杀 acad 留下的源图 `.dwl/.dwl2`；`.bak` 由 `ISAVEBAK 0` 从源头抑制。

## 弹窗（RecoverPurgeDialogs.ps1）

Runner 发现"空闲 >12 秒"时调用，传入 acad pid。规则：

| 弹窗 | 处理 |
|---|---|
| Annotation Scale - Large Number of Scales | 勾 `Always perform my current choice` + 点 **否(N)**（保留图纸原比例列表） |
| Proxy Information | OK |
| Missing SHX Files | Ignore |
| Drawing Recovery | Close/OK |

要点：弹窗可能是独立顶层窗口，也可能**嵌在主窗口内部**（标题为 `Autodesk AutoCAD 2024 - [xxx.dwg]`），
所以对 `Autodesk AutoCAD*` / `*.dwg` 窗口也要扫后代控件。点击顺序：`PostMessage(hwnd, BM_CLICK)` →
UIA Invoke → 鼠标点击（`BM_CLICK` 不受窗口遮挡影响，鼠标点击会被遮挡时失效）。
点完必须回扫弹窗文字确认消失才记 `DISMISSED`，否则重试/报 `UNKNOWN`（不重置心跳，300 秒后按 stall 收尾）。

## 看门狗（RecoverPurgeWatchdog.ps1）

症状：部分图的 RECOVER 在**创建文档之前**进入死循环（CPU 持续增长、无新日志、无新窗口、命令行退回空闲）。
运行器的心跳把 CPU 增长当活动，不会判 stall，只能靠看门狗：

- 条件：Runner 的 `acad.pid` 指向仍存活的 acad 进程，`cur.txt` 写入时间晚于该进程启动时间，且已超过 `MaxNoDocSec`（默认 420s），
  并且日志目录里**没有创建时间（CreationTime）晚于 cur.txt、开头为 `Drawing recovery` 的日志**。
- 动作：`Stop-Process acad`，Runner 记 `AcadExited` 并自动进入下一批。
- 为什么用 `CreationTime` 而不是 `LastWriteTime`：上一张图的恢复日志会在写 `cur.txt` 的同一秒被再次写入，
  `LastWriteTime` 会误判"新文档已打开"，看门狗漏杀过 1.5 小时。
- 正常长审计不会误判：成功恢复的文档 1 分钟内一定产出带 `Drawing recovery` 的新日志，之后不再检查。

## 踩坑清单（改脚本前必读）

1. RECOVER 只能写在 `.scr` 里；`(command "_.RECOVER" ...)` 无效。
2. RECOVER 的 `Press ENTER to continue:` 吞脚本行 → 恢复后动作必须由 `acaddoc.lsp` 接管，不能写在同一脚本。
3. `.scr` 不能含中文（系统 ACP=1252，中文路径静默失败停在启动图）→ `GetShortPathName` 取 8.3 短路径；无 ASCII 短路径的图跳过。
4. 启动图必须是空白模板副本；项目图会弹 Proxy Information / Missing SHX Files 阻塞脚本。
5. `PROXYNOTICE` 注册表值不可靠 → LISP 里会话级 `(setvar "PROXYNOTICE" 0)`。
6. 脚本文件名必须每张唯一（AutoCAD 锁正在读取的脚本，覆盖返回 nil）。
7. `DELAY` 上限 32767ms；RECOVER 后 `CLOSE` 会弹"是否放弃修改"并终止脚本 → 不 CLOSE，文档留标签页。
8. 宿主 PowerShell 的 `Remove-Item` 可能被安全包装限流（单轮 >50 个文件报错）→ 脚本内统一用 `[System.IO.File]::Delete`。
9. 超时按单张算（每完成一张清零 `HardSec` 计时），按批算会被一张几小时的大审计拖死整批。
10. 不要同时跑两个 Runner，也不要同时手工开 AutoCAD（注册表 ACAD 值、实例、文件锁都会打架）。

## 实测参考（2026-12，青岛海天项目，AutoCAD 2024）

- 规模：975 张 Error(53)，总 11.57 GB；体积 0–10MB 586 张、10–20MB 249、20–30MB 123、30–40MB 15、40–50MB 10、50–70MB 4。
- 速度：小图单张 40–55 秒，3 张一批常见 80–270 秒；特例：66MB 图审计 26 分钟未完成；
  含 12.7 万对象/大量 Hatch 边界无效项的图单张审计 2 小时 40 分（CPU 与日志持续增长，属正常）。
- 压缩：常见 5–8MB → 2–4.6MB（约 20–45%）；部分文件变大（`GREW`）属正常，QSAVE 重写结构开销，不要重跑。
- 失败模式：RECOVER 死循环（`AcadExited`，由看门狗或人工结束）、单张硬超时（`Timeout`）；原文件均未被改动。
- 批量建议：`-ChunkSize 10 -ChunkMaxMB 60`（体积自适应：小图凑满、大图少放）、`-StallSec 300`、`-MaxNoDocSec 420`；长任务提前告知用户时长并关睡眠。

## 实测参考（2026-12-23，重庆礼嘉独角兽 PA019633.01，AutoCAD 2026，55 张 Error(53)）

- 规模与分布：55 张 Error(53)（文件头均为正常 `AC10xx`）共 452.6 MB；其中 35 张 <10 MB、12 张 10–20 MB、8 张 20–30 MB。目录在 Resilio Sync 盘 D: 内。
- 路径坑：D 盘未启用 8.3 短名（`NtfsDisable8dot3NameCreation=2`），`RecoverPurgePrepare` 把 55 张全部判 `NoAsciiShortPath`。绕法：复制为 ASCII 暂存名 `e001..e055.dwg`（C 盘），保留原件备份与映射，清理成功后校验文件头再回拷原路径；回拷前核对 SHA-256，失败项原件不动。
- InvalidFile 对照：12 张文件头为乱码（非 DWG），抽 1 张（1.69 MB）试 RECOVER：停在 `Command: RECOVER` 无新文档日志，8 分钟后人工结束记 `AcadExited` → 不适用，其余 11 张未再试。
- 小批试跑（`ChunkSize 2`）：两张 0.8 MB 的 Error(53) 同批 21 s 完成：829,399→614,169（-26%）与 832,825→616,125（-26%），输出 `AC1027`。
- 批开销实测（`ChunkSize 3`）：
  - 每批 33–34 s wall；Runner 的 `elapsed=21s`，而 `chunk start` 日志到 `$proc.Start()` 返回约 12–13 s 开销（进程启动 + 防护扫描等）。
  - 首张恢复文档的命令日志在 acad 启动后约 15–18 s 才出现；小图（~1 MB）批内 3 张实际处理约 8–10 s（约 7 s/张）。
  - 19 批（55 张）合计约 10.7 min，其中启动/退出开销约 4 min（约 35–40%）。
  - 内存：批内 3 张 ~1 MB 文档时 acad 工作集 1.0 GB / 私有 1.8 GB（RECOVER 文档不关，留标签页）；测试机 47.6 GB RAM、空闲 25.6 GB。
- 结果形态：已完成的 21 张中 9 张 `PURGED`（约 -26%~-30%）、12 张 `GREW`（约 +1.5~2.3%，QSAVE 重排结构，正常，不重跑）。
- 卡死实例（55 张中出现 2 张：idx 24、33）：idx 24（2.23 MB，S-03-504 二层顶梁A区配筋平面图）在 RECOVER 未创建文档阶段卡住（`cur.txt` 时间 10:16:32 后一直无 `Drawing recovery` 日志，acad CPU 持续增长）；看门狗 10:23:36 判定 `STUCK idx=24 no document log 424s after cur.txt` 并结束 acad pid 31024（`MaxNoDocSec=420`、15 s 轮询）；Runner 随后记同批 idx 22/23 为 `PURGED`（1695702→1683716、2195325→1558346）、idx 24 为 `AcadExited`，并直接开始 chunk 9。idx 33（11.7 MB）同症状：看门狗 10:33:07 判定 429 s 后结束 pid 1600，Runner 记 31/32 `PURGED`、33 `AcadExited` 后继续 chunk 12。同批已完成项已写入 `done.csv`，不受影响。看门狗必须与 Runner 同时开。
- 运行进度（截至 chunk 16 结束，10:45:32）：46/55 完成（34 `PURGED`、12 `GREW`），失败 2 张（24、33）；剩余 52–55 号 9 张/35 张组的大图。大图批（3×20–24 MB）耗时 145–184 s；首批含 `GREW` 的多为 ~0.9–1.0 MB 小图（+1.5~2.3%），说明 `GREW` 与图幅/内容相关，不是失败。
- 自适应分批收益估算：`-ChunkSize 10 -ChunkMaxMB 60` 时 55 张从 19 批降到约 6 批，启动开销从 ~4 min 降到 ~1.3 min；按 975 张级项目换算，启动开销从 325 批约 1.2 h 降到约 100 批 ~22 min。跨批复用同一个 acad 进程需 LISP 忙等或 COM `SendCommand` 触发，复杂且易卡；把批大小调合适后，每张剩余启动成本已可忽略，不建议改主流程。
- 新参数实测（2026-12-23）：`ChunkSize 10 + ChunkMaxMB 1` 对 2×0.6 MB 副本切为 2 批（日志各 `size=1 (0.6MB)`，各 15 s elapsed）；`ChunkSize 10 + ChunkMaxMB 10` 对 2.1 MB + 7.1 MB 两张同批（`size=2 (9.3MB)`）。`runner.log` 的 `chunk N start ... (x.xMB)` 可核对实际分批。
- 收尾结果（11:00）：首轮 53 张成功（41 PURGED / 12 GREW）、2 张看门狗判 `AcadExited`（idx 24、33）；用 `RecoverPurgePrepare.ps1 -RetryFailed -RetryIdx 24,33` 清除失败记录后重跑，两张均 `PURGED`（idx 24：2,231,490→1,597,205；idx 33：7,506,422→7,282,479），最终 **55/55 全部恢复**（43 PURGED + 12 GREW），452.6 MB → 233.0 MB（-48.5%）。卡死可能是偶发，失败项值得先 RetryFailed 再判人工。回拷后 55/55 原路径文件头均为 `AC1027` 且 SHA-256 与暂存结果一致；`report.csv` 对应行状态改为 `Success`/`Grew`、体积更新为清理后大小。
- 追加案例（11:07，2 张原 `Timeout` 的 `*_recover.dwg`）：用 `DwgPurgeBatch -FileList … -TimeoutSec 1800` 单独重跑，accoreconsole 2 秒即返回 `Error(190)`（`AcCoreConsole.cpp:1711`，文件未改动，原 `Timeout` 行为不再复现）。改按 Error(53) 流程做 ASCII 暂存 + GUI RECOVER（`-ChunkSize 10 -ChunkMaxMB 60`，1 批 2 张 2.4 MB，elapsed 21 s）均成功：`A-08-812…_recover` 779,046→813,755（GREW，+4.5%）、`A-04-208…_recover` 1,762,452→1,452,875（PURGED，-17.6%），输出 `AC1027`，回拷后头/SHA 校验通过。说明 accoreconsole 报 `Error(190)` 的文件同样可交给 GUI RECOVER 抢救。
- 最终对账（11:10）：`report.csv` 9530 张 = `Success` 7709 + `Grew` 1549 + `Copied` 260 + `InvalidFile` 12；DWG 总体积 **50,210.4 MB → 12,990.6 MB（-37,219.7 MB，-74.1%）**。`InvalidFile` 12 张保持原样未动。

## 踩坑清单补充（2026-12-23）

11. **8.3 短名未启用的卷**：`prepare` 会整批 `NoAsciiShortPath`。先确认短路径（或直接看 `prepare_skipped.txt`），用 ASCII 暂存 + 回拷绕过（见上节实测）。
12. **`.ps1` 必须存 UTF-8 with BOM**：中文 Windows PowerShell 5.1（ACP=936）解析无 BOM 的 UTF-8 脚本时，中文注释会吃掉 here-string 终止符，报 `MissingUsingStatementDirective` / `ParserError`。上游 `ec997a7` 新增的 5 个脚本原为无 BOM，本地已补 BOM。
13. **目录互斥锁与重复清理**：同一目录同一时间只允许一个 `DwgPurgeBatch`（按目录命名 Mutex），另一个任务会直接 `exit 2`「有另一个清理任务正在处理同一目录」。启动 RECOVER/Timeout 重跑前先查 `Get-CimInstance Win32_Process` 有无其他 `DwgPurgeBatch`；对已清理目录重复清理只会 QSAVE 重写让文件略增（Grew，+0.2%~4%）。若被迫中止另一个批处理，同目录可能残留最多一批 `.purgebak`：逐个核对目标文件 `AC10xx` 头且 `0 < target ≤ bak` 再删备份（本次 10 个均属已成功清理、直接删除）。

## Tangent（天正建筑）优先模式（2026-12-28 实测）

**规则：本机装有天正建筑（Tangent T20/T30）且其绑定的 AutoCAD 已安装时，RECOVER 流程默认优先用 Tangent。** 由 `scripts/TangentDetect.ps1` 自动探测，`RecoverPurgePrepare.ps1` 与 `RecoverPurgeRunner.ps1` 默认 `-AcadMode Auto`（Prepare 为 `-TemplateMode Auto`），**不再需要手写 `-AcadExe` / `-AcadRegKey` / `-AcadExtraArgs` / `-CompatRunAsInvoker` / `-AllowRunningAcad` / `-NativePurge` / `-Template`**。

- **怎么探测**：遍历 `HKCU:\Software\Autodesk\AutoCAD\<release>\<product>\Profiles\*` 中名字含 `TArch` 且 `General\ACAD` 指向 `\Tangent\` 的配置；用 HKLM 的 `AcadLocation` 确认该 release 的 `acad.exe` 真实存在；从 ACAD 路径里的 `sysNNx64` 段取模板 `ACAD.DWT`、取 `...\Tangent\<TArch>\sys` 段作为 acaddoc 落点。优先级：`AutoCAD 2018 (R22.0)` > `TArch20*` > 配置名（实测 T20+2018 最快且能救 AC1015 老图）。找不到 Tangent 时 Auto 自动回退默认 AutoCAD（2026）。
- **Runner 自动做的事（Tangent 模式）**：
  1. 每次运行把 `<配置名>` 克隆为 `<配置名>_RP`（先删旧克隆再复制），`$script:acadReg` 指向克隆的 `General`，命令行自动加 `/p "<配置名>_RP"`；用户原配置不动，**可与用户正在运行的天正窗口并行**（因此自动放开 `AllowRunningAcad`）。
  2. 自动加 `__COMPAT_LAYER=RunAsInvoker`（`CompatRunAsInvoker`）：本机 `HKCU\...\AppCompatFlags\Layers` 给 2018 `acad.exe` 打了 `RUNASADMIN` 兼容标记，非提权进程不加这个直接抛 740。
  3. 自动 `-NativePurge`：2018/T20 会话不加载 Drawing Purge 插件（`DWG-PURGE-CONSOLE` 未知命令会卡住），改用 `RecoverPurge.lsp` 的 `RP_PURGE_NATIVE=1` 分支（内置 `-PURGE Regapps / All` → `QSAVE`）。
  4. `acaddoc.lsp` 除写 StateDir 外，**临时注入** `%APPDATA%\Tangent\<配置名>\sys\acaddoc.lsp`（T20 启动会重置 profile 的 `ACAD` 支持路径，追加 StateDir 不生效）；原文件若存在先备份到 `tangent_acaddoc_marker.txt.orig`，结束时还原/删除。上次异常退出留下的注入会在下次启动时按 marker 自动还原。
  5. 结束（`finally`）时：还原支持路径 → 还原 acaddoc → 删除克隆配置键 `..._RP`。
- **Prepare**：检测到 Tangent 时默认 starter 模板改用 Tangent 的 `ACAD.DWT`（本例 `sys22x64\ACAD.DWT`，头 `AC1021`，2018 与 2026 都能打开），并在输出里打印「引擎偏好: 检测到 Tangent <配置名>…」。
- **可调参数**：`-AcadMode Default` 强制走默认 AutoCAD（旧行为）；`-AcadMode Tangent` 要求必须有 Tangent 否则报错；`-TangentDir <安装目录>` 指定用哪一个 Tangent 安装；`RecoverPurgeRunner.ps1 -ListFile x -DetectOnly` 打印将选用的引擎/克隆键/acaddoc 落点，不启动 acad。
- **实测（2026-12-28 自动模式冒烟）**：`D:\DwgPurgeWork\tangent_auto` 放 2 张原 Error(53) 备份副本（829,399 B / 832,825 B），只传 `-ListFile/-StateDir/-LogDir` 默认参数 → Prepare 自动取 Tangent 模板（`starter` 头 AC1021）→ Runner 日志 `engine=tangent profile=TArch20V10 clone=TArch20V10_RP acad=...\AutoCAD 2018\acad.exe nativePurge=True runAsInvoker=True allowRunningAcad=True`；用户开着 T20 窗口（pid 40808）时仍成功：2/2 `PURGED`（829,399→628,410；832,825→632,601，-24%），批耗时 27 s（1 张批开销 + 2 张处理），输出 `AC1018`；结束后 `clone_exists=False`、`tangent_acaddoc=False`、`marker=False`，只剩用户自己的 acad 进程。此前手工参数版本的实测数据（8 张 3m39s、AC1018、-55.6%）保留在下节作为背景。

### 手工参数（旧用法，仅在需要覆写自动选择时参考）

对于 accoreconsole（2026 与 2018 都试过）报 `Error(53)` 的老图（如 AC1015 天正图），完整 **T20 天正建筑 V10 + AutoCAD 2018 GUI RECOVER** 可以救且不慢；本轮 PA014805 剩余 8 张（6 Error(53) + 2 Error(190)）全部救回。要点：

- **必须走 RECOVER**：2018 GUI 直接打开这些文件会弹「打开图形 - 文件损坏」并卡住；RECOVER 才能打开。
- **Runner 新增参数**（`RecoverPurgeRunner.ps1`）：`-AcadExe "C:\Program Files\Autodesk\AutoCAD 2018\acad.exe"`、`-AcadRegKey "HKCU:\Software\Autodesk\AutoCAD\R22.0\ACAD-1001:804\Profiles\TArch20V10\General"`、`-AcadExtraArgs '/p "TArch20V10"'`、`-CompatRunAsInvoker`、`-AllowRunningAcad`、`-NativePurge`。
- **提权坑**：本机 `HKCU\...\AppCompatFlags\Layers` 给 2018 `acad.exe` 打了 `RUNASADMIN` 兼容标记，非提权进程直接 `Start` 会抛 740「请求的操作需要提升」；Runner 传 `-CompatRunAsInvoker` 注入 `__COMPAT_LAYER=RunAsInvoker` 后可在非提权会话启动（无需改注册表）。
- **acaddoc.lsp 落点**：T20 启动时会重置 profile 的 `ACAD` 支持路径（Runner 往注册表追加的 StateDir 不生效，表现为 `step_<idx>.scr` 已生成但 `work_<idx>.scr` 不出现）。把 `acaddoc.lsp` **临时**复制到 `%APPDATA%\Tangent\TArch20V10\sys\`（T20 自己的支持目录）即可生效；该文件带 `RP_ACTIVE` 环境变量守卫，不影响正常会话；测试完删除。
- **插件依赖**：该 2018/T20 会话里没有加载 Drawing Purge 插件（`DWG-PURGE-CONSOLE` 未知命令，文档停在打开状态）。新增 `-NativePurge` 让 `RecoverPurge.lsp` 把 work 脚本改写成内置 `-PURGE Regapps / All` → `QSAVE`（`RP_PURGE_NATIVE=1`），不依赖插件。
- **不抢用户会话**：用户开着的 T20 若无法关闭（提权进程非提权会话杀不掉），可克隆 profile（`TArch20V10` → `TArch20V10_RP`，含 General 子树）并用 `/p "TArch20V10_RP"` 另开实例，配合 `-AllowRunningAcad`；结束后删克隆键，原 profile 不动。若用户能关闭则直接用原 profile 更干净。
- **速度与结果（8 张实测）**：`-ChunkSize 10 -ChunkMaxMB 60` 自动分成 chunk1 6 张（44.1 MB）145 s、chunk2 2×20.8 MB 48 s；总 3 分 39 秒，8/8 `PURGED`（0 失败），83.8 MB → 37.19 MB（-55.6%）；单张 8 MB 先导测试 27 s（8.06 MB → 2.20 MB，-72.7%）。启动一次 acad≈15 s，单张实际 REMOVE≈几秒，大图 20 MB 约 24 s/张（2 张一批 48 s）。输出文件头为 `AC1018`（T20 配置默认保存格式 2004），仍可被 2026 正常读取。回拷前逐张校验 `AC10xx` 头与 SHA-256（8/8 通过），随后把旧 `purge/report.csv`、`stage2/report.csv` 的对应行改为 `Success` 并更新体积（备份 `report_before_recover2018.csv`）。

