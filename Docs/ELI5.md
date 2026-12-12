# 哆啦中枢公开版，从发出第一条消息开始

先选你要完成的事。可以在官方 Codex 窗口内切换账号，可以把其他 AI Plan 接给多开 Codex，也可以把已配置的渠道模型发布给同一台 Mac 上的其他 Agent。

[返回首页](index.html)

## 快速开始 {#setup}

安装官方 Codex 桌面应用后打开 Dora Hub Public。账号和云端渠道配置使用 Online 或 Hybrid 模式。首次安装时，MCP 与 Skills 清单为空。

### 像选模型一样切换官方 Codex 账号 {#official-accounts}

1. 打开哆啦中枢的「账号管理」。如果官方 Codex 已登录，可从账号管理菜单选「保存当前官方登录」。
2. 在同一菜单选择「添加官方账号…」，为要添加的账号填一个备注，再用「网页登录」或「设备码登录」在 OpenAI 的官方授权页登录。按需重复添加。
3. 从哆啦中枢点「用 Team 启动 Codex」。在打开的官方 Codex 窗口里展开模型菜单。主账号的可用模型可按原模型名显示，其余账号的固定线路以「账号标签·模型」显示。
4. 选择账号对应的模型后发送下一条消息。当前会话可以继续，下一轮请求使用这次选定账号的模型权限和订阅额度。发出下一条消息前，也可以再切回另一个账号。模型可用范围以所选账号权限为准。

如果你想让同一模型按账号顺序轮换，可在「Auto 账号顺序…」配置参与账号。明确选中某个账号标签时，该线路固定使用所选账号。

### 接入其他 AI Plan {#ai-plans}

