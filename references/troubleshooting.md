# 排错参考

## 默认原生引擎（无插件）

`DwgPurgeBatch.ps1` 默认 `-Engine Auto`：同目录存在 `DwgPurgeNativeBatch.ps1` 时走原生引擎，
只调用 AutoCAD 自带命令：`-PURGE Regapps` → `-PURGE All` → `-PURGE O` → `QSAVE`。

- 不需要安装 Drawing Purge 插件；`-Engine Plugin` 仅作为兼容回退保留。
- 默认批量执行（每批最多 `-BatchSize` 10 张 / `-BatchMaxMB` 256 MB）；批次超时或崩溃后，
  未完成项自动逐张独立进程重试，整批输出在 `<OutDir>\logs\_batches\native_chunk_*.log`。
- 处理前先检查 DWG 文件头 `AC10xx`，不合法直接记 `InvalidFile`，不会启动 accoreconsole 等到超时。
- 原生快速路径不执行 `AUDIT`（实测清理前置 `AUDIT Y` 会让样例文件偏大）；坏图按下方
  `Error(53)` 与 GUI `RECOVER` 流程处理。
- 本机只在 AutoCAD 2024 实测；AutoCAD 2013–2023 未逐一验证。`-PURGE O`（Orphaned data）
  仅在 AutoCAD 2016+ 自动启用，低于 2016 保守跳过。旧版或排错时如需强制跳过，可直接调用：
  ```powershell
  DwgPurgeNativeBatch.ps1 -Path "<目标目录>" -SkipOrphanedData
  ```
- XRef 安全边界：不自动改写范围外（不在目标目录 / `-FileList` 中）的 XRef 源图，也不自动
  detach XRef 引用；范围内的 XRef 源图按普通 DWG 处理。目前没有含真实 DGN 孤儿数据 / 复杂
  外部参照的代表性样图，只做了官方样例与逻辑验证。

## 插件引擎（可选：`-Engine Plugin`）

只有显式指定 `-Engine Plugin` 时才使用下面的插件模块。`preflight.ps1` 的
`pluginReady` / `pluginDll` / `pluginProblems` 与版本对照表也只针对插件引擎，不影响原生引擎。
仓库不附带第三方插件包，需要时请从官方渠道自行安装。

`AVVADwgPurge.bundle`（9.0.0）和 `AVVADwgPurge83.bundle`（8.3.0）内部按系列号
`Rxx.y` 分发不同编译版本的 DLL。`preflight.ps1` 按 AutoCAD 年份挑对应模块：

| AutoCAD | 模块相对路径 | 所属 bundle |
|---|---|---|
| 2025 / 2026 | `Contents\Windows\2025\AVVADrawingPurge09-2025.dll` | 9.0.0 |
| 2021 – 2024 | `Contents\Windows\2021-2024\AVVADrawingPurge09-2021-2024.dll` | 9.0.0 |
| 2018 / 2019 | `Contents\Windows\2018-2019\AVVADrawingPurge08-2018-2019.dll` | 8.3.0 |
| 2016 / 2017 | `Contents\Windows\2016-2017\AVVADrawingPurge08-2016-2017.dll` | 8.3.0 |
| 2015 | `Contents\Windows\2015\AVVADrawingPurge08-2015.dll` | 8.3.0 |
| 2013 / 2014 | `Contents\Windows\2013-2014\AVVADrawingPurge08-2013-2014.dll` | 8.3.0 |
| 2012 | `Contents\Windows\2012\AVVADrawingPurge08-2012.dll` | 8.3.0 |

8.3.0 原厂 `PackageContents.xml` 声称支持到 2024（`SeriesMax="R24.3"`），
但其 DLL 是 2019 年编译的，实际上限是 2020。若两个 bundle 同时装在
2021–2024 上会重复加载、命令冲突，因此 8.3.0 的上限应收到 `R23.1`。

## report.csv 状态码

