---
name: dwg-purge
description: 批量清理 AutoCAD DWG 文件中的冗余数据（未引用图层/块/线型/字典/组等）以减小文件体积。用 AutoCAD 自带的 accoreconsole 无界面处理，默认走内置 PURGE 原生引擎、不依赖第三方插件（可选 Drawing Purge 插件引擎），无需打开 AutoCAD 界面，批次异常自动逐张回退。支持**默认**先全量查重、每组只清一份再回填副本（省掉重复清理），支持按文件大小设置阈值或全量清理，支持断点续跑、原地覆盖、崩溃自动还原。当用户要求"清理 DWG"、"减小图纸体积"、"批量 purge CAD 文件"、"图纸瘦身"、"DWG 文件太大"、"drawing purge"、"清理 AutoCAD 冗余数据"、"DWG 查重"、"图纸重复文件"时使用。
agent_created: true
---

# DWG 批量清理（accoreconsole 原生引擎 / 可选 Drawing Purge 插件）

## 用途

默认用 AutoCAD 自带的 `accoreconsole.exe`（无界面核心）执行内置 `PURGE`，配合本仓库的
`scripts\DwgPurgeNativeBatch.ps1`，对成百上千张 DWG 清理未引用的图层、块、线型、字典、组等冗余数据，
**不依赖第三方插件**。也保留 `-Engine Plugin`，用 Ajilal Vijayan 的 Drawing Purge 插件作为兼容回退。

原生引擎只调用 AutoCAD 自带命令：
`-PURGE Regapps` → `-PURGE All` → `-PURGE O`（AutoCAD 2016+ 默认启用，原生脚本可传 `-SkipOrphanedData` 跳过）→ `QSAVE`。

- 默认把多张图放进同一个 `accoreconsole` 进程连续处理（`-BatchSize` 默认 10，`-BatchMaxMB` 默认 256 MB），
  减少反复启动进程的开销。
- 某批超时或进程崩溃时，未完成图纸自动改为**逐张独立进程重试**，既能定位问题图，也不拖累整批。
- 处理前先检查 `AC10xx` 文件头，损坏/非 DWG 文件直接记 `InvalidFile`，不再等到超时。
- `-Engine Plugin` 仍保持每张图独立进程，输出格式与旧版一致。

本机仅在 AutoCAD 2024 实测；AutoCAD 2013–2023 未逐一验证，`-PURGE O` 仅在 2016+ 自动启用。

实测效果：图纸密集的 BIND/出图文件常能压缩 80–99%，普通施工图 40–70%。
压缩率高的原因是这些文件里堆了大量未引用的块定义，**图面实体不会被删**。

## 前置条件

- AutoCAD **2013 或更高**（`accoreconsole.exe` 随 AutoCAD 一起安装；AutoCAD LT 不适用）
- Windows PowerShell 5.1（系统自带即可）
- 默认原生引擎：不需要插件，确认 `scripts\DwgPurgeNativeBatch.ps1` 存在
- `-Engine Plugin`（可选）：需要本机已安装与 AutoCAD 年份匹配的 Drawing Purge 插件模块，即
  `%APPDATA%\Autodesk\ApplicationPlugins\` 或 `%ProgramData%\Autodesk\ApplicationPlugins\` 下存在
  `AVVADwgPurge.bundle` 或 `AVVADwgPurge83.bundle`。仓库不附带第三方插件包

仅在需要插件引擎且确认授权与版本匹配时，才手工复制 `.bundle` 到
`%APPDATA%\Autodesk\ApplicationPlugins\`，并重启 AutoCAD 生效。
`preflight.ps1` 和 `DwgPurgeBatch.ps1` 会自动查找上述 ApplicationPlugins 目录（以及可选的本仓库
`vendor\` 目录）；未安装插件时默认原生引擎照常工作。

## 工作流程

### 第 1 步：环境预检

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "<skill>/scripts/preflight.ps1"
```

返回 JSON。`ok` 为 `true` 才继续；否则把 `problems` 里的内容翻译成中文告诉用户。

关键字段：

