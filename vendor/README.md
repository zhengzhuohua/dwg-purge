# vendor（可选第三方插件放置目录）

本仓库**不包含**任何第三方插件二进制文件。默认原生引擎（`-Engine Auto` → `scripts\DwgPurgeNativeBatch.ps1`）无需插件即可使用。

如需使用 `-Engine Plugin` 兼容回退，请从官方渠道自行下载并安装 Drawing Purge：

- 官方页面：<https://apps.autodesk.com/ACD/en/Detail/Overview?appId=3773138176974634673>
- 安装方式：运行官方 MSI，或将插件 `.bundle` 复制到 `%APPDATA%\Autodesk\ApplicationPlugins\` 或 `%ProgramData%\Autodesk\ApplicationPlugins\` 后重启 AutoCAD
- `scripts\preflight.ps1` 与 `scripts\DwgPurgeBatch.ps1` 也会查找本目录下的 `AVVADwgPurge.bundle` / `AVVADwgPurge83.bundle`（若用户自行放置）
- 插件版权归原作者所有，使用与分发请遵守其许可
