# 哆啦中枢公开版，从发出第一条消息开始

一个窗口用来配置和观察，另一个窗口用来跟模型对话。用一句「把苹果、面包和牛奶整理成购物清单」走完整条路，接着就能找到每个模块的代码，以及适合自己动手的小练习。

[返回发布预览](index.html)

## 三分钟理解整条链路

```text
你的问题 + 当前工作区规则 + 本轮可用工具
                   │
              Codex Side
                   │ 本机令牌
              本机 Bridge ──── 调用回执 ──── 浮窗和用量
                   │ 渠道 API Key
              你选的模型服务
                   │ 文字、工具请求、结束状态
                   └──── 回到 Side，显示并保存到它自己的历史
```

1. **你在 Side 输入问题。** Codex 读取此工作区适用的 `AGENTS.md` 和当前启用的扩展。`AGENTS.md` 像贴在书桌上的工作规则，换一张桌子可以贴一份自己的。
2. **Side 把这轮要用的东西交给 Bridge。** Side 用本机令牌证明自己是获准连接的客户端。Bridge 按模型 ID 找到供应商地址，用该渠道的 API Key 向供应商发请求。
3. **模型可以边想边送回来。** 供应商可能每次只发一点文字，这叫流式响应。如果它请求执行工具，Codex 根据自己的权限运行工具，然后把结果交回模型。若回答断在半路，界面应标出中断，已经收到的文字仍有用。
4. **Side 显示回答，仪表显示事件。** 会话存进 Side 的资料目录。另一路回执记录阶段和用量，供浮窗画喷流和曲线。文稿字速随真实输出变化，粒子用自己的时间播完整。

第三方供应商看到的是 Bridge 实际发送的请求，里面可能有这轮已经载入的工作区规则、技能内容、工具说明或用户选中的文件片段。网页保存的 ChatGPT 自定义指令不会由 Bridge 自动从账号下载。给 Side 写自己的规则，请编辑它自己的工作区 `AGENTS.md`。

## 先把第一条消息发出去 {#setup}

1. 安装官方 Codex 桌面应用，然后打开 **Dora Hub Public**。公开版面向拥有自己的渠道和扩展的使用者，初次 MCP 与 Skills 清单均为空。
2. 进入 **API 渠道**。新增供应商地址、API Key 和模型 ID，并选择该服务支持的接口。Code Plan 菜单可打开相应平台官网，也可以在浏览器管理订阅或创建 Key。
3. 在 **API 本地网关 → 发布模型** 勾选渠道模型。Side 根据这张清单列出它能用的对话模型。
4. 进入 **Codex Side → 用 Bridge 打开 Codex Side**。首次窗口出现工作区信任提示时，核对它指向公开版的 `Workspace - Side`。在 Side 模型菜单选中刚发布的模型，发送一句合成测试文字。
5. 确认窗口出现完整文字，再打开额度浮窗看一条线路。使用第三方模型时可以跳过 ChatGPT 登录，费用由所选 API 渠道计入。要先练手且免上游费用，可用本文后面的回环冒烟测试。

### 选账号、套餐或 API