- `defaultEngine`：`Native`（默认原生引擎可用）或 `Plugin`（原生不可用但插件可用）
- `nativeReady` / `nativeScript`：原生脚本是否就绪及其路径
- `nativeOrphanedData`：当前 AutoCAD ≥ 2016 时为 `true`，原生引擎会自动执行 `-PURGE O`
- `pluginReady` / `pluginDll` / `pluginProblems`：可选插件状态；`pluginProblems` 非空不影响原生引擎，
  只有用户指定 `-Engine Plugin` 或原生脚本缺失时才需要处理

原生脚本缺失导致 `defaultEngine=Plugin` 或 `ok=false` 时，应恢复 `scripts\DwgPurgeNativeBatch.ps1`；
`pluginDll` 为空但 `accoreconsole` 有值时，通常是插件版本与 AutoCAD 年份不匹配（仅影响插件引擎）——
参考 `references/troubleshooting.md` 的版本对照表。

### 第 2 步：扫描体量分布

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "<skill>/scripts/scan_scope.ps1" -Path "<目标目录>"
```

返回 JSON，含 `buckets`（固定区间）、`thresholds`（对应 `-MinSizeMB` 的累计命中）、`topDirs`。
只读，不改动任何文件。十万张量级约 30 秒。

### 第 3 步：和用户确认阈值

**必须让用户选，不要自己替他决定。** 把 `thresholds` 整理成表格呈现，例如：

| 阈值 | 命中张数 | 覆盖体积 | 占总体积 |
|---|---|---|---|
| ≥20 MB | 294 | 10.8 GB | 27% |
| ≥5 MB | 2,020 | 28.5 GB | 71% |
| 全部 | 12,000 | 40.0 GB | 100% |

用 AskUserQuestion 提供 3–4 个选项，把 `0`（全部）也列进去。

选择建议（可以讲给用户听）：

- **收益/时间比最优**：`≥20 MB`。大图冗余最多，压缩率常在 80% 以上。
- **覆盖大部分体积**：`≥5 MB`，能拿到约 70% 的体积收益。
- **1 MB 以下的碎图不值得清**：数量可能占一半，体积往往不到 10%，逐张起进程的时间成本远大于收益。
- **全部清理**只在图纸总量不大（几千张以内）或用户明确要求时选。

同时给出工期估算：旧插件逐张流程在本机实测约 29 秒/张（5–20 MB 档，仅供参考）；原生引擎同进程批处理
会省去重复启动开销（5 张约 0.13–0.31 MB 样例整批约 18–22 秒），但大图未在本机重新标定，
估算仍可按 `张数 × 29 秒` 保守换算，实际以 `report.csv` 的 `Seconds` 为准。
超过 8 小时的任务要提醒用户关掉电脑睡眠。

### 第 4 步：先查重（默认必做，不是可选）

同一套图纸在项目里经常有大量**逐字节完全相同**的副本——归档目录、提资目录、`BIND` 目录里各存一份。
这些副本清理出来的结果也一样，逐张清理等于把同一张图算 5 遍、20 遍。

**顺序不能颠倒**，完整流程：

1. `DedupeScan.ps1` —— 只读查重（几分钟）
2. `DedupePurge.ps1` —— 每组只清 keeper，再把结果回填同组副本
3. `DwgPurgeBatch.ps1` 续跑 —— 清掉没进重复组的独立文件（已处理的自动跳过）
4. 剩余 `Error(53)` 先按 `references/troubleshooting.md` 检查；可使用随本 skill 提供的 GUI AutoCAD `RECOVER` 流程尝试修复，不能保证每张都能恢复。

```powershell
# 4a. 查重（只读，不改任何文件）
powershell -NoProfile -ExecutionPolicy Bypass -File "<skill>/scripts/DedupeScan.ps1" `
  -Path "<目标目录>" -OutDir "$env:TEMP\dwgpurge_dedup"

# 4b. 清理代表 + 回填副本（-PurgeOutDir 指到第 5 步用的主 -OutDir）
powershell -NoProfile -ExecutionPolicy Bypass -File "<skill>/scripts/DedupePurge.ps1" `
  -DupeCsv "$env:TEMP\dwgpurge_dedup\duplicates.csv" `
  -OutDir "$env:TEMP\dwgpurge_dedup\work" -PurgeOutDir "<第 5 步的 -OutDir>" `
  -MinSizeMB <阈值> -TimeoutSec 600