| Status | 含义 | 处理建议 |
|---|---|---|
| `Success` | 清理成功 | — |
| `Grew` | 清理成功但文件变大 | 本来就没冗余可清，QSAVE 重写结构带来少量开销，正常。**不要重跑**，重跑只会再变大一点 |
| `Copied` | `DedupePurge.ps1` 查重回填写入的状态，表示副本已由 keeper 覆盖 | 不是清理引擎产出；续跑会自动跳过 |
| `Restored` | 引擎报告成功但校验未通过，已从 `.purgebak` 自动还原并校验一致 | 原图保持清理前内容；该图可能含让引擎异常的对象，单独排查 |
| `InvalidFile` | 图纸本身损坏或文件头不是 `AC10xx` | 原生引擎在文件头预检阶段即返回；插件引擎由 ExitCode 434 / `Drawing file is not valid` 判定。原文件未被改动，用 GUI `RECOVER` 修复后再清 |
| `Timeout` | 超过 `-TimeoutSec` 未完成，已强杀；原地模式若文件已变化会从备份还原 | 原生引擎批次超时后会把未完成项逐张重试；单张仍超时再提高 `-TimeoutSec` 单独重跑，反复超时说明该图有超大外部参照或损坏对象 |
| `OpenFailed` | 打不开（被占用 / 权限不足 / 损坏） | 确认没有人在 AutoCAD 里开着这张图 |
| `PluginNotLoaded` | 仅 `-Engine Plugin`：`NETLOAD` 失败 | 检查 `preflight.ps1` 报的 DLL 路径是否存在，或改用默认原生引擎 |
| `BackupFailed` | 原地清理前无法创建 `.purgebak`，已跳过该图 | 检查磁盘空间、权限、文件占用；原文件未被改动 |
| `CopyFailed` | 另存模式下无法复制到输出目录 | 检查输出目录权限和空间；原件未被改动 |
| `RetryRestoreFailed` | 原生引擎：批次失败后准备逐张重试，但无法先从 `.purgebak` 还原原文件；该图不再重试，备份保留 | 立即停止批量任务，用 `Cleanup_AfterPurge.ps1` 检查并手工确认/还原 `.purgebak` |
| `<Status>-BakKept` | 处理失败且自动从 `.purgebak` 还原也失败，备份保留 | 立即停止批量任务，用 `Cleanup_AfterPurge.ps1` 检查并用 `-Restore` 还原该图 |
| `Error(53)` | accoreconsole 打不开这张图 | 见下节 |
| `Error(数字)` | 其他错误，数字是 AutoCAD 的 `ErrorStatus` 或进程退出码 | 查逐图日志末尾和 `logs\_batches\` |
| `NoOutput` | 进程没输出任何可识别内容 | 查日志；偶尔是进程被外部杀掉 |

## Error(53)：accoreconsole 打不开这张图

现象：日志停在

```
Loading AEC Base...
Loading AEC Base Extended...
Loading AEC Core...
CoreHeartBeat
ERROR: Something went wrong. ErrorStatus=53.
```

**这张图 accoreconsole 根本打不开，与清理引擎 / 插件无关**（原生与插件引擎都通过 accoreconsole 打开图纸）。
验证方法：不用插件、只给一个
空脚本跑一遍，如果同样 53，就确认是文件/环境问题（不是 profile / 模板问题——同机同模板别的图都能开）。

### 先分清两种（看 stage2 的转换结果）

| 类型 | 判定 | 处理 |
|---|---|---|
| **A. 可转换型**（大多数） | 2026 报 53，但 2018 `AUDIT→SAVEAS` 能打开（stage2 记 `Success`/`Grew`） | 按 2018 `AUDIT` → `SAVEAS` 2013 → 2026 purge 手工转换；转换脚本未随本 skill 提供 |
| **B. 真打不开型**（少数） | 2018 也 53：stage2 记 **`ConvertFailed`**，`.conv.log` 同样是 `ErrorStatus=53`，**没有 `.wbp.dwg` 产出** | 见下节「B 型：GUI RECOVER 手工救」 |

常见于含 AEC 对象（Architecture / MEP 垂直产品专有对象）的图纸——这类大多是 A 型，转一下就能清。

### B 型：两个版本的 accoreconsole 都打不开

说明 **DWG 数据区已损坏**（文件头还是好的 `AC1018`，`AcDb:` 也在，但内容读不进去）。
2026-12-17 实测中**已试过、不要再重复的无效路径**：

- 在 accoreconsole 里跑 `_.RECOVER` → 立即回到命令提示符，毫无交互（RECOVER 需要 GUI 对话框）
- `-INSERT <坏文件>`（插入空白模板当块）→ 输出 `*无效*`
- 复制到 C 盘短英文路径再试 → 仍然 53（排除路径长、锁、同步）
- 同目录 `.bak` / `.sv$`、全盘同大小副本 → 通常都没有

**唯一可行：用 GUI 版 AutoCAD 手工 RECOVER（acad.exe，2018/2026 都行）**

1. 打开 AutoCAD → 新建空白图 → 命令行 `RECOVER` → 选这张 DWG
2. 打开后 `AUDIT` → `Y` → `SAVEAS` → 类型选 **AutoCAD 2013 DWG**（→ AC1027）→ 覆盖原路径
   （AutoCAD 会自动留一个 `<原名>.bak`，大小=原文件）
3. 回来补清：该文件在 report 里已有 `Error(53)` 记录。失败项续跑会重试，可直接用原 OutDir 续跑；
   也可以**另开 OutDir + FileList** 单独跑（若已单独清理，更新主报告该行，避免重复处理）：
   ```powershell
   DwgPurgeBatch.ps1 -Path "<根目录>" -FileList "<这两张的清单.txt>" -InPlace -OutDir "<新OutDir>" -TimeoutSec 900
   ```
   （文件已是 AC1027 → 2026 直接清，不用再走 2018）
4. 更新主 `report.csv` 的这行：`Error(53)` → `Success`（SizeAfter=最终大小）；若使用了外部 stage2
   报表，也同步更新其 `ConvertFailed` 行。
5. ⚠ AC1018→AC1027 的格式升级可能让文件**略变大**——正常，别当成失败。

GUI 里 `RECOVER` 也打不开 → 这张图基本没救：从源头重新要，或去同步盘历史版本里找更早的副本。
A 型按上述 2018→2026 流程转换后清理即可；B 型一般占极少数，把清单交给用户用 GUI 救即可。

## 压缩率异常高（90% 以上）是否正常

正常，但值得抽查确认没清空内容。验证方法：用 accoreconsole 数实体，对比清理前后。

```
(progn
  (setq ss (ssget "_X"))
  (princ (strcat "\nENTITYCOUNT=" (itoa (if ss (sslength ss) 0))))
  (princ)
)
```

实测案例：某 51 MB 的 BIND 出图文件清理后 0.53 MB，实体数 7 → 7 不变，
图层 584 → 310、块 941 → 154。体积减少全部来自未被引用的块定义。

## 常见环境问题

**找不到 accoreconsole**
`preflight.ps1` 扫 `%ProgramFiles%\Autodesk` 和 `%ProgramFiles(x86)%\Autodesk` 下的
`AutoCAD 20xx` 目录。装在非标准路径时需要手工把路径传给脚本或调整探测逻辑。
只装了 AutoCAD LT 的不行——LT 不带 accoreconsole。

**脚本中文乱码或语法报错**
`.ps1` 含中文时必须存成 **UTF-8 with BOM**。PowerShell 5.1 遇到无 BOM 的 UTF-8
会按 ANSI 解析，中文路径直接导致 `Unexpected token` 语法错误。
`.bat` 则相反，必须保持纯 ASCII，靠 `chcp 936` 让 PowerShell 端输出中文。
原生引擎运行时生成的 `.scr` 使用 **UTF-16LE（带 BOM）**，才能正确处理中文和带空格的路径；
不要把它另存成 ANSI / UTF-8。

**%TEMP% 被 UNDO 文件占满**
accoreconsole 每处理一张图会在 `%TEMP%` 留下 `UNDO<hex>.ac$`，大小约等于原图。
处理完不会自动删。`DwgPurgeBatch.ps1` 和 `DwgPurgeNativeBatch.ps1` 已内置：处理前记录快照，处理完只删本次新增的。
若用旧版脚本跑过，用 `Cleanup_AfterPurge.ps1` 清一下；检测到 accoreconsole 正在运行时，
清理脚本不会删除临时文件，避免误删活动会话的文件。

**磁盘上没有备份却想回滚**
`-InPlace` 模式下 `.purgebak` 校验通过就删了，不保留历史版本。
原生引擎批处理时同批图纸的 `.purgebak` 会同时存在，数量不超过 `-BatchSize`（默认 10），
累计原始体积默认不超过 `-BatchMaxMB`（默认 256 MB，超大单图独占一批）；要严格逐张临时备份可设 `-BatchSize 1`。
要保留回滚能力就不要用 `-InPlace`——去掉该参数后原件完全不动，
结果另存到 `_PurgeOut_<时间戳>\purged`，代价是多占一份体积。

**任务被中断，当前那张图状态未知**
跑 `Cleanup_AfterPurge.ps1 -Path <目录>`（只读）看有没有残留 `.purgebak`。
如果该图的 `.dwg` 文件头不是 `AC10xx` 或体积异常，脚本会把它列为"需还原"，
加 `-Restore` 即可从备份恢复。
