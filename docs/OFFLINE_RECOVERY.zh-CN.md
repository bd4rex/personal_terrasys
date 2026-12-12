# TerraSys 离线恢复指南

> [English](OFFLINE_RECOVERY.md) | 简体中文 · 快照 `2026-08-03T23:12:23+08:00`

本指南设计为在互联网和镜像仓库都不可用时仍能执行。建议打印一份，与离线磁盘放在一起。

## 恢复包内容

- TerraSys 应用、脚本、双语文档、浏览器库、字形和 sprites；
- 最新 PostgreSQL 与媒体备份；
- 所有已安装 PMTiles 及来源清单；
- 区域 PBF、中国 PBF/状态、边界和 Planetiler 缓存输入；
- 共享能力 PBF、Valhalla 图/海拔、维基百科和维基导游、Nominatim 一致快照；
- OSM Carto 来源记录、瓦片缓存和一致数据库快照；
- Natural Earth 全球概览、天气、航海和全球区域目录；
- 固定版本的运行、高级引擎、地图构建、Osmium 与浏览器测试镜像；
- 覆盖所有 payload 和镜像归档的 SHA256 清单。

恢复包不包含 Windows 或 Docker Desktop 安装程序。准备完全断网替换电脑时，要另存一份验证过的 Docker Desktop 安装包。

## 灾难发生前

1. 在不同物理磁盘上保存两份副本。
2. 复制后运行 `verify-offline-kit.cmd`。
3. 每次创建新包后运行 `test-offline-recovery.cmd`。
4. 把成功报告和恢复包 ID 记录在纸面。
5. 做好物理保护，因为备份可能包含私人位置、备注、轨迹和照片。

## 刷新、保留与演练

第 6 版高级包记录共享源文件、Nominatim 归档和 Valhalla 瓦片的摘要。刷新包时保留原快照的验证记录和地图启停设置。高级完整恢复需要两个数据库快照。数据库无法正常停止或重启时，创建流程会报错。清理时会保留新包缺少的恢复能力。历史包请重新校验，缺少验证记录的旧包需重新创建快照才能补齐。

新机恢复应使用独立的 Docker 引擎。即使目标目录为空，恢复脚本发现同名 TerraSys 容器或已有目标 PostGIS 卷也会停止。只提取文件可使用 `-PrepareOnly -SkipImageLoad`。首次启动会校验目标挂载、地图摘要、逆地理编码和路线，成功后登记本机索引。完整演练也会检查 Carto 能否返回 PNG。个人恢复在清除恢复日志前逐一核对数据库引用的照片，校验失败时回退到安全检查点。

刷新会先校验旧清单和选定的个人备份，保留文件沿用原摘要。候选包通过验证后才会替换旧包。若进程在两次目录改名之间中断，对相同路径再次刷新即可先恢复原目录。较新的无镜像包不会挤掉最后一份完整包。

完整演练使用同机独立的空白 Docker 引擎，要求它能够按相同的路径挂载恢复包和演练工作目录。通过 `-RecoveryContext terrasys-drill` 或环境变量 `TERRASYS_RECOVERY_CONTEXT` 指定该引擎。未指定时检查当前引擎，已有镜像就会拒绝完整演练。脚本从归档加载镜像、禁止拉取、核对所有镜像依赖，逐张检查数据库引用的照片，并比对运行容器的镜像 ID。审计结果记录 `mode=empty-engine`、`archiveLoaded` 和 `runningImagesVerified`。结束后清理临时容器、卷和网络，导入的镜像留在演练引擎中。

现有主机可用 `test-offline-recovery.cmd -DataOnly` 复用本地镜像单独检查数据。报告标记为 `mode=data-only`，不能证明空机可以断网恢复。旧包镜像加载后若无法解析原始引用，需重新导出镜像归档以记录镜像 ID。

完整演练按包中地图清单和区域探针核对数据。新个人备份的 `counts.json` 与数据库转储使用同一快照。允许单个区域、空个人库和清单声明为空的航海图层。完整高级包需要启动脚本指定版本的两个 ZIM、有效高程格网、路线文件与两份数据库卷。第 3 版验证回执用于自动选包与清理。历史回执需用当前校验器复核，旧脚本需先刷新。v5 高级包可用下面的仅提取命令取回文件，缺少索引证据时应重新制作完整包。

清理前会比对 ZIM 文件与下载清单的大小和摘要、检查高程有效采样，并核对 Carto、共享索引与已启用地图是否同版。刷新保留原地图目录和来源覆盖配置。升级历史包前，先在清理目录之外保留一份已实际恢复过的完整副本。脚本过旧的恢复包可先仅提取文件，完整恢复前需要刷新脚本并重新校验。

## 校验恢复包

从原项目执行：

```powershell
D:\TerraSys\verify-offline-kit.cmd -KitDirectory E:\TerraSys-OFFLINE\YYYYMMDD-HHMMSS
```