# 4c. 续跑剩下的（同第 5 步命令，-OutDir 相同）
# 4d. Error(53) 按 references/troubleshooting.md 的 RECOVER 流程处理
```

要点：

- 查重**始终覆盖全部文件**，`-MinSizeMB` 只决定"清理哪一档"。同组文件字节相同、大小必然相同，
  所以整组一起入选或一起排除，不会出现半组。
- 查重是三段式：按大小分组 → 头尾各 128 KB 哈希 → 全文 SHA-256。前两段就能排除绝大部分，
  不必把几百 GB 全读一遍。
- `DedupePurge.ps1` 内部会调 `DwgPurgeBatch.ps1 -FileList <keepers.txt>`，只把每组代表交给清理引擎，
  并透传 `-Engine` / `-BatchSize` / `-BatchMaxMB`。
- **`-PurgeOutDir` 要指向主 `-OutDir`**：keeper 清理和 `Copied` 回填都写进同一份 `report.csv`，
  `DwgPurgeBatch` 续跑（第 5 步）才会自动跳过它们；不指的话会再清一遍并产生重复记录。
- 回填的安全性：清理前核对 keeper 仍与查重时一致；覆盖前重新核对副本大小和 SHA-256
  （被改过就跳过）；覆盖前存 `<原名>.dwg.dedupebak`（隐藏），写完校验大小 + SHA-256 +
  `AC10xx` 文件头，通过才删；不通过立刻还原并校验，还原也失败就保留 `.dedupebak`
  并在 CSV 里标 `BACKUP KEPT`。
- 代表清理失败（`InvalidFile` / `Timeout` / 未缩小）时，同组副本**一律不动**，状态记 `Skipped`。
  内容一样，副本也清不动，没必要白跑。
- 两个阶段都可中断续跑：`purge\report.csv` 与 `dedupe_copy.csv` 逐行落盘。
- **跑完 DedupePurge 看汇总**：`回填成功` / `跳过` 的原因。`keeper-Error(53)` 的组按 `references/troubleshooting.md` 单独处理；
  **出现大量 `keeper-not-shrunk` 通常是顺序错了——先清了才查重**（见下）。

⚠️ **顺序写死：先查重，再清理**。清理会改变文件字节，先清理再查重会让重复组失去
“逐字节相同”的回填资格，只能重新清理或从历史版本找回。实际项目曾因此白跑大量清理，
所以 `DedupeScan` 必须放在 `DwgPurgeBatch` 之前。

实测参考（约 1.2 万张 / 39 GB）：查重可识别约 1,900 个重复组、2,600 余个多余副本，
节省数千次清理；具体数量和耗时随目录内容变化。

### 第 5 步：执行

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "<skill>/scripts/DwgPurgeBatch.ps1" `
  -Path "<目标目录>" -Recurse -MinSizeMB <阈值> -TimeoutSec 600 -InPlace `
  -OutDir "$env:TEMP\dwgpurge_<项目简称>"
```

参数要点：

- `-MinSizeMB 0` 表示全部清理
- `-InPlace` 原地覆盖。不加这个参数则原件不动，结果另存到 `_PurgeOut_<时间戳>\purged`
- `-OutDir` **长任务必须显式指定且固定**，否则每次都是新时间戳目录，无法续跑
- `-TimeoutSec` 单张超时，5–20 MB 用 600 足够；有 300 MB 以上的巨图给 900
- `-Fresh` 清空进度从头重跑
- `-DryRun` 只出清单不动文件
- `-FileList <清单.txt>` 只处理清单里列出的图纸（每行一个绝对路径），配合查重使用

引擎参数（默认原生）：

- `-Engine Auto`（默认，同目录有 `DwgPurgeNativeBatch.ps1` 时走 Native）/ `Native` / `Plugin`（旧版 Drawing Purge 插件回退）
- `-BatchSize` 原生引擎单进程连续处理的图纸数，默认 `10`；设为 `1` 等价于逐张独立进程
- `-BatchMaxMB` 原生引擎单批累计原始体积上限（MB），默认 `256`；`0` 表示不限