| 服务 | 需要准备 |
| --- | --- |
| 阶跃星辰 Step Plan | 对应地区的套餐 Key 和套餐地址。[国内站](https://platform.stepfun.com/step-plan) · [国际站](https://platform.stepfun.ai/step-plan) |
| MiniMax M Plan | 对应地区的套餐 Key 和模型服务地址。[国内站](https://platform.minimax.cn/console/plan) · [国际站](https://platform.minimax.io/console/plan) |
| 智谱 GLM Coding Plan | 智谱套餐 Key 和所选协议对应的套餐地址。[套餐与额度](https://bigmodel.cn/coding-plan/personal/usage) |

1. 在供应商官网获取套餐 Key、接口地址和有权使用的模型 ID。网关页面的「Code Plan 登录」可打开供应商官网。
2. 在哆啦中枢的「API 渠道」选对应渠道或「新增 API」。填入套餐地址与 Key，选择渠道支持的接口，保存后刷新或手动添加模型。
3. 在「API 本地网关 → 发布模型」勾选要用的模型。接着可打开[多开 Codex](#multi-codex)，或把同一份已发布的渠道模型[接给本机 Agent](#local-gateway)。

DeepSeek 可作为独立的官方按量 API 渠道。使用官网申请的 API Key，地址为 `https://api.deepseek.com`，费用由 DeepSeek 按用量结算。[申请 API Key](https://platform.deepseek.com/api_keys) · [DeepSeek 接口文档](https://api-docs.deepseek.com/zh-cn/)

### 把本地网关接给其他 Agent {#local-gateway}

1. 在哆啦中枢的「API 本地网关」勾选「发布模型」里所需的渠道模型，并打开「允许本机 Agent 接入」。等待状态显示「运行中」。
2. 点「复制 Base URL」和「复制本机密钥」。网关默认使用 `http://127.0.0.1:17649/v1`。地址和密钥以应用当下显示的为准。
3. 在**同一台 Mac** 上的 Agent 添加自定义 API 供应商。把网关地址填到 Base URL，把本机网关专用密钥填到 API Key。选择该模型和客户端都支持的接口，例如 OpenAI Chat Completions。
4. 刷新客户端的模型列表。当它请求 `GET /v1/models` 时，网关列出已发布的模型。若要手动添加，使用列表中的完整模型 ID，然后在客户端选择该模型发送一句测试消息。测试对话依所选渠道计入用量。

网关只在本机回环地址监听，导出的是你在「发布模型」勾选的渠道模型。官方 Codex 账号线路供官方 Codex 窗口内选择。Agent 使用网关专用密钥，哆啦中枢在本机保存并使用上游渠道密钥。

### 打开多开 Codex {#multi-codex}

1. 先在「API 本地网关 → 发布模型」勾选所需的渠道模型。
2. 入口在侧栏的「Codex Side」，打开后点「用 Bridge 打开 Codex Side」。首次遇到工作区信任提示时，核对其指向公开版的 `Workspace - Side`。
3. 在新窗口的模型菜单选中刚发布的对话模型并发一条消息。多开 Codex 可与已登录的官方主窗口同时运行，并各自保存会话和工作区配置。

## 看懂 4.0 的请求记录 {#receipts}

按 **⌘K** 搜索功能。**⌘1 到 ⌘4** 分别打开概览、请求记录、额度管理和用量情况。小窗口点左上角切换侧栏。

1. 在「概览」选择最近 20、50 或 100 条请求，比较主 Bridge 里官方账号与第三方 API 的完成率和首响中位数。多开 Codex 的独立 Bridge、本地网关和离线模型有各自的运行状态。
2. 点一条异常定位到回执，或在「请求记录」按 **⌘F** 查找渠道、模型和 HTTP 状态码。展开后可查看首响、耗时、用量及可用的脱敏字段。
3. 分享问题时，先核对复制的诊断摘要。摘要会排除会话正文、账号和凭据。定位上游问题时，可把供应商给出的请求 ID 提供给该服务的支持团队。

**为什么 200 还可能中断？** 想象店家接受了订单，货物分批到达。HTTP 200 表示请求已被接受，首响是从发起到开始回传的时间。第一段可能只有角色信息，收到结束信号以后才能确认货物已收齐。已经输出部分内容或涉及工具操作时，遇到中断先检查执行结果，避免重复执行。

**怎样读圆环？** 圆环表示状态在样本中的占比，短折线按请求先后分组。假如 5 条记录中有 3 条完成、1 条失败、1 条仍在运行，完成率就是 3 ÷ 4 = 75%。计算时只取完成、中断和失败，每个状态单独计数。将有完整时间的首响排序，取中间的数，就得到首响中位数。

**程序怎样画出这页？** [RouteState.swift](../Sources/RouteState.swift) 把同一请求的状态更新到同一条回执。[RoutePanel.swift](../Sources/RoutePanel.swift) 在后台读取，文件没有变化时复用已解析的数据。20 秒没有收到新心跳，过期的运行提示会收起。[DoraOverview.swift](../Sources/DoraOverview.swift) 分组统计，[DoraActivity.swift](../Sources/DoraActivity.swift) 根据请求编号展开对应记录。查看记录不发起新的模型请求。

## 一条消息经过哪里 {#三分钟理解整条链路}

```text
你的问题 + 当前工作区规则 + 本轮可用工具
                   │
              多开 Codex
                   │ 本机令牌
              本机 Bridge ──── 调用回执 ──── 浮窗和用量
                   │ 渠道 API Key
              你选的模型服务
                   │ 文字、工具请求、结束状态
                   └──── 回到多开 Codex 的会话
```

1. **多开 Codex 读取本轮的工作区配置。** 当前的 `AGENTS.md` 和启用的扩展会为本轮请求提供上下文。
2. **Bridge 找到所选模型的服务地址。** 多开 Codex 先用本机令牌连接 Bridge。Bridge 根据模型 ID 找到供应商，用该渠道的 API Key 发出请求。
3. **模型逐段返回文字。** 供应商可以把答案分成小段发送，这叫流式响应。如果模型提出工具请求，Codex 按当前权限处理。
4. **会话与浮窗分别更新。** 回复存进多开 Codex 的资料目录。调用回执记录阶段和用量，供浮窗呈现喷流和曲线。

第三方供应商收到的是 Bridge 发出的实际请求，其中可能包含本轮载入的工作区规则、工具说明和已选文件片段。网页版 ChatGPT 的自定义指令由该产品账户管理。给多开 Codex 写自己的规则，请编辑该工作区的 `AGENTS.md`。

## 各个模块怎么用、里面怎么搭

### 1. 控制台、首页和 Code Plan

**把它当成遥控面板。** 左边选功能，右边改设置。额度管理最多摆七行用量，布局可以拖动。打开 Code Plan 相当于点保存好的平台官网书签。网页登录会话由浏览器保存，Bridge 的 Key 在「API 渠道」配置。

**从代码看。** `TeamEntry.swift` 是启动入口。`SignalConsole.swift` 装配导航和窗口，`HomeLayout.swift` 负责额度布局，`CodePlanPortal.swift` 保存渠道地址与官网入口的对应关系。练习时可以先做一个只有两页的 SwiftUI 侧栏，再加一个打开固定网址的按钮。先让切页和链接可用，再接账户读数。[启动](../Sources/TeamEntry.swift) · [控制台](../Sources/SignalConsole.swift) · [首页布局](../Sources/HomeLayout.swift) · [登录链接目录](../Sources/CodePlanPortal.swift)

#### 切换外观 {#skins}

主控制台点右上角调色板。原启动器在侧边栏打开，再用顶栏「皮肤」菜单。两处共享保存在本机的外观偏好。默认是 Dora 轨道玻璃。

| 皮肤 | 入口 | 视觉特征 |
| --- | --- | --- |
| Dora 轨道玻璃 | 主控制台和原启动器 | 蓝紫玻璃质感，冷色轮廓和金色点缀。 |
| SIGNAL 新拟态 | 主控制台和原启动器 | 随系统浅色或深色显示，使用柔和的立体层次。 |
| 深蓝新拟态 | 主控制台和原启动器 | 深蓝界面搭配蓝色高亮。 |
| 黑橙新拟态 | 主控制台和原启动器 | 黑色背景搭配橙色选中状态。 |
| 石墨珊瑚 | 主控制台和原启动器 | 石墨灰背景搭配珊瑚色强调。 |
| 仪表蓝 | 原启动器 | 仪表盘风格，控制面板采用刻度与金属边缘。 |
| 马克笔 | 原启动器 | 纸面底纹与手绘线条。 |

**从代码看。** `TeamSkinPicker` 只保存一个皮肤 ID。各个界面通过 SwiftUI 环境读取同一个 ID，换用对应的颜色、背景和按钮材质。可以把它想成一套家具换外套，按钮仍在原来的位置。[外观定义](../Sources/TeamStyle.swift)

### 2. 多开 Codex、工作区和独立资料 {#codex-side工作区和独立资料}

**像在一张新书桌上打开同一套工具。** 官方桌面程序可以同时有多个窗口，多开 Codex 有自己的桌面资料目录、Codex 配置目录和工作区。公开版的根目录为 `~/Library/Application Support/Dora Hub Public/`。主客户端用 `home/.codex`，多开 Codex 用 `Side/home/.codex`，会话工程用 `Workspace - Side/`。公开版第一次创建的 `AGENTS.md` 是空的。两套窗口仍使用当前 macOS 用户的文件权限。

**从代码看。** `PublicEdition.swift` 定义资料根目录，`CodexSide.swift` 创建目录、准备连接配置和本机令牌，并复用已经打开的多开 Codex 窗口。练习时先用两个临时目录启动两个本地进程，分别写自己的 `history.json`。第二个进程只应看到自己的记录。[公开版资料根](../Sources/PublicEdition.swift) · [多开 Codex 启动器](../Sources/CodexSide.swift)

### 3. Bridge、API 本地网关和模型目录

**Bridge 是翻译台。** 一个模型在菜单上有友好的名字，接口接收的是模型 ID。Bridge 根据 ID 找供应商，核对令牌再用渠道 Key 请求模型。不同服务发送流的格式可能不同。`finish_reason` 是 Chat Completions 里上游说明回复为何结束的字段，`[DONE]` 是流结束标记。解析需要等到一个完整消息帧，即使最后一帧到达时缺少换行。

**网关是另一个本机供应窗口。** 在「发布模型」勾好目录后，需要给其他本机客户端调用时，再按网关页显示的地址和网关令牌配置它们。多开 Codex 也按这份发布清单显示渠道模型，并通过自己专用的本机桥和令牌连接。

**从代码看。** `APIBridge.swift` 接收请求并选择路径，`TeamAPITransport.swift` 负责渠道传输，`ChatStream.swift` 读取 Chat Completions 的流，`TeamGatewaySettings.swift` 改变发布目录。练习用一个只在本机监听的服务返回固定的 `hello`，再逐步加令牌、两个模型 ID 和两个先后到达的响应帧。最后尝试让第二帧没有换行，验证仍能完成。[桥](../Sources/APIBridge.swift) · [渠道传输](../Sources/TeamAPITransport.swift) · [流解析](../Sources/ChatStream.swift) · [模型发布规则](../Sources/TeamGatewaySettings.swift)

### 4. 本地模型、权重与推理工具

**权重像一份用来回答的超大资料本，运行时负责读它。** 到「本地模型」看模型是否已下载、校验和是否正确、是否已加载。可选择本机的 `llama-server` 或 LM Studio 的 `lms`。下载成功表示文件到齐，加载成功表示相应的运行时已经准备好做推理。公开版起始提供下载项目的目录，模型权重由使用者按需下载。

**从代码看。** Swift 页面把用户动作交给 Python，`dora_models.py` 负责查看权重、下载进度和本机工具。`signal_local.py` 是本地审核推理的一部分。初学练习可用一个几 KB 文件模拟权重，显示文件缺失、已下载、校验失败，再用一个假运行时表示已加载。[本地模型页](../Sources/DoraLocalModelsView.swift) · [模型管理](../Review/dora_models.py) · [本地推理](../Review/signal_local.py)

### 5. 审核路由、任务和回执

**像把作业交给负责的审阅人。** 先说明目标、要检查的资源和成功条件，再选择运行方式、角色、模型与工具。预检通过后才按该任务约定执行。线上、混合、离线的差别在于本次任务可以用到什么模型和资源。回执用来追踪哪一步做了什么。

**从代码看。** 审核页面调用 `ReviewRPC.swift`，Python 的 `reviewctl.py`、`signal_engine.py` 和 `store.py` 分别提供命令入口、执行流程和状态存储。练习用一个 JSON 文件描述任务和资源，先只实现“等待、执行、完成”三个状态，再加策略选择和可追踪的回执。[审核页面](../Sources/SignalReviewStudio.swift) · [审核调用](../Sources/ReviewRPC.swift) · [执行流程](../Review/signal_engine.py) · [状态](../Review/store.py)

### 6. MCP 和 Skills

**MCP 提供工具，Skill 提供做法。** 例如 MCP 返回一段音频测出来的时长，Skill 可以写明先核对文件名、再执行时长工具、最后按分秒整理。同一个 Skill 可以写下很多步骤，只有已配置且获准运行的工具才能执行。打开「MCP 与 Skills」，先选择主客户端或多开 Codex，再导入 MCP JSON 或含 `SKILL.md` 的文件夹，重新打开对应客户端应用更新。导入多开 Codex 的条目会在对应窗口加载。

**从代码看。** `DoraMCPView.swift` 接收用户选择，`MCP/broker.py` 把配置写到那个客户端的 `config.toml`，或复制技能文件夹。MCP 支持 stdio 和可流式 HTTP 两类连接。stdio 的小工具可从标准输入读请求、在标准输出回一条 JSON；Skill 可以先用一句简单的整理要求体验。[扩展页面](../Sources/DoraMCPView.swift) · [导入实现](../MCP/broker.py) · [可复跑验收](../Tests/extensions.py)

### 7. OpenViking、连接和记忆

**像一册可以检索的参考笔记。** 新安装是空连接。需要时在「OpenViking」导入自己的本机连接配置。可选 HTTP 日志用于 性能与调用仪表 统计调用，启停管理可另选 LaunchAgent。自动读写和第三方模型记忆召回默认关闭。启用之后，符合配置的当前任务可以检索既有资料，并按规则保存新条目。

**从代码看。** `DoraVikingView.swift` 负责连接和管理，`signal_memory.py`、`signal_memory_auto.py` 管理检索与自动记忆，`SignalMemoryBridge.swift` 判断何时把检索结果加入请求。练习可用本机临时服务先返回一条模拟笔记，依次测试未连接、已连、允许检索、切换连接四个状态。[连接界面](../Sources/DoraVikingView.swift) · [记忆入口](../Review/signal_memory.py) · [请求上下文](../Sources/SignalMemoryBridge.swift) · [连接验收](../Tests/public_openviking.py)

### 8. 用量、性能与调用仪表 和迷你 Westworld

**仪表读取已经观测到的数据。** 用量页看记录的 Tokens 与额度。CPU、内存等卡片读本机状态。MCP 统计公开版主客户端及多开 Codex 的工具回执，OpenViking 调用数取决于选用的日志。一个操作可能对应多个回执。Westworld 把请求、回复与工具活动画成粒子，沿着会话各自的通道飞向目标。

**从代码看。** 浮窗读到新事件时，给每个喷流保存一份飞行路径和发射时间。绘图只用“现在时间减去发射时间”计算粒子位置。对话结束后只停止补发，已经在空中的粒子还有自己的落点、尾迹和消散时间。流式传输如果持续很久，该线路会按节奏发新的一束，已有粒子不回到起点。练习先在画布上给两个端点，给粒子发射时间、抵达时间和尾迹长度。分别模拟 80 毫秒就结束的请求和 5 秒流式请求，观察两种情况下粒子是否都到站。[事件转动画信号](../Sources/TeamEmbeddedWestworld.swift) · [粒子与生命周期](../Sources/TeamActivityJet.swift) · [画布和补发](../Sources/TeamActivityFlow.swift) · [调用统计](../Sources/DoraCallActivity.swift)

### 9. Mac App、Logo 和安装包

**把程序装进带说明的盒子。** `.app` 目录包含可执行文件、图片和写着版本的 `Info.plist`。`.icns` 给 Finder、Dock 及系统不同尺寸使用。PNG 给控制台使用。发布预览也直接引用同一份控制台 PNG。DMG 是装着 `.app` 的磁盘映像，可以拖放安装。源码 ZIP 用来查看或重新编译，里面只放代码、构建说明、品牌与文档等项目文件。

**从代码看。** `Scripts/build.sh` 编译 Swift 主程序、桥和辅助程序，复制 Python 模块与资源，再从内往外签名。`Scripts/package-dmg.sh` 生成安装包，`Scripts/distribute.py` 生成源码包。练习时只换一张 Logo，观察构建后的 `Contents/Resources/`。核验必须同时看图标文件、系统显示和应用内标识。[版本表](../Resources/Info.plist) · [构建](../Scripts/build.sh) · [安装包](../Scripts/package-dmg.sh) · [源码归档](../Scripts/distribute.py)

## 在自己的 Mac 上构建与验收 {#build}

安装 Apple 独立命令行工具及 Python 3。构建在 macOS 上运行。额外安装的官方 Codex 桌面程序用于多开 Codex 实测，本地模型需要相应推理工具和权重。公开版安装包分别提供 Apple Silicon 与 Intel 版本，均需 macOS 14 或以上，使用本机签名，尚未经 Apple 公证。若系统拦截来源不明的安装包，可以从可信的源码重新构建。

解开源码包后，在终端进入含有 `Scripts/` 的目录，依次运行。

```sh
bash Scripts/build.sh
open '.build/Dora Hub Public.app'
python3 Tests/smoke.py '.build/Dora Hub Public.app'
python3 Tests/smoke.py '.build/Dora Hub Public.app' --desktop
python3 Tests/extensions.py
python3 Tests/public_openviking.py
```

第一条把程序组装到 `.build/`。冒烟测试用本机模拟上游给桥发一个请求。`--desktop` 还会启动临时官方桌面并核对多开 Codex 的工具回传与历史。这些测试用自己的临时资料和回环网络，不需要填真实 API Key。扩展测试可加 `--codex` 加上官方 CLI 路径，验证官方运行时实际发现和加载的条目。

需要生成本机安装包和源码包时，可以运行：

```sh
bash Scripts/package-dmg.sh '.build/Dora Hub Public.app' /tmp/DoraHubPublic.dmg
python3 Scripts/distribute.py /tmp/DoraHubPublic-source.zip
```

修改说明文档时编辑 `Docs/ELI5.md`。更新阅读版时，在另装 Pandoc 的环境运行 `bash Scripts/render-guide.sh`。App 的构建过程不依赖 Pandoc。

## 遇到问题先看哪里

| 看见的情况 | 先查什么 |
| --- | --- |
| 多开 Codex 里没有所选模型 | 「API 渠道」的地址、模型 ID、接口和 Key 是否齐全，「API 本地网关」是否勾选发布该模型 |
| 供应商网页可以登录，消息仍报错 | 查询渠道请求回执中的状态码。`401` 通常先核 Key 与地址，`429` 再查供应商额度或限流 |
| 回答显示到一半 | 先查桥记录的 HTTP 状态和流结束类型。终止回执不完整时，保留已有文字，等确认后再由原对话继续 |
| MCP 或 Skill 导入后找不到 | 确认当前使用的是公开版主客户端或公开版多开 Codex 中你刚选择的那一套，再重新打开该客户端 |
| OpenViking 一直是空 | 确认显式导入了自己的连接。观察调用计数还需要对应日志，开启自动读写也有独立开关 |
| 本地模型已下载但不能回答 | 确认运行时、所选模型格式及加载状态。用小权重先测试一条短请求 |

## 从空项目学会搭建的顺序

1. **画一张能显示状态的窗口。** 用写死的事件测试导航和空列表，确认每个按钮都有明确效果。
2. **让一个本机请求往返。** 先固定回答，再增加令牌、模型 ID、流式分段和断流处理。
3. **为两个窗口分开保存。** 先验证对话和配置互不可见，再接独立的工具与技能加载。
4. **把执行状态送回界面。** 先记录请求、完成、失败，再让仪表根据回执计数。粒子时间单独推进直到抵达端口。
5. **最后加复杂模块。** 先接只读的本地模型状态，再接审核、记忆和可选工具。每新增一个连接都能用本机模拟服务先验收。
6. **打包并从成品重来一次。** 从空目录解压源码、运行编译、打开生成的应用，再从 DMG 读回 App 版本和图标。先做一次短消息和一次长响应，观察报告与画面。