从恢复包内部执行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\verify-offline-kit.ps1 -KitDirectory .
```

任一大小或哈希检查失败都不能继续恢复。

## 在替换电脑上恢复

前提：64 位 Windows、Linux 容器模式 Docker Desktop，以及能够同时容纳恢复包、项目和 Docker 镜像的空间。目标目录必须为空。

```powershell
D:\TerraSys\restore-offline-kit.cmd `
  -KitDirectory E:\TerraSys-OFFLINE\YYYYMMDD-HHMMSS `
  -TargetDirectory D:\TerraSys-RESTORED
```

在独立的终端中执行。请先清除终端中覆盖数据库密码、服务端口、绑定地址、镜像、卷名或路线重建策略的环境变量。恢复脚本会检查 Compose 实际解析的配置并使用其中的 Web 端口。

脚本按以下顺序执行恢复。

1. 校验清单并检查目标资源。只提取清单中的文件，忽略源主机遗留的配置。
2. 根据镜像 ID 验证本地镜像，生成 `services/docker-compose.override.yml`，按本机别名启动并禁止拉取。断网重启和重建时保留此文件及 `data/restore-recovery/image-ids.json`。
3. 核对 Compose 的实际卷和挂载，仅启动 PostGIS，导入个人数据库并逐张核对照片。
4. 核对地图文件摘要。高级包还会恢复索引卷，检查路线与反查结果。检查成功后启动 API 和 Web。
5. 健康检查通过后移除恢复日志，最后启动维护工作器。

若目标目录仍有 `data/restore-recovery/offline.json`，保留原包和目标目录。排除失败原因后，用原命令追加 `-Resume` 继续。脚本会复核目标地图、不可变文件、配置和卷归属。缺失或损坏时先从同一份包还原对应文件。已确认导入的个人库不会再次导入。

单独恢复个人备份前，确保当前目录的 PostGIS 容器仍在。脚本检查 Compose 项目、工作目录、容器 ID、数据库卷和照片挂载。中断后保持原容器和目录不变，使用 `restore-terrasys.ps1 -RecoverInterrupted`。旧版中断日志缺少目标身份，或容器已被替换时，自动恢复会停止。保留恢复目录及安全转储，先人工核对原库和照片，避免向另一份安装回放。

健康检查成功后才能打开 `http://localhost:8080/`。

## 恢复后的手工检查

1. 选择恢复包中的一个区域，在概览和街道级别浏览地图。
2. 缩放到本地全球概览，定位一个未安装区域，确认不启用在线地图也会出现正确离线包提示。
3. 在系统页面校验已安装的区域包，再查看一个未安装目录项但不要启动下载。
4. 搜索已安装区域内的城镇并打开一条结果。
5. 打开个人点位，检查集合和照片。
6. 导出个人 GeoJSON。
7. 导入一个小 GPX，再删除临时轨迹。
8. 在替换电脑上创建新备份。
9. 搜索完整地址、反查地图点并规划短距离驾车/步行路线。
10. 启用地形和应急设施，在外网禁用时打开 `/wiki/`。
11. 切换到 OSM 原版，确认本地 OSM Carto 瓦片可用。

完全断网时，OSM Standard 和 OpenFreeMap 不可用属于正常现象；Natural Earth、OSM Carto、已安装 PMTiles、个人数据、搜索/路线、已拥有地形和 Kiwix 仍应本地工作。

## 只恢复文件，不启动服务

```powershell
D:\TerraSys\restore-offline-kit.cmd `
  -KitDirectory E:\TerraSys-OFFLINE\YYYYMMDD-HHMMSS `
  -TargetDirectory D:\TerraSys-RESTORED `
  -PrepareOnly `
  -SkipImageLoad
```

适用于 Docker 尚未安装或只想检查文件的情况。

## 断网重建区域地图

```powershell
D:\TerraSys-RESTORED\region-pack.cmd Build -PackId jiangsu
D:\TerraSys-RESTORED\region-pack.cmd Build -PackId anhui
D:\TerraSys-RESTORED\build-capability-source.cmd
D:\TerraSys-RESTORED\import-reference-search.cmd
powershell.exe -NoProfile -ExecutionPolicy Bypass -File D:\TerraSys-RESTORED\scripts\build-osm-carto.ps1
D:\TerraSys-RESTORED\health-check.cmd
```

断网时不要运行 `download-osm.cmd` 或 `download-web-assets.cmd`，它们会主动访问上游。

## 失败规则

- 诊断时不要删除唯一备份或地图包。
- 不要忽略校验失败。
- 恢复过程中尽量把原离线磁盘保持只读。
- 恢复到新的空目录，不要覆盖状态不明的安装。
- 镜像加载失败时先保留恢复包并检查磁盘健康，再尝试其他副本。