| 服务 | 凭据与入口 |
| --- | --- |
| ChatGPT / Codex | 在官方 Codex 登录 ChatGPT 账号。符合条件的订阅可以直接使用其中的 Codex 额度。[登录 ChatGPT](https://chatgpt.com/auth/login) |
| 阶跃星辰 Step Plan | 使用对应地区的套餐 Key 和套餐地址。[国内站](https://platform.stepfun.com/step-plan) · [国际站](https://platform.stepfun.ai/step-plan) |
| MiniMax M Plan | 使用对应地区的套餐 Key 和模型服务地址。[国内站](https://platform.minimax.cn/console/plan) · [国际站](https://platform.minimax.io/console/plan) |
| 智谱 GLM Coding Plan | 使用智谱套餐凭据与对应协议的套餐地址。[套餐与额度](https://bigmodel.cn/coding-plan/personal/usage) |
| DeepSeek | 使用 DeepSeek 开放平台 API Key，服务地址为 `https://api.deepseek.com`，用量在供应商按量计费。在「API 渠道」保存 Key 后刷新模型目录。[API Key](https://platform.deepseek.com/api_keys) · [官方接口文档](https://api-docs.deepseek.com/zh-cn/) |

官方主窗口和 Codex Side 可以同时打开。用套餐 Key 或 API Key 的模型在「API 本地网关」发布后，由 Side 选择。

## 各个模块怎么用、里面怎么搭

### 1. 控制台、首页和 Code Plan

**把它当成遥控面板。** 左边选功能，右边改设置。首页最多摆七行用量，布局可以拖动。打开 Code Plan 相当于点保存好的平台官网书签。网页登录会话由浏览器保存，Bridge 的 Key 在「API 渠道」配置。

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

### 2. Codex Side、工作区和独立资料

**像在一张新书桌上打开同一套工具。** 官方桌面程序可以同时有多个窗口，Side 为自己指定桌面资料目录、Codex 配置目录和工作区。公开版的根目录为 `~/Library/Application Support/Dora Hub Public/`。主客户端用 `home/.codex`，Side 用 `Side/home/.codex`，会话工程用 `Workspace - Side/`。公开版第一次创建的 `AGENTS.md` 是空的。两套窗口仍使用当前 macOS 用户的文件权限。

**从代码看。** `PublicEdition.swift` 定义资料根目录，`CodexSide.swift` 创建目录、准备连接配置和本机令牌，并复用已经打开的 Side 窗口。练习时先用两个临时目录启动两个本地进程，分别写自己的 `history.json`。第二个进程只应看到自己的记录。[公开版资料根](../Sources/PublicEdition.swift) · [Side 启动器](../Sources/CodexSide.swift)

### 3. Bridge、API 本地网关和模型目录

**Bridge 是翻译台。** 一个模型在菜单上有友好的名字，接口接收的是模型 ID。Bridge 根据 ID 找供应商，核对令牌再用渠道 Key 请求模型。不同服务发送流的格式可能不同。`finish_reason` 是 Chat Completions 里上游说明回复为何结束的字段，`[DONE]` 是流结束标记。解析需要等到一个完整消息帧，即使最后一帧到达时缺少换行。

**网关是另一个本机供应窗口。** 在「发布模型」勾好目录后，需要给其他本机客户端调用时，再按网关页显示的地址和网关令牌配置它们。Side 也用这份选择决定可显示的模型，但它走自己的本机桥和令牌。

**从代码看。** `APIBridge.swift` 接收请求并选择路径，`TeamAPITransport.swift` 负责渠道传输，`ChatStream.swift` 读取 Chat Completions 的流，`TeamGatewaySettings.swift` 改变发布目录。练习用一个只在本机监听的服务返回固定的 `hello`，再逐步加令牌、两个模型 ID 和两个先后到达的响应帧。最后尝试让第二帧没有换行，验证仍能完成。[桥](../Sources/APIBridge.swift) · [渠道传输](../Sources/TeamAPITransport.swift) · [流解析](../Sources/ChatStream.swift) · [模型发布规则](../Sources/TeamGatewaySettings.swift)

### 4. 本地模型、权重与推理工具

**权重像一份用来回答的超大资料本，运行时负责读它。** 到「本地模型」看模型是否已下载、校验和是否正确、是否已加载。可选择本机的 `llama-server` 或 LM Studio 的 `lms`。下载成功表示文件到齐，加载成功表示相应的运行时已经准备好做推理。公开版起始提供下载项目的目录，模型权重由使用者按需下载。

**从代码看。** Swift 页面把用户动作交给 Python，`dora_models.py` 负责查看权重、下载进度和本机工具。`signal_local.py` 是本地审核推理的一部分。初学练习可用一个几 KB 文件模拟权重，显示文件缺失、已下载、校验失败，再用一个假运行时表示已加载。[本地模型页](../Sources/DoraLocalModelsView.swift) · [模型管理](../Review/dora_models.py) · [本地推理](../Review/signal_local.py)

### 5. 审核路由、任务和回执

**像把作业交给负责的审阅人。** 先说明目标、要检查的资源和成功条件，再选择运行方式、角色、模型与工具。预检通过后才按该任务约定执行。线上、混合、离线的差别在于本次任务可以用到什么模型和资源。回执用来追踪哪一步做了什么。

**从代码看。** 审核页面调用 `ReviewRPC.swift`，Python 的 `reviewctl.py`、`signal_engine.py` 和 `store.py` 分别提供命令入口、执行流程和状态存储。练习用一个 JSON 文件描述任务和资源，先只实现“等待、执行、完成”三个状态，再加策略选择和可追踪的回执。[审核页面](../Sources/SignalReviewStudio.swift) · [审核调用](../Sources/ReviewRPC.swift) · [执行流程](../Review/signal_engine.py) · [状态](../Review/store.py)

### 6. MCP 和 Skills

**MCP 提供工具，Skill 提供做法。** 例如 MCP 返回一段音频测出来的时长，Skill 可以写明先核对文件名、再执行时长工具、最后按分秒整理。同一个 Skill 可以写下很多步骤，只有已配置且获准运行的工具才能执行。打开「MCP 与 Skills」，先选择主客户端或 Side，再导入 MCP JSON 或含 `SKILL.md` 的文件夹，重新打开对应客户端应用更新。导入到 Side 的条目从 Side 查看。

**从代码看。** `DoraMCPView.swift` 接收用户选择，`MCP/broker.py` 把配置写到那个客户端的 `config.toml`，或复制技能文件夹。MCP 支持 stdio 和可流式 HTTP 两类连接。stdio 的小工具可从标准输入读请求、在标准输出回一条 JSON；Skill 可以先用一句简单的整理要求体验。[扩展页面](../Sources/DoraMCPView.swift) · [导入实现](../MCP/broker.py) · [可复跑验收](../Tests/extensions.py)

### 7. OpenViking、连接和记忆

**像一册可以检索的参考笔记。** 新安装是空连接。需要时在「OpenViking」导入自己的本机连接配置。可选 HTTP 日志用于 性能与调用仪表 统计调用，启停管理可另选 LaunchAgent。自动读写和第三方模型记忆召回默认关闭。启用之后，符合配置的当前任务可以检索既有资料，并按规则保存新条目。

**从代码看。** `DoraVikingView.swift` 负责连接和管理，`signal_memory.py`、`signal_memory_auto.py` 管理检索与自动记忆，`SignalMemoryBridge.swift` 判断何时把检索结果加入请求。练习可用本机临时服务先返回一条模拟笔记，依次测试未连接、已连、允许检索、切换连接四个状态。[连接界面](../Sources/DoraVikingView.swift) · [记忆入口](../Review/signal_memory.py) · [请求上下文](../Sources/SignalMemoryBridge.swift) · [连接验收](../Tests/public_openviking.py)

### 8. 用量、性能与调用仪表 和迷你 Westworld

**仪表读取已经观测到的数据。** 用量页看记录的 Tokens 与额度。CPU、内存等卡片读本机状态。MCP 统计公开版主客户端及 Side 的工具回执，OpenViking 调用数取决于选用的日志。一个操作可能对应多个回执。Westworld 把请求、回复与工具活动画成粒子，沿着会话各自的通道飞向目标。

**从代码看。** 浮窗读到新事件时，给每个喷流保存一份飞行路径和发射时间。绘图只用“现在时间减去发射时间”计算粒子位置。对话结束后只停止补发，已经在空中的粒子还有自己的落点、尾迹和消散时间。流式传输如果持续很久，该线路会按节奏发新的一束，已有粒子不回到起点。练习先在画布上给两个端点，给粒子发射时间、抵达时间和尾迹长度。分别模拟 80 毫秒就结束的请求和 5 秒流式请求，观察两种情况下粒子是否都到站。[事件转动画信号](../Sources/TeamEmbeddedWestworld.swift) · [粒子与生命周期](../Sources/TeamActivityJet.swift) · [画布和补发](../Sources/TeamActivityFlow.swift) · [调用统计](../Sources/DoraCallActivity.swift)

### 9. Mac App、Logo 和安装包

**把程序装进带说明的盒子。** `.app` 目录包含可执行文件、图片和写着版本的 `Info.plist`。`.icns` 给 Finder、Dock 及系统不同尺寸使用。PNG 给控制台使用。发布预览也直接引用同一份控制台 PNG。DMG 是装着 `.app` 的磁盘映像，可以拖放安装。源码 ZIP 用来查看或重新编译，里面只放代码、构建说明、品牌与文档等项目文件。

**从代码看。** `Scripts/build.sh` 编译 Swift 主程序、桥和辅助程序，复制 Python 模块与资源，再从内往外签名。`Scripts/package-dmg.sh` 生成安装包，`Scripts/distribute.py` 生成源码包。练习时只换一张 Logo，观察构建后的 `Contents/Resources/`。核验必须同时看图标文件、系统显示和应用内标识。[版本表](../Resources/Info.plist) · [构建](../Scripts/build.sh) · [安装包](../Scripts/package-dmg.sh) · [源码归档](../Scripts/distribute.py)

## 在自己的 Mac 上构建与验收 {#build}

安装 Apple 独立命令行工具及 Python 3。构建在 macOS 上运行。额外安装的官方 Codex 桌面程序用于 Side 实测，本地模型需要相应推理工具和权重。公开版安装包面向 Apple Silicon、macOS 14 或以上，使用本机签名，尚未经 Apple 公证。若系统拦截来源不明的安装包，可以从可信的源码重新构建。

解开源码包后，在终端进入含有 `Scripts/` 的目录，依次运行。

```sh
bash Scripts/build.sh
open '.build/Dora Hub Public.app'
python3 Tests/smoke.py '.build/Dora Hub Public.app'
python3 Tests/smoke.py '.build/Dora Hub Public.app' --desktop
python3 Tests/extensions.py
python3 Tests/public_openviking.py
```

第一条把程序组装到 `.build/`。冒烟测试用本机模拟上游给桥发一个请求。`--desktop` 还会启动临时官方桌面并核对 Side、真实工具回传与历史。这些测试用自己的临时资料和回环网络，不需要填真实 API Key。扩展测试可加 `--codex` 加上官方 CLI 路径，验证官方运行时实际发现和加载的条目。

需要生成本机安装包和源码包时，可以运行：

```sh
bash Scripts/package-dmg.sh '.build/Dora Hub Public.app' /tmp/DoraHubPublic.dmg
python3 Scripts/distribute.py /tmp/DoraHubPublic-source.zip
```

修改说明文档时编辑 `Docs/ELI5.md`。更新阅读版时，在另装 Pandoc 的环境运行 `bash Scripts/render-guide.sh`。App 的构建过程不依赖 Pandoc。

## 遇到问题先看哪里

| 看见的情况 | 先查什么 |
| --- | --- |
| Side 里没有所选模型 | 「API 渠道」的地址、模型 ID、接口和 Key 是否齐全，「API 本地网关」是否勾选发布该模型 |
| 供应商网页可以登录，消息仍报错 | 查询渠道请求回执中的状态码。`401` 通常先核 Key 与地址，`429` 再查供应商额度或限流 |
| 回答显示到一半 | 先查桥记录的 HTTP 状态和流结束类型。终止回执不完整时，保留已有文字，等确认后再由原对话继续 |
| MCP 或 Skill 导入后找不到 | 确认当前使用的是公开版主客户端或公开版 Side 中你刚选择的那一套，再重新打开该客户端 |
| OpenViking 一直是空 | 确认显式导入了自己的连接。观察调用计数还需要对应日志，开启自动读写也有独立开关 |
| 本地模型已下载但不能回答 | 确认运行时、所选模型格式及加载状态。用小权重先测试一条短请求 |

## 从空项目学会搭建的顺序

1. **画一张能显示状态的窗口。** 用写死的事件测试导航和空列表，确认每个按钮都有明确效果。
2. **让一个本机请求往返。** 先固定回答，再增加令牌、模型 ID、流式分段和断流处理。
3. **为两个窗口分开保存。** 先验证对话和配置互不可见，再接独立的工具与技能加载。
4. **把执行状态送回界面。** 先记录请求、完成、失败，再让仪表根据回执计数。粒子时间单独推进直到抵达端口。
5. **最后加复杂模块。** 先接只读的本地模型状态，再接审核、记忆和可选工具。每新增一个连接都能用本机模拟服务先验收。
6. **打包并从成品重来一次。** 从空目录解压源码、运行编译、打开生成的应用，再从 DMG 读回 App 版本和图标。先做一次短消息和一次长响应，观察报告与画面。
