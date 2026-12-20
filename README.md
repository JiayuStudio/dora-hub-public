<p align="center">
  <a href="https://dorahub.jiayustudio.dpdns.org"><img src="Website/media/cover.png" width="100%" alt="Dora Hub Public 4.0 · 多开 Codex、切换官方账号、接入其他 AI Plan 与本地网关"></a>
</p>
<p align="center">
  <b>macOS 14+　·　Apple Silicon / Intel　·　v4.0.0</b><br><br>
  <a href="https://github.com/JiayuStudio/dora-hub-public/releases/download/v4.0.0/Dora-Hub-Public-4.0.0-arm64.dmg"><b>下载 Apple Silicon 版</b></a>　 ·　
  <a href="https://github.com/JiayuStudio/dora-hub-public/releases/download/v4.0.0/Dora-Hub-Public-4.0.0-x86_64.dmg"><b>下载 Intel 版</b></a>　 ·　
  <a href="https://dorahub.jiayustudio.dpdns.org/#trailer">观看 90 秒宣传片</a>　 ·　
  <a href="https://dorahub.jiayustudio.dpdns.org/ELI5.html#setup">使用指南</a>
</p>

# Dora Hub Public · 哆啦中枢公开版

让官方 Codex 主窗口继续当前工作，同时在另一套工作区使用独立的渠道、工具和会话。

