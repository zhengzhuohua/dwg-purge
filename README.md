# dwg-purge

批量清理 AutoCAD DWG 文件中的未引用图层、块、线型、字典、组等冗余数据。默认使用 AutoCAD 自带的 `accoreconsole.exe` 与内置 `PURGE` 命令，**不依赖第三方插件**；也可通过 `-Engine Plugin` 选用 Drawing Purge 插件引擎。

## 引擎

- **Native（默认）**：`-Engine Auto` 会优先调用 `scripts\DwgPurgeNativeBatch.ps1`。
  仅执行 AutoCAD 内置命令：`-PURGE Regapps` → `-PURGE All` → `-PURGE O`（AutoCAD 2016+ 默认启用，原生脚本可传 `-SkipOrphanedData` 跳过）→ `QSAVE`。
  - 默认在同一个 `accoreconsole` 进程里连续处理一批图纸（`-BatchSize 10`、`-BatchMaxMB 256`），减少重复启动；批次超时或崩溃后，未完成项自动改为逐张独立进程重试。
  - 处理前先检查 `AC10xx` 文件头，坏图直接记 `InvalidFile`，不再白等超时。
  - 安全边界：不会自动改写目标目录/清单之外的 XRef 源图，也不会自动 detach XRef；范围内的 XRef 源图按普通 DWG 处理。
- **Plugin（可选回退）**：`-Engine Plugin` 使用本机已安装的 Drawing Purge 插件 DLL，每张图独立进程。仓库**不包含**该第三方插件的二进制文件，需要时请自行从官方渠道安装；不装插件时默认原生引擎不受影响。

### 实测对比（AutoCAD 2024，本机）

- `Mechanical - Xref.dwg`：原图 325,216 B → 原生 305,541 B，插件 304,614 B（相差约 927 B / 0.3%）。两者对象统计一致：47 blocks / 0 xrefs / 38 layers / 5 linetypes，未发现 `ACAD_DGN` 字典。
- 5 张 Mechanical 样例（约 0.13–0.31 MB）：原生引擎另存模式约 22.5 秒、原地模式约 18.1 秒，5/5 成功。
- 说明：本机只在 AutoCAD 2024 实测；未在含真实 DGN 孤儿数据或复杂外部参照的代表性生产图纸上验证。原生引擎不执行 `AUDIT`（实测清理前置 `AUDIT` 会让样例文件偏大）。accoreconsole 报 `Error(53)` 时，技能现附完整 AutoCAD GUI `RECOVER` 自动尝试脚本；先在副本小批验证，细节见 `SKILL.md` 和 `references/recover-purge.md`。

## 能力

- 默认原生引擎无插件依赖；支持批量同进程处理与失败逐张回退，也保留旧插件引擎回退
- 先按大小、头尾哈希、全文 SHA-256 查重，每组只清理一个代表文件，再回填同组副本
- 支持按文件大小筛选、全量清理、断点续跑、单张超时、原地覆盖和另存模式
- 原地模式每张图先建临时备份，校验失败自动还原；失败项续跑会重试
- 按目录加进程间互斥锁，避免不同任务同时改写同一批图纸
- 残留扫描默认只读，支持从 `.purgebak` 还原

## 环境要求

- Windows PowerShell 5.1 或更高版本
- AutoCAD 2013 或更高版本（需自带 `accoreconsole.exe`，AutoCAD LT 不适用）
- 默认原生引擎无需插件；确认 `scripts\DwgPurgeNativeBatch.ps1` 存在即可
- 仅在需要 `-Engine Plugin` 时要求本机已安装与 AutoCAD 年份匹配的 Drawing Purge 插件；仓库不附带插件包

## 快速开始

```powershell
# 1. 环境预检
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\preflight.ps1

# 2. 查看体量分布
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\scan_scope.ps1 -Path "D:\图纸"

# 3. 先查重（只读）
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\DedupeScan.ps1 `
  -Path "D:\图纸" -OutDir "$env:TEMP\dwgpurge_dedup"

# 4. 清理代表并回填副本
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\DedupePurge.ps1 `
  -DupeCsv "$env:TEMP\dwgpurge_dedup\duplicates.csv" `
  -OutDir "$env:TEMP\dwgpurge_dedup\work" -PurgeOutDir "$env:TEMP\dwgpurge_main" `
  -TimeoutSec 600

# 5. 续跑剩余图纸（同一 OutDir）
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\DwgPurgeBatch.ps1 `
  -Path "D:\图纸" -Recurse -MinSizeMB 0 -TimeoutSec 600 -InPlace `
  -OutDir "$env:TEMP\dwgpurge_main"
```

详细流程、参数和排错说明见 `SKILL.md` 与 `references/troubleshooting.md`。

## 安全提示

- `-InPlace` 会原地覆盖 DWG，运行前应明确确认并暂停同步盘。
- 原生引擎同批处理时，同批图纸的 `.purgebak` 会同时存在；单批累计原始体积默认上限 256 MB（`-BatchMaxMB`），超大单图独占一批。要严格逐张备份请加 `-BatchSize 1`。
- 原生引擎不会自动改写范围外的 XRef 源图，也不会自动删除 XRef 引用。
- 不要跨时间复用旧的 `duplicates.csv`；图纸被修改后应重新查重。
- 中断后先运行 `Cleanup_AfterPurge.ps1 -Path "D:\图纸"` 只读检查，再决定是否 `-Restore`。
- 本仓库不包含任何第三方插件二进制文件；`-Engine Plugin` 仅作为可选兼容回退，需自行安装官方 Drawing Purge 插件并遵守其授权。默认原生引擎完全独立于该插件。
