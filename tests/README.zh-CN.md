# TerraSys 测试用例集

> [English](README.md) | 简体中文

这套测试把项目迭代中反复出现的回归点固化为统一入口。机器可读目录在 [`test-cases.json`](test-cases.json)，自动化入口是 [`run-suite.ps1`](run-suite.ps1)。

## 可靠性检查

`static` 包含 `index-reliability.ps1`、`map-boundaries.ps1`、`restore-boundaries.ps1` 和 `drill-validation.ps1`。这些用例用临时文件、模拟容器和故障注入测试维护及恢复脚本。运行 `recovery` 还需要真实归档和隔离的 Docker 引擎。Windows CI 会用 Windows PowerShell 5.1 和 PowerShell 7 分别执行恢复相关测试。

基础版和高级版恢复用例都会执行实际健康检查脚本，模拟 Docker 和 HTTP 响应。`test_map_consistency.py` 检查并发启停与渲染覆盖范围。独立 PostGIS 测试还会验证集合更新冲突和跨日期变更线的轨迹搜索。

## 执行层级

| Profile | 适用时机 | 内容 | 典型耗时与依赖 |
| --- | --- | --- | --- |
| `static` | 每次提交、GitHub PR | 仓库契约，以及 MCP、API 事务、前端异步、缓存、离线包和恢复故障回归 | 通常 1–3 分钟，需要 Python 测试依赖、Node.js 和 PowerShell 7，无需运行服务 |
| `browser` | 界面、地图或资源页改动 | `static`、健康检查、主界面、资源页、全球地图、性能回归 | 需要正在运行的八服务栈和 Docker |
| `full` | API、资源生命周期、数据模型或发布前 | `browser` 加 API/个人数据完整生命周期 | 会创建临时个人记录和媒体，脚本在 `finally` 中清理 |
| `recovery` | 备份、恢复、镜像或迁移改动 | `full` 加最新恢复包的隔离断网恢复演练 | 成本最高；需要已生成的完整离线包 |

从项目目录运行：

```powershell
pwsh -NoProfile -File ./tests/run-suite.ps1 -Profile static
pwsh -NoProfile -File ./tests/run-suite.ps1 -Profile browser
pwsh -NoProfile -File ./tests/run-suite.ps1 -Profile full
pwsh -NoProfile -File ./tests/run-suite.ps1 -Profile recovery -RecoveryContext terrasys-drill
```

所有 profile 也会执行确定性的可靠性测试：标准 MCP 子进程、真实 FastAPI 请求与事务夹具、前端延迟响应、缓存/AIS 生命周期、离线项目复制和地图/恢复故障注入。测试只使用临时目录与模拟 Docker 命令，不操作个人数据库或已安装地图。需要 Python 3.11+、Node.js 20+ 和 PowerShell 7。请在虚拟环境执行 `python -m pip install -r tests/requirements.txt`，必要时通过 `-PythonExecutable` 指定其 Python 路径。

真实 PostGIS 测试仅在显式设置 `TERRASYS_TEST_DATABASE_URL` 时运行，并强制要求空的专用数据库 `terrasys_reliability_test`。不得使用个人数据库。CI 在独立 Linux job 中提供一次性测试库；本机缺少该环境时，这些 SQL 测试会明确显示 skipped，其余可靠性检查不需要 Docker。

完整恢复演练需要同机空白 Docker 引擎，须能按原路径挂载恢复包和工作目录。演练会加载归档、禁止拉取并核对镜像 ID。已有镜像的主机可单独执行数据演练，详见[恢复指南](../docs/OFFLINE_RECOVERY.zh-CN.md)。

浏览器层会构建 `terrasys-ui-test:suite`，并与 `terrasys-web` 共享网络命名空间。每个浏览器容器为 Chromium 设置 1 GiB 共享内存上限。重复测试时可用 `-SkipImageBuild` 复用已构建镜像。测试脚本或基线有变化时需重新构建。

Playwright 默认用一幅本地 Carto PNG 模拟 OSM 瓦片，并通过 OpenFreeMap 的元数据将矢量请求指向本机全球 PMTiles。地图用例检查 PNG 响应、实际渲染的矢量要素，以及单源和双源中断后的回退。离线主界面和启动测试也使用本地矢量元数据，避免刷新页面时受公网请求影响。加上 `-Profile browser -LiveMapProviders` 可实测公网来源，单独运行浏览器脚本时可设置 `TERRASYS_LIVE_MAP_PROVIDERS=1`。公网超时会导致实测失败，模拟断网的环节仍保留。

## 回归覆盖

用例目录把历史改进归纳为以下契约：

- 仓库与文档：配置可解析、脚本无语法错误、双语文件成对、相对链接有效。
- 地图包与派生资源：中国 34 个省级单元和全球目录完整，所有已启用区域进入 Carto、搜索、路线、高程、天气与航海覆盖，并保留逐区域来源哈希。
- 个人数据：点位、轨迹、集合、乐观版本、GPX、GeoJSON、ZIP、媒体所有权和孤儿清理形成闭环。
- 地图体验：本地 Carto、区域 PMTiles、全球概览和两个在线来源切换；网络失败、Carto 延迟、海岸/海洋/低缩放误判和视口平移均有回归断言。
- 附加信息图层：无密钥目录、持久化启停/刷新设置、运行状态、统一 GeoJSON、缓存、bbox、AIS 解码、P0/P1 入口、独立管理页及等高线保留逻辑有单元和浏览器回归。
- 全球本地化：国家多边形定位和中文提示一致，台湾相关包、资源名、要素详情与全球概览图层统一显示“台湾省”。
- 性能：启动只请求一次地图包目录，并将 DOM、画布和系统就绪时间与三次测试中位数比较。
- 恢复：先校验路径、大小和 SHA256，再在隔离 Docker 网络中验证数据库、地图、搜索、路线、知识库、个人数据和导出。

## 证据与副作用

Playwright 截图写入忽略版本控制的 `runtime/ui-smoke`、`runtime/resource-console-smoke` 和 `runtime/information-layer-console-smoke`。性能脚本输出当前值、基线值和百分比变化。恢复演练报告写入 `runtime/recovery-audit`。

`tests/ui-smoke.cjs` 拦截“校验 江苏省”按钮发出的 `POST /api/maintenance/jobs`，核对地图包和动作，再检查页面的成功提示是否显示模拟 HTTP 202 回执中的任务名称。`full` 测试另行向真实队列提交每个已安装地图包的校验任务，并等待执行完成。

`scripts/smoke-test.ps1` 会创建临时集合、点位、轨迹、媒体和导出文件，并在成功或失败时执行清理。`recovery` profile 会创建临时隔离容器、网络和卷，并由恢复脚本清理。

## 维护规则

修复回归时，应把最小稳定断言放进最接近问题的自动化脚本，并同步更新 `test-cases.json`。新增浏览器脚本时还要将它复制进 `services/tools/ui-test/Dockerfile`；`static` profile 会检查这个约束。

性能基线只在有意改变启动路径或测试环境时更新。至少记录三次新的浏览器上下文，保存中位数，并让 guardrail 明显宽于正常波动，避免把一次本机抖动当作产品退化。

提交前至少运行 `static`；涉及运行逻辑时运行 `full`；涉及恢复材料时运行 `recovery`。GitHub Actions 会在 PR 和 `main` 推送上自动执行 `static`。