`-InPlace` 的磁盘占用：每张图处理前在同目录生成 `<原名>.dwg.purgebak`，
校验通过后立即彻底删除。原生引擎同批处理时，同批图纸的 `.purgebak` 会同时存在：
数量不超过 `-BatchSize`（默认 10），累计原始体积默认不超过 `-BatchMaxMB`（默认 256 MB，超大单图独占一批）。
要严格保证任何时刻只多一张图的临时备份，请加 `-BatchSize 1`。除临时 `.purgebak` 外不在其他位置留备份。
若发现上次中断残留的 `.purgebak`，脚本不会覆盖它，也不会继续处理该图；先运行
`Cleanup_AfterPurge.ps1` 确认或还原。QSAVE 生成的同名 `.bak` 只在本次运行确实创建或
改写了它时才删除，失败时不会误删原有 `.bak`。

### 第 6 步：汇报

读 `-OutDir` 下的 `report.csv` 统计：已完成张数、清理前后体积、净减比例、状态分布、失败清单。

进度可随时查，两种方式：

```powershell
# 仪表盘：进度条、体积变化、状态分布、平均速度、剩余时间、正在处理哪张
powershell -NoProfile -ExecutionPolicy Bypass -File "<skill>/scripts/Show_Progress.ps1" -OutDir "<OutDir>" -Watch

# 或者只看完成张数
(Import-Csv "<OutDir>\report.csv").Count
```

**重要**：用后台方式启动的清理任务在用户桌面上**没有窗口**，用户看不到任何动静。
启动后必须主动告诉用户怎么看进度（给出上面这条命令），否则用户会以为任务没在跑。

### 第 7 步：收尾（可选）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "<skill>/scripts/Cleanup_AfterPurge.ps1" -Path "<目标目录>"
```

**默认只读**，列出残留（中断留下的 `.purgebak`、可删的临时文件），
并区分"可安全删除"和"图纸可能被写坏、建议还原"。加 `-Purge` 才删，`-Restore` 才还原。

## Error(53) 图纸恢复

`Error(53)` 表示当前 `accoreconsole` 无法打开图纸；原因可能包括 AEC 对象、文件损坏或环境问题，不能仅凭该状态断定图纸损坏。可用完整 AutoCAD 的 `RECOVER` 流程做自动化尝试，细节见 `references/recover-purge.md`。

**本机装有天正建筑（Tangent T20/T30）时优先用它**（`-AcadMode Auto`，默认）：`RecoverPurgePrepare.ps1` 与 `RecoverPurgeRunner.ps1` 会自动探测「Tangent 配置 + 已安装的对应 AutoCAD（优先 AutoCAD 2018）」，无需手写 `-AcadExe` / `-AcadRegKey` 等参数——starter 模板取 Tangent 的 `ACAD.DWT`，Runner 克隆一份 `<配置名>_RP` 配置运行（不改用户原配置，可与用户开着的天正窗口并行），临时把 `acaddoc.lsp` 注入 `%APPDATA%\Tangent\<配置名>\sys`，自动使用 `/p`、`__COMPAT_LAYER=RunAsInvoker` 与原生 `-PURGE`，结束后自动还原注入文件并删除克隆配置。实测 T20+2018 远快于默认 2026（8 张含 20 MB 大图共 3 分 39 秒；2026 约 45–50 秒/张，本轮 452 MB 用了约 45 分钟）。需要强制改用默认 AutoCAD 时加 `-AcadMode Default`；`-AcadMode Tangent` 要求必须用 Tangent（找不到直接报错）。可用 `RecoverPurgeRunner.ps1 -ListFile x -DetectOnly` 查看当前会选用哪个引擎。Tangent 优先只作用于 RECOVER 流程；普通清理（`DwgPurgeBatch` / `accoreconsole`）仍用默认安装的 `accoreconsole`，不受影响。

先小批验证，再考虑正式运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "<skill>/scripts/RecoverPurgePrepare.ps1" `
  -ReportCsv "<主批次OutDir>\report.csv" -StateDir "$env:TEMP\dwgpurge_recover\state"

powershell -NoProfile -ExecutionPolicy Bypass -File "<skill>/scripts/RecoverPurgeRunner.ps1" `
  -ListFile "$env:TEMP\dwgpurge_recover\state\list.txt" `
  -StateDir "$env:TEMP\dwgpurge_recover\state" -LogDir "$env:TEMP\dwgpurge_recover\logs" `
  -ChunkSize 10 -ChunkMaxMB 60 -Limit 10 -StallSec 300
```