| 在 Mac 上做什么 | 从哪里开始 |
| --- | --- |
| [切换官方 Codex 账号 ↗](https://dorahub.jiayustudio.dpdns.org/ELI5.html#official-accounts) | 在「账号管理」添加官方登录。在模型菜单选账号线路，下一轮接着当前会话。 |
| [多开 Codex ↗](https://dorahub.jiayustudio.dpdns.org/ELI5.html#multi-codex) | 通过「Codex Side」启动独立窗口。使用自己发布的渠道模型，可免登录 ChatGPT。 |
| [接入其他 AI Plan ↗](https://dorahub.jiayustudio.dpdns.org/ELI5.html#ai-plans) | 配置阶跃星辰、MiniMax、智谱等套餐凭据，也可接入 DeepSeek 官方按量 API。 |
| [让其他 Agent 共用本地网关 ↗](https://dorahub.jiayustudio.dpdns.org/ELI5.html#local-gateway) | 勾选要发布的渠道模型。其他本机 Agent 用网关地址和专用密钥接入。 |

## 4.0 · 看见每一次请求

[![公开版 4.0 主桥概览，合成回执演示](Website/media/console.png)](Website/media/console.png)

**⌘1 概览**　比较最近 20、50 或 100 条请求的完成率与首响中位数。点击异常可以直接定位回执。图中为演示数据。

**⌘2 请求记录**　在记录内按 ⌘F 搜索模型、渠道或 HTTP 状态码，查看计时、用量和经过筛选的诊断字段。主桥样本只包括官方账号和第三方 API。

**⌘3 额度管理　·　⌘4 用量情况**　把常用渠道拖到额度列表。按 ⌘K 可找其他功能。

[查看请求记录](Website/media/activity.png)　·　[怎样读懂回执](https://dorahub.jiayustudio.dpdns.org/ELI5.html#receipts)　·　[更新日志](CHANGELOG.md)

## 90 秒体验

[![播放 Dora Hub Public 4.0 宣传片](Website/media/trailer.png)](https://dorahub.jiayustudio.dpdns.org/#trailer)

[播放与章节选择](https://dorahub.jiayustudio.dpdns.org/#trailer)　·　[下载 MP4](https://github.com/JiayuStudio/dora-hub-public/releases/download/v4.0.0/Dora-Hub-Public-4.0.0-Trailer.mp4)　·　[七种外观](https://dorahub.jiayustudio.dpdns.org/#skins)　·　[访问官网](https://dorahub.jiayustudio.dpdns.org/)

## 安装

两个安装包均要求 macOS 14 或更新版本，使用临时签名，未经 Apple 公证。下载符合处理器架构的 DMG，打开并将 App 拖入「应用程序」。如果系统拦截，可从可信来源取得源码并在本机构建。

多开功能依赖官方 Codex 桌面客户端。审核、扩展管理和本地模型功能依赖 Python 3 及相应运行时。账号、渠道、模型权重、MCP、Skills 和 OpenViking 连接由使用者自行配置。

[下载页](https://github.com/JiayuStudio/dora-hub-public/releases/tag/v4.0.0)　·　[精简源码包](https://github.com/JiayuStudio/dora-hub-public/releases/download/v4.0.0/Dora-Hub-Public-4.0.0-source.zip)　·　[SHA-256 清单](https://github.com/JiayuStudio/dora-hub-public/releases/download/v4.0.0/SHA256SUMS.txt)

把需要核对的下载文件与校验清单放在同一目录，运行以下命令计算已下载的 DMG 的摘要，与清单同名行比对。清单同时包含两种架构、源码和影片。

```sh
shasum -a 256 Dora-Hub-Public-4.0.0-*.dmg
```

<details>
<summary><b>展开全部功能与操作入口</b></summary>


| 入口 | 首次使用时在哪里操作 |
| --- | --- |
| **概览** | 查看主桥回执与渠道表现。 |
| **请求记录** | 搜索、筛选、展开回执并复制脱敏摘要。 |
| **额度管理** | 查看账号和渠道额度，拖动排列最多七项。 |
| **MCP 与 Skills** | 选主客户端或多开 Codex，导入 MCP JSON 或含 `SKILL.md` 的目录，再重开对应客户端。MCP 支持 stdio 和可流式 HTTP。 |
| **OpenViking** | 为需要的实例导入包含 `url` 和 `api_key` 的本机连接。按需选 HTTP 调用日志与自己的 LaunchAgent。 |
| **多开 Codex** | 启动独立 Codex 窗口，通过 Bridge 访问已配置并发布的对话模型。 |
| **日志与诊断** | 选主客户端或多开 Codex，查看扩展数量，定位当前客户端的日志目录。 |
| **设置** | 找到指定客户端的资料及 MCP、Skills 配置位置。 |
| **任务** | 查看审核任务当前状态、产物与回执。 |
| **审核路由** | 设置工作、审核与返工所用的模型和角色，再按实际配置选择在线、混合或离线方式。 |
| **用量情况** | 查看已观测的调用、输出、Token 与供应商额度。 |
| **API 本地网关** | 勾选发布的对话模型。其他本机客户端可用界面给出的地址和网关令牌连接。 |
| **本地模型** | 查看离线权重目录、下载、校验与加载进度，连接本机的 `llama-server` 或 LM Studio `lms`。 |
| **工具** | 查看审核工具的启用条件、传输方式和权限设置。 |
| **资源** | 查看本机资源和执行离线任务所需的条件。 |
| **记忆** | 设置参考资料的召回与保存。自动读写和第三方模型召回默认关闭。 |
| **账号管理** | 添加官方登录，选择要启动的账号。 |
| **模型排序** | 刷新模型目录，固定常用模型。 |
| **API 渠道** | 配置模型服务地址、协议、凭据及模型 ID。 |
| **本地工作区** | 查找并打开已保存的本机对话。 |
| **原启动器** | 打开较紧凑的原版启动入口。 |

[![额度浮窗显示 CPU、GPU、内存、磁盘与 MCP、OpenViking 服务调用](Website/media/float.png)](Website/media/float.png)

[![迷你 Westworld 将合成请求事件画为出发到对应接收口的原生粒子轨迹](Website/media/westworld.png)](Website/media/westworld.png)

浮窗卡片读取本机状态、已配置的服务和已观测的调用。MCP 计数依赖客户端回执，OpenViking 计数依赖选定的服务日志。[查看原生粒子回放](https://dorahub.jiayustudio.dpdns.org/#monitor) · [查看离线模型界面](Website/media/local.png)

</details>

## 工作原理与数据范围

一条消息经过 **多开 Codex → 本机 Bridge → 所选模型服务 → 多开 Codex**。多开 Codex 加载当前工作区规则和已启用的工具，Bridge 核验本机令牌，按模型和端点转发请求。支持流式的上游会逐段回传文字、工具请求和结束状态。事件回执供用量、诊断和浮窗显示。

- **各自保存。** 默认资料在 `~/Library/Application Support/Dora Hub Public/`。公开版主客户端使用 `home/.codex` 和 `Desktop/`，多开 Codex 使用 `Side/home/.codex` 和 `Side/Desktop/`。多开 Codex 的项目位于 `Workspace - Side/`，第一次建立空白的 `AGENTS.md`。两套窗口使用当前 macOS 用户的系统文件权限。
- **各自配置。** 全新资料库首次启动时，账号、模型权重、MCP、Skills 及 OpenViking 连接为空。公开版移除了 AI Passport 设备配对及相关系统权限。
- **按本轮上下文发往模型。** 第三方服务收到本轮实际发出的内容，可能包含已载入的工作区指令、工具说明和用户选用的内容。多开 Codex 通过工作区自己的 `AGENTS.md` 加载本机规则。ChatGPT 网页端的账户自定义指令由官方服务管理。渠道凭据保存在用户资料中，请将该目录视为可能包含密钥和会话的私人数据。

| 目录 | 里面有什么 |
| --- | --- |
| [`Sources/`](Sources/) | SwiftUI/AppKit 控制台、多开 Codex 启动器、本机 Bridge 和浮窗 |
| [`Review/`](Review/) | 审核任务、状态存储、模型选择与本地推理 |
| [`MCP/`](MCP/) | 用户工具与技能导入 |
| [`Scripts/`](Scripts/) 和 [`Tests/`](Tests/) | 原生构建、打包及本机验证 |
| [`Docs/`](Docs/) | 从第一条消息出发的模块、流程与构建教程 |
| [`ThirdParty/`](ThirdParty/) | 构建所需的第三方代码与许可 |

## 从源码构建和验证

在 macOS 安装 Apple 独立命令行工具和 Python 3。Apple 独立命令行工具可用 `xcode-select --install` 安装。将终端切到包含 `Scripts/` 的源码根目录。

```sh
bash Scripts/build.sh
open ".build/Dora Hub Public.app"
```

构建脚本按当前 Mac 的原生处理器架构生成本机临时签名的 App。可按需执行以下验证。

```sh
python3 Tests/smoke.py ".build/Dora Hub Public.app"
python3 Tests/smoke.py ".build/Dora Hub Public.app" --desktop
python3 Tests/bridge_recovery.py ".build/Dora Hub Public.app"
python3 Tests/extensions.py
python3 Tests/public_openviking.py
```

冒烟测试使用临时资料库与本机模拟上游，可在没有真实渠道密钥的情况下运行。`--desktop` 还会启动独立的官方桌面程序，验证模型、工具回传与会话历史。扩展测试可以用 `--codex` 指定官方 CLI 路径，额外验证运行时实际加载扩展。

需要生成本机安装映像或源码包时，在仓库根目录运行。

```sh
bash Scripts/package-dmg.sh ".build/Dora Hub Public.app" /tmp/DoraHubPublic.dmg
python3 Scripts/distribute.py /tmp/DoraHubPublic-source.zip
```

[从零理解并复做每个模块](Docs/ELI5.md)

## 排查和反馈

| 现象 | 可以先检查 |
| --- | --- |
| 多开 Codex 模型列表为空 | API 地址、模型 ID、协议和凭据齐全后，在「API 本地网关」勾选发布。 |
| 厂商网页能打开，实际请求失败 | 看渠道回执中的 HTTP 状态。常见的 `401` 可先核 Key，`429` 可先核厂商额度和限流。 |
| 扩展导入后看不到 | 查看当前正在用的客户端，选中对应的配置并重新打开它。 |
| 本地权重下载了，仍无回复 | 确认所选运行时已启动、权重格式受支持，并且显示已加载。 |

反馈可附 Dora Hub 和 macOS 版本、受影响的侧边栏入口、复现步骤以及脱敏后的回执。[提交 Issue](https://github.com/JiayuStudio/dora-hub-public/issues/new)

第三方代码、商标和本项目的授权信息见 [第三方组件与授权说明](THIRD_PARTY.md)。

## 后续版本许可 / License for future releases

自下一正式版本起，JIAYU STUDIO 拥有且有权授权的原创部分，默认采用 [MIT + NO CLAUDE License（MITNC-1.0）](https://github.com/the-shop/mitnc/blob/main/LICENSE)。实际适用范围以各版本随附的许可文件和权利声明为准。此前已发布版本的许可不变，第三方材料继续适用各自的许可。本公告本身不改变当前版本的许可。

Starting with the next formal release, original material that JIAYU STUDIO owns and is authorized to license will default to [MITNC-1.0](https://github.com/the-shop/mitnc/blob/main/LICENSE). The license and notices shipped with each release define its scope. Prior releases and third-party material retain their existing licenses. This notice does not relicense the current version.
