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
- 批量建议：`-ChunkSize 8`（默认值，减少 AutoCAD 重启次数，同时控制单批故障影响范围）、`-StallSec 300`、`-MaxNoDocSec 420`；长任务提前告知用户时长并关睡眠。