验证账本和逐图日志后，移除 `-Limit 10` 再正式运行。批大小由 `-ChunkSize`（单批张数上限，默认 8）与 `-ChunkMaxMB`（单批原始体积上限 MB，默认 0 不限制）共同决定：`-ChunkSize 10 -ChunkMaxMB 60` 时 ≤5 MB 小图每批 8–10 张、5–20 MB 约 3–5 张、>20 MB 1–2 张，按体积自适应；每批至少 1 张。实测分批开销与推荐取值见 `references/recover-purge.md`。

完整 AutoCAD 为必需条件。默认模式依赖可加载的 Drawing Purge 插件（`DWG-PURGE-CONSOLE`）；Tangent 优先模式与 `-NativePurge` 使用内置 `-PURGE`，不需要插件。Runner 会临时追加 AutoCAD 用户配置中的 `ACAD` 支持路径以加载 `acaddoc.lsp`（Tangent 模式改为注入 `%APPDATA%\Tangent\<配置名>\sys`），正常结束或下次启动时尝试还原。默认模式运行期间不要同时启动另一份 Runner、手工 AutoCAD 实例或更改该配置；Tangent 模式使用克隆配置，允许与用户自己的天正窗口并行。处理前会把图纸备份到 StateDir 的同级 `backup` 文件夹：成功后删除，失败保留；需预留足够空间。弹窗处理器仅自动应答列明的已知对话框，遇到未知弹窗应停止并人工检查。RECOVER 会改写图纸；仅在用户明确授权后运行，并先对副本试跑。若恢复或保存失败，保留备份并人工核查，不能据此覆盖源图。

进度查看：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "<skill>/scripts/Show_RecoverProgress.ps1" `
  -StateDir "$env:TEMP\dwgpurge_recover\state" -Watch
```

运行看门狗时，使用独立窗口；它只应针对该恢复任务启动的 AutoCAD 进程，不要与其他 AutoCAD 实例并行运行。失败项可用 `RecoverPurgePrepare.ps1 -RetryFailed` 清除失败记录后续跑，重复失败的图纸转人工处理。

## 长任务（超过 1 小时）必须做的三件事

1. **固定 `-OutDir`**，让续跑生效。中断后重跑同一条命令即可从断点继续，
   `Success` / `Grew` / `Copied` 的行会被跳过；失败项会重试。
2. **确认防并发锁**。`DwgPurgeBatch.ps1` 除了在 `-OutDir` 下写 `.lock`（存 PID），
   还会对原地清理涉及的每个目录加进程间互斥锁；不同 `-OutDir` 也不能同时写同一目录。
   锁残留（PID 已死）会被自动接管，互斥锁随进程退出自动释放。
3. **提醒用户关掉睡眠**，否则任务会停。

## 安全边界

- 原生引擎不会自动改写范围外（不在目标目录 / `-FileList` 中）的 XRef 源图，也不会自动 detach 或删除
  XRef 引用；范围内的 XRef 源图按普通 DWG 处理。Drawing Purge 插件的“XRef 清理”同样只是检查
  XRef 源图中的 DGN 孤儿数据，不是移除参照。没有含真实 DGN 数据或复杂外部参照的代表性样图可验证，
  目前仅做了官方样例与逻辑验证。
- `-InPlace` 是不可逆操作。**启动前必须让用户明确同意原地覆盖**，
  并说明：QSAVE 会先把当前 dwg 复制成 `.bak` 再写新文件，
  所以用户原有的同名 `.bak`（AutoCAD 旧存档）在清理成功时会被覆盖并删除；
  如果本次没有发生 QSAVE（例如打不开或失败），脚本会保留原有 `.bak`。
- 不要对同一批图纸反复清理。第二次没有东西可清，反而因 QSAVE 重写结构让文件略微变大（状态记为 `Grew`，属正常）。
- 目标目录若在同步盘 / 备份盘内，先提示用户暂停同步，避免大批量改写被上传或触发版本堆积。
  判断是否真的在同步，要看同步客户端自己的配置，不能只看目录里有没有同步标记文件。
