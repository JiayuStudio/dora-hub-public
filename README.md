<p align="center">
  <img width="96" height="96" src="Resources/Brand/DoraMark.png" alt="哆啦中枢公开版图标">
</p>

# Dora Hub Public · 哆啦中枢公开版

面向 macOS 的原生 AI 控制台。**把你选的模型接入独立的 Codex Side，可与已登录的官方 Codex 窗口同时使用。** 用同一个控制台配置订阅与模型服务，查看调用和用量，管理本地模型、工具和审核任务。

**v1.0.1** · **macOS 14+** · **Apple Silicon**

[项目主页](https://dorahub.jiayustudio.dpdns.org/) · [Releases 与安装包](https://github.com/JiayuStudio/dora-hub-public/releases/tag/v1.0.1) · [零基础使用与构建](Docs/ELI5.md) · [更新日志](CHANGELOG.md) · [问题反馈](https://github.com/JiayuStudio/dora-hub-public/issues)

[![哆啦中枢公开版主控制台，侧边栏提供模型接入、任务与审核、工具和本机管理入口](Website/media/console.png)](Website/media/console.png)

[![90 秒宣传片 · Dora 轨道玻璃](Website/media/trailer.png)](https://dorahub.jiayustudio.dpdns.org/#trailer)

[观看新版宣传片](https://dorahub.jiayustudio.dpdns.org/#trailer) · [从 GitHub 下载 MP4](https://github.com/JiayuStudio/dora-hub-public/releases/download/v1.0.1/Dora-Hub-Public-Trailer.mp4) · [看全部 19 个侧边栏入口](https://dorahub.jiayustudio.dpdns.org/#modules)

## 你能用它做什么

- **两套 Codex 并行。** 正常登录官方 Codex 使用账号的 Codex 权益。也可以启动独立的 Side，用本机 Bridge 选择已发布的第三方模型。Side 有自己的设置、会话、扩展和工作区。
- **用已有订阅、官方 API 或本机运行时。** 将厂商账号管理和渠道配置集中到一个入口。按需选择模型对话，针对本地推理则可管理权重与运行时。
- **在浮窗看发生了什么。** 看 CPU、GPU、内存、磁盘，以及观察到的 MCP、OpenViking 调用和额度。迷你 Westworld 用粒子呈现请求、回复与工具事件，已发射的粒子沿直线到达对应接收口后再消散。
- **为两个客户端分别装工具。** 公开版主客户端和 Side 各有自己的 MCP 与 Skills 清单。可导入自己的工具和工作方法，按需要配置 OpenViking。
- **建立可回看过程的审核任务。** 配置审核角色、权限、策略和模型。在线、混合或离线取决于任务设置，通过状态和回执查看执行过程。

## 外观

主控制台右上角的调色板提供 **Dora 轨道玻璃、SIGNAL 新拟态、深蓝新拟态、黑橙新拟态、石墨珊瑚**。从侧边栏打开「原启动器」，其「皮肤」菜单还提供 **仪表蓝、马克笔**。

[![七套外观预览](Website/media/skins/preview.png)](https://dorahub.jiayustudio.dpdns.org/#skins)

[切换方法与实现原理](https://dorahub.jiayustudio.dpdns.org/ELI5.html#skins)

## 安装

| Release 资产 | 用途 |
| --- | --- |
| `Dora-Hub-Public-1.0.1-arm64.dmg` | Apple Silicon 拖放安装包 |
| `Dora-Hub-Public-1.0.1-source.zip` | 可独立构建的源码归档 |
| `SHA256SUMS.txt` | 安装包与源码归档的 SHA-256 校验清单 |

单独上传的源码 ZIP 提供构建所需的代码、依赖与说明。GitHub 自动生成的 `Source code (zip)` 是版本标签对应的完整仓库快照，含站点素材与本 README 中的界面截图。

从 [v1.0.1](https://github.com/JiayuStudio/dora-hub-public/releases/tag/v1.0.1) 取得相应的文件。若要核验，将校验清单和已下载的资产放在同一目录，运行 `shasum -a 256 -c --ignore-missing SHA256SUMS.txt`。双击 DMG，将 **Dora Hub Public.app** 拖入「应用程序」，弹出磁盘映像，再从「应用程序」打开。

提供的 DMG 面向 Apple Silicon 和 macOS 14 或更高版本。当前构建使用本机临时签名，尚未经 Apple 公证。若系统拦截，建议从可信源码按下文构建。Side 依赖独立安装的官方 Codex 桌面客户端，审核、扩展管理和本地模型管理需要 Python 3，实际离线推理还需要兼容权重与运行时。

## 已有账号和套餐怎么接

| 服务 | 登录或凭据 | 在哪里使用 |
| --- | --- | --- |
| **OpenAI · ChatGPT / Codex** | 在官方 Codex 客户端使用 ChatGPT 账号登录，额度随计划与工作区设置。无需另建 OpenAI API Key。 | 官方 Codex 窗口。[OpenAI 帮助中心](https://help.openai.com/en/articles/11369540-using-codex-with-your-chatgpt-plan) |
| **阶跃星辰 · Step Plan** | 使用对应地区的套餐 Key 和 Step Plan 专用地址。 | 「API 渠道」配置并发布给 Codex Side。[国内站](https://platform.stepfun.com/step-plan) · [国际站](https://platform.stepfun.ai/step-plan) |
| **MiniMax · M Plan** | 使用对应地区 M Plan 的订阅 Key 与套餐服务地址。 | 「API 渠道」配置并发布给 Codex Side。[国内站](https://platform.minimax.cn/console/plan) · [国际站](https://platform.minimax.io/subscribe/coding-plan) |
| **智谱 · GLM Coding Plan** | 使用套餐凭据，并根据选择的协议填写 Coding Plan 的地址。 | 「API 渠道」配置并发布给 Codex Side。[套餐与额度](https://bigmodel.cn/coding-plan/personal/usage) · [智谱配置文档](https://docs.bigmodel.cn/cn/coding-plan/extension/coding-tool-helper) |
| **DeepSeek 官方 API** | 在官方平台创建 API Key，使用 `https://api.deepseek.com`，按调用量计费。可从官方目录选择已开放的模型，例如 `deepseek-flash` 或 `deepseek-v4-pro`。 | 「API 渠道」配置并发布给 Codex Side。[DeepSeek 开放平台](https://platform.deepseek.com/) · [接口文档](https://api-docs.deepseek.com/) · [模型与计费](https://api-docs.deepseek.com/quick_start/pricing/) |

套餐入口打开相应厂商的网页。第三方套餐的模型、权限、服务地区和计费以厂商账号及其实际 API 返回为准。可选协议取决于当前渠道和模型。

## 三步发出第一条消息

1. **配置渠道。** 要使用 Side，先把官方 Codex 桌面客户端装在系统「应用程序」。在 Dora Hub 的「API 渠道」录入供应商地址、Key、接口和模型 ID。登录后的第三方套餐通常会提供自己的接入地址和 Key。
2. **选择发布模型。** 打开「API 本地网关 → 发布模型」，勾选已配置且支持对话的模型。网关页也可为其他本机客户端提供地址和专用令牌。
3. **打开 Side。** 在「Codex Side」点「用 Bridge 打开 Codex Side」，按提示核对并选择独立工作区。打开模型选择，发送一句简短的示例问题。Side 的第三方对话可免登录 ChatGPT，并使用所选渠道的额度或按量计费。再次点启动会复用同一个 Side 实例。

[![运行记录展示 Codex 原生引擎返回的四个演示模型，orbit-code 的流式回执及完成状态](Website/media/codex-proof.png)](Website/media/codex-proof.png)

图中模型目录和回执由官方 Codex app-server 的实际返回绘制。测试通过本机 Bridge 使用合成上游，选中 `orbit-code` 后收到完整流式回复，并观察到两套 Codex 进程。

## 侧边栏功能

| 入口 | 首次使用时在哪里操作 |
| --- | --- |
| **Token Bridge** | 查看账号和渠道额度，把常用项拖入首页。首页最多七项。 |
| **MCP 与 Skills** | 选主客户端或 Side，导入 MCP JSON 或含 `SKILL.md` 的目录，再重开对应客户端。MCP 支持 stdio 和可流式 HTTP。 |
| **OpenViking** | 为需要的实例导入包含 `url` 和 `api_key` 的本机连接。按需选 HTTP 调用日志与自己的 LaunchAgent。 |
| **Codex Side** | 启动独立 Codex 窗口，通过 Bridge 访问已配置并发布的对话模型。 |
| **日志与诊断** | 选主客户端或 Side，查看扩展数量，定位当前客户端的日志目录。 |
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

浮窗卡片读取本机状态、已配置的服务和已观测的调用。MCP 计数依赖客户端回执，OpenViking 计数依赖选定的服务日志。[查看原生粒子回放](https://dorahub.jiayustudio.dpdns.org/#interface) · [查看离线模型界面](Website/media/local.png)

## 工作原理与数据范围

一条消息经过 **Codex Side → 本机 Bridge → 所选模型服务 → Codex Side**。Side 加载当前工作区规则和已启用的工具，Bridge 核验本机令牌，按模型和端点转发请求。支持流式的上游会逐段回传文字、工具请求和结束状态。事件回执供用量、诊断和浮窗显示。

- **各自保存。** 默认资料在 `~/Library/Application Support/Dora Hub Public/`。公开版主客户端使用 `home/.codex` 和 `Desktop/`，Side 使用 `Side/home/.codex` 和 `Side/Desktop/`。Side 项目位于 `Workspace - Side/`，第一次建立空白的 `AGENTS.md`。两套窗口使用当前 macOS 用户的系统文件权限。
- **各自配置。** 全新资料库首次启动时，账号、模型权重、MCP、Skills 及 OpenViking 连接为空。公开版移除了 AI Passport 设备配对及相关系统权限。
- **按本轮上下文发往模型。** 第三方服务收到本轮实际发出的内容，可能包含已载入的工作区指令、工具说明和用户选用的内容。Side 通过工作区自己的 `AGENTS.md` 加载本机规则。ChatGPT 网页端的账户自定义指令由官方服务管理。渠道凭据保存在用户资料中，请将该目录视为可能包含密钥和会话的私人数据。

| 目录 | 里面有什么 |
| --- | --- |
| [`Sources/`](Sources/) | SwiftUI/AppKit 控制台、Side 启动器、本机 Bridge 和浮窗 |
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
| Side 模型列表为空 | API 地址、模型 ID、协议和凭据齐全后，在「API 本地网关」勾选发布。 |
| 厂商网页能打开，实际请求失败 | 看渠道回执中的 HTTP 状态。常见的 `401` 可先核 Key，`429` 可先核厂商额度和限流。 |
| 扩展导入后看不到 | 查看当前正在用的客户端，选中对应的配置并重新打开它。 |
| 本地权重下载了，仍无回复 | 确认所选运行时已启动、权重格式受支持，并且显示已加载。 |

反馈可附 Dora Hub 和 macOS 版本、受影响的侧边栏入口、复现步骤以及脱敏后的回执。[提交 Issue](https://github.com/JiayuStudio/dora-hub-public/issues/new)

第三方代码、商标和本项目的授权信息见 [第三方组件与授权说明](THIRD_PARTY.md)。
