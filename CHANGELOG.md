# 版本记录

## 4.0.0 · build 139

**多开 Codex，切换官方账号。** 在独立窗口中使用其他 AI Plan，或将已发布的渠道模型接给同一台 Mac 上的 Agent。

[官网与 90 秒宣传片](https://dorahub.jiayustudio.dpdns.org/#trailer) · [快速上手](https://dorahub.jiayustudio.dpdns.org/ELI5.html#setup) · [官方账号](https://dorahub.jiayustudio.dpdns.org/ELI5.html#official-accounts) · [AI Plan](https://dorahub.jiayustudio.dpdns.org/ELI5.html#ai-plans) · [本地网关](https://dorahub.jiayustudio.dpdns.org/ELI5.html#local-gateway)

### 新版控制台

- 新增 Apple Duo 运行概览，查看进行中、已完成、中断与失败。点异常直接定位到请求记录。
- 按模型、渠道和 HTTP 状态码搜索回执，查看首响、耗时、用量及可用的脱敏诊断。
- 按 ⌘K 查找功能，⌘1 到 ⌘4 打开概览、请求记录、额度管理与用量情况。
- 主桥保留仍在运行的请求。后台按变化读取账本，模型目录更新排队执行。临时连接故障采用有限重试，保留部分输出与工具调用的重复提交保护。

### 选择安装包

**macOS 14+** · Apple Silicon 选择 `arm64.dmg`，Intel 选择 `x86_64.dmg`。DMG 采用临时签名，未经 Apple 公证。也可从源码构建。Intel 版经 Rosetta 模拟上游验证。

使用官方桌面客户端需另行安装 Codex。首次启动不含个人账号、渠道凭据、扩展、模型权重或记忆连接。服务可用性与费用取决于所选提供商。

`SHA256SUMS.txt` 覆盖两份 DMG、精简源码包和宣传片。GitHub 自动生成的源码快照另含官网素材。

## 1.0.1

首次公开版。

### 模型与客户端

- 支持官方主窗口与多开 Codex 并行。多开 Codex 有自己的配置、会话、工作区与 `AGENTS.md`。
- 从 API 渠道刷新模型，在本地网关选择要发布的模型，再从多开 Codex 选择。
- 本地模型页提供离线权重目录、下载、校验、加载状态与本机运行时连接。

### 控制台与观察

- 主控制台提供五套皮肤，原启动器可额外使用仪表蓝与马克笔。
- 原生控制台包含 19 个侧边栏入口，覆盖账号、模型、扩展、审核、用量与诊断。
- 本机性能与服务调用浮窗显示 CPU、GPU、内存、磁盘，以及已观测的 MCP 和 OpenViking 活动。
- 迷你 Westworld 恢复固定线路的粒子喷射。短请求结束后，已发出的粒子继续抵达。

### 扩展与审核

- 主客户端与多开 Codex 的 MCP、Skills 由用户分别导入。OpenViking 由用户按需连接。
- 审核路由按角色、模型、权限与运行方式配置，执行状态和回执可在任务页查看。

[首发说明与下载](https://github.com/JiayuStudio/dora-hub-public/releases/tag/v1.0.1) · [使用与构建指南](Docs/ELI5.md)