- 不要为了"清得更彻底"而删除用户的 `.bak` / `.BAK`。`.BAK` 可能是 MIDAS、PKPM 等
  计算模型的备份，与 DWG 无关。Windows 的通配符大小写不敏感，`*.bak` 会连带匹配 `.BAK`。
- 本仓库不包含任何第三方插件二进制文件；`-Engine Plugin` 仅是可选兼容回退，需自行安装官方
  Drawing Purge 插件并遵守其授权。默认原生引擎不依赖插件。
- 回填副本（`DedupePurge.ps1`）是**覆盖写**，同样不可逆。它只信任"查重那一刻的文件内容"：
  清理前和回填前都会复核大小与 SHA-256，与 `duplicates.csv` 不一致就跳过。
  所以**不要跨天用同一份 `duplicates.csv`**，图纸被改过之后应当重新查重。
- 回填会重新读取重复副本做 SHA-256 复核，换取“改过就跳过”的安全性；代价是额外的磁盘读取。
  这是默认行为，不建议为了省时间关闭。

## 状态码

`report.csv` 的 `Status` 列含义见 `references/troubleshooting.md`，
排查具体失败原因时按那张表对照逐图日志（`-OutDir\logs\`）。
原生引擎常见状态：`Success` / `Grew` / `InvalidFile` / `Timeout` / `OpenFailed` / `BackupFailed` /
`CopyFailed` / `Error(数字)` / `NoOutput`；`PluginNotLoaded` 只会在 `-Engine Plugin` 出现。
原生批次超时或崩溃后会自动逐张重试，单个问题图通常会在重试后落到具体状态码。

## 脚本清单

| 脚本 | 作用 |
|---|---|
| `scripts/preflight.ps1` | 检查 accoreconsole、原生脚本与可选插件 DLL，输出 JSON |
| `scripts/scan_scope.ps1` | 统计体积分布与各阈值命中量，输出 JSON |
| `scripts/DedupeScan.ps1` | 三段式全量查重，输出 `duplicates.csv` + 汇总 JSON |
| `scripts/DedupePurge.ps1` | 清理每组代表 + 回填副本（查重后的省时流程，支持 `-Engine` 等引擎参数） |
| `scripts/DwgPurgeNativeBatch.ps1` | 原生批量清理引擎（内置 PURGE，无插件依赖，批处理 + 失败逐张回退） |
| `scripts/DwgPurgeBatch.ps1` | 批量清理入口，默认 Auto→Native，保留 `-Engine Plugin`；支持续跑 / 原地 / 超时 / 防并发 / `-FileList` |
| `scripts/Cleanup_AfterPurge.ps1` | 残留扫描与还原，默认只读 |
| `scripts/Show_Progress.ps1` | 读 report.csv 显示进度仪表盘，支持 `-Watch` 循环刷新 |
| `scripts/RecoverPurgePrepare.ps1` | 从报告或路径清单生成 RECOVER 输入清单和启动模板（检测到 Tangent 时默认取 Tangent 模板） |
| `scripts/RecoverPurgeRunner.ps1` | 用完整 AutoCAD 分批运行 RECOVER、Drawing Purge 和保存（默认 `-AcadMode Auto`：有 Tangent 优先 Tangent） |
| `scripts/TangentDetect.ps1` | 探测本机天正建筑（Tangent T20/T30）配置与对应 AutoCAD，供 Prepare / Runner 优先选用 |
| `scripts/RecoverPurgeWatchdog.ps1` | 监视恢复批次是否卡住 |
| `scripts/RecoverPurgeDialogs.ps1` | 应答已知 AutoCAD 模态对话框 |
| `scripts/RecoverPurge.lsp`、`scripts/RecoverPurgeAcadDoc.lsp` | 在 RECOVER 打开新文档后接续清理脚本 |
| `scripts/Show_RecoverProgress.ps1` | 查看 RECOVER 账本、失败和进度 |

## 启动方式的选择

- **前台控制台**（推荐给用户自己跑长任务）：`powershell -NoProfile -ExecutionPolicy Bypass -File DwgPurgeBatch.ps1 ...`
  在独立窗口里跑，用户能直接看到每张图的输出，关掉窗口才会停。
- **后台任务**（适合由 agent 代跑）：用户看不到窗口，必须配合 `Show_Progress.ps1` 告知进度。
  代理会话结束可能带走进程，续跑机制可以兜住。
