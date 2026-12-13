# Pigeon

Pigeon 是一个 macOS 原生的 **agentic 终端模拟器**：SwiftUI 外壳 + libghostty（Ghostty 的核心库）作为终端内核。libghostty 负责 VT 解析、PTY、字体渲染（Metal，自带渲染线程）；Swift 层负责窗口、输入事件转发、系统集成，以及 Pigeon 的差异化能力 —— 内置 Agent。

## 产品定位

Pigeon 的特色是"终端自带一个轻量 Agent"。设计边界要牢记：

- **不是** Claude Code / Codex 那种强 Agent 的替代品，不做多步规划、不做大型代码改造。
- 目标是那些"为它专门开一个强 Agent 太重"的日常小任务：看看这个目录里有什么、帮我找某个文件、整理一下这个目录、看看 3000 端口跑的是什么进程、这条报错什么意思……一句话进，一个动作或一句答案出。
- 用户在设置的 Agent Tab 配置 AI Provider（内置 Anthropic/OpenAI/DeepSeek/OpenRouter + 自定义 OpenAI 兼容端点），模型可选、API key 按 Provider 独立存 `~/.config/pigeon/credentials.json`（0600）—— 这套配置就是给内置 Agent 用的。⚠️ 别改回 Keychain：Keychain ACL 绑定代码签名身份，对自编译 app 意味着重编译/更新后反复弹授权框（已踩过）。内置 Provider 的 UUID 是写死的常量，key 按 UUID 索引，UUID 不稳定会让 key 变孤儿。
- 由此推论：实现上优先低延迟、低成本（小模型可用）、单轮或极少轮工具调用；宁可把任务做小做快，不做长链路。

## 架构

```
Sources/Pigeon/
├── App/                     # 入口与全局状态
│   ├── PigeonApp.swift      #   @main（Window scene，hiddenTitleBar，Settings scene，菜单）
│   ├── AppDelegate.swift    #   生命周期、激活策略、外观应用、启动 DriverServer
│   ├── AppSettings.swift    #   Pigeon 外壳设置（标签风格/图标分类/外观/主题色，UserDefaults）
│   ├── AppVariant.swift     #   dev/prod 身份与配置目录（见"开发版与生产版并行"）
│   ├── UserFiles.swift      #   改写用户文件的统一规则（读不了≠空、跟随符号链接、保留权限位、无变化不写）
│   ├── AlertPresenter.swift #   NSAlert：有窗口走 sheet，无窗口从 RunLoop block 跑 runModal
│   ├── OpenWith.swift       #   应用选择框 + 用指定 app 打开（链接菜单与文件浏览器共用）
│   ├── Updater.swift        #   Sparkle 自更新（仅生产版）
│   └── WorkspaceState.swift #   侧边栏宽度/折叠（UserDefaults）
├── Ghostty/                 # libghostty 封装层（不要把 C API 扩散到这层之外）
│   ├── Ghostty.swift        #   命名空间、ghostty_init、修饰键转换、NSEvent → key event
│   ├── GhosttyApp.swift     #   ghostty_app_t 生命周期、runtime 回调、配置读值、reload
│   ├── GhosttyConfigStore.swift # 配置文件管理 + ghostty_config_load_file 加载
│   ├── KernelSettings.swift #   GUI 管理的内核设置（托管块写入 + 热重载）
│   ├── SurfaceView.swift    #   NSView：surface、键盘（含 IME）、鼠标、resize、focus、注入/读回
│   ├── SurfaceSearch.swift  #   读屏：screenTail（屏幕尾部）、搜索用的分块 dump、grid origin
│   ├── SurfaceLinks.swift / TerminalLink.swift / TerminalLinkMenu.swift # ⌘+点击链接
│   ├── ClipboardConfirmation.swift # 剪贴板/OSC 52 确认框
│   ├── SurfaceMirror.swift  #   内核变更流（mirror patch）：输出/resize/resync/快照；Ghostty.version、snapshotFormat
│   ├── RemoteInput.swift    #   手机来的按键/文字/粘贴，走与真实键盘相同的内核路径
│   └── TerminalTheme.swift  #   内置主题目录（bg/fg/16 色 palette）
├── Tabs/
│   ├── TabModel.swift       #   TerminalTab / TabGroup / TabManager
│   ├── TabActivityMonitor.swift / AgentOutline.swift # hook 驱动的 busy/unread + 消息大纲
│   ├── CloseConfirmation.swift # 关 tab/关窗共用的"还有进程"确认
│   └── TabIcon.swift        #   OpenMoji 目录与缓存
├── Workspace/               # 主窗口 UI
│   ├── TerminalView.swift   #   根视图 + 工作区布局 + 窗口透明 + Settings 桥
│   ├── TerminalSurface.swift#   NSViewRepresentable 桥接
│   ├── WindowBridge.swift   #   NSWindow 侧：窗口标题、关窗确认、frame 持久化、resize 吸附
│   ├── Approval/            #   审批横幅：ApprovalBanner（工具）+ QuestionCard（Claude Code 提问）+ PlanCard（计划，排版用 PigeonText）
│   ├── ScrollToBottomButton.swift # "Jump to latest"
│   ├── CursorRegion.swift   #   AppKit cursor rect 版的悬停光标（不用 push/pop）
│   ├── Search/              #   ⌘F：TerminalSearchModel + SearchOverlay（高亮与查找栏）
│   ├── Palette/             #   ⌘K 命令面板、⌘J 文件浏览器（+ PreviewRendering 语法高亮）、⌘L 消息历史
│   ├── Git/                 #   ⌘G Git 面板：GitWorkspace（GitRepoModel）+ GitWorker actor + GitChangesPane/GitGraphView
│   └── Sidebar/
│       ├── TabSidebar.swift #   列表结构 + 拖拽排序/入组 + resize 手柄
│       ├── TabRow.swift     #   行：图标/标题/改名/右键菜单/⌘N 徽标
│       ├── GroupHeaderRow.swift # 组头：折叠/改名/删除
│       └── IconPicker.swift #   图标网格选择器
├── Settings/                # 设置窗口，一 Tab 一文件
│   ├── SettingsView.swift / GeneralSettingsTab / AppearanceSettingsTab
│   ├── TerminalSettingsTab / AgentSettingsTab / MobileSettingsTab（iPhone）/ AdvancedSettingsTab
│   └── APIKeyField / ActivityHooksSection / DecisionModelSection / RemoteControlSection # Agent tab 的分区
├── Agent/
│   ├── AgentServer.swift (+Hooks) # /ask、/confirm（+ /activity、/permission）
│   ├── AgentRuntime.swift   #   顺序工具 loop
│   ├── AgentSettings.swift  #   AI Provider 配置 + /models 拉取（key 在 CredentialsStore.swift）
│   ├── SystemOneSettings.swift # 可选决策模型（TypeSafe Jev）的 key/模型
│   ├── ActivityHooks.swift / ActivityHookScripts.swift / HookConfigFiles.swift # coding agent 钩子安装、上报脚本内容、agent 配置文件解析
│   ├── TabTitleSummarizer.swift / TitleChangeJudge.swift # AI tab 标题 + 是否需要重起标题的判断
│   ├── Tools/               #   内置工具 + argv 策略（CommandOptions/ReadOnlyPolicies/GitPolicy/GitClone/MutationRisk）+ ProcessRunner
│   ├── Model/ / Render/     #   AgentEvent/AgentMessage/ConversationMemory；MarkdownANSIRenderer + TerminalSafeText
│   └── LLM/                 #   ChatStreamClient（生成）、SystemOneClient（类型化判断）
├── Networking/
│   └── LocalHTTP.swift      #   唯一的严格 HTTP/1.1 解析器，AgentServer/DriverServer/ControlServer 共用
├── Remote/                  # 远程控制：pigeon CLI（unix socket）+ 会话记录 + 工具审批
│   ├── RemoteControl.swift  #   开关、socket/CLI 安装、给 bot 的说明
│   ├── ControlServer.swift  #   unix socket HTTP（0600 + 同 uid + 调用者进程树）
│   ├── ControlCommands.swift / ControlText.swift # CLI 命令与文本/JSON 输出
│   ├── AgentSessions.swift  #   按 surface 的对话（prompt/最终回复）、等待状态、事件流
│   ├── PermissionBroker.swift # PermissionRequest hook 挂起的审批
│   ├── InteractiveRequests.swift # AskUserQuestion / ExitPlanMode 的解析与作答（QuestionForm、PlanReview）
│   ├── AgentActions.swift   #   远程控制者（CLI、iPhone）对 agent 会话的动作 + 守卫（send/interrupt/decide，拒绝是类型化值）
│   └── HookReport.swift     #   /activity 负载解析
├── Mirror/
│   └── TerminalBroadcast.swift # 一个 tab 的内核变更流扇出给多个观看者（各自队列 + 各自快照）
├── Mobile/                  # iPhone 链路（见"手机端"）
│   ├── MobileService.swift  #   NWListener + Bonjour、配对码、握手准入、开关
│   ├── MobileLink.swift     #   一台手机的连接：按 tab 的帧流、流控窗口、断线续传
│   ├── MobileIdentity.swift #   Mac 的 X25519 身份与已配对设备（0600 文件）
│   ├── MobileTabFeed.swift  #   推给手机的 tab 列表（变化驱动）
│   ├── MobileAgentFeed.swift #  手机观看的 agent 会话（对话/状态/审批，首次全量之后只推差异）+ 手机的动作
│   └── LocalAddresses.swift #   配对码里的局域网地址提示
├── Automation/
│   ├── DriverServer.swift   #   调试驱动服务（localhost HTTP；只编进 Debug，dev 版 + PIGEON_DRIVER_PORT 才开启）
│   └── DriverServer+{Links,Remote,Titles,Git,Keys,Pointer,Mirror,Mobile}.swift # 按功能拆出的路由（头注释即协议说明）
├── Resources/OpenMoji/      # 56 个图标 PNG
├── Assets.xcassets          # AppIcon
└── Info.plist

patches/                     # 对 vendor/ghostty 的本地补丁（setup.sh 按文件名顺序自动应用，已应用的跳过）
├── ghostty-grid-origin.patch        # 导出 ghostty_surface_grid_origin：真实左/上 padding（point），搜索高亮用
├── ghostty-mirror.patch             # 导出 ghostty_surface_mirror_set/_snapshot：按序的变更流 + 在流中精确位置切的快照
├── ghostty-screen-point-clamp.patch # SCREEN 空间 y 不钳到视口（搜索 scrollback 寻址）
└── ghostty-snapshot-page-capacity.patch # 快照记下页的行容量（record tag 11），恢复出的副本与终端同时裁剪 scrollback
Packages/
├── PigeonLink/              # 手机链路协议（Noise、消息、编解码、传输、Link.Agent），Mac app 与 iPhone app 共用；`swift test` 有单测
│   └── PigeonText                    # 两端共用的文本：VisibleText（控制/格式字符可见化）、MarkdownBlocks、SwiftUI 的 MarkdownDocument
└── PigeonKit/               # 依赖 libghostty-vt 的部分
    ├── PigeonReplica                 # 手机端的终端副本（ReplicaTerminal）+ 屏幕模型（ReplicaScreen）+ 按手机宽度重排（Reflow）
    ├── PigeonPhone                   # 手机侧的链路：MacConnection（连接/流/续传）、MacFinder（发现）、PairedMac
    ├── CheckSupport / mirror-check   # mirror-e2e 的副本：跟随 driver /mirror，与新快照逐格比对
    └── link-check                    # mobile-e2e 的替身手机：跑的就是 PigeonPhone，真 TCP + 真 Noise
ios/                         # iPhone app（独立 xcodegen 工程 ios/project.yml；工程与 ios/build 都 gitignore）
└── Sources/{App,Views,Terminal,Agent}/ # AppModel/MacSession/MacStore/Automation；配对与列表；TerminalView/Canvas/键盘栏；agent tab 的聊天界面
scripts/toolchain.env        # GHOSTTY_TAG / ZIG_VERSION / zig 校验和的唯一出处
tests/unit/                  # scripts/unit-tests 的单测（只编 Foundation 源文件，临时 home）
vendor/                      # 全部 gitignore，由 scripts/setup.sh 重建
├── ghostty/                 # Ghostty 源码，固定 tag（toolchain.env，当前 v1.4.0）+ patches/
│   ├── macos/GhosttyKit.xcframework   # zig 构建产物（静态库 + 头文件）
│   └── zig-pkg/<hash>/        # zig 依赖源码（fetch-ghostty-deps.sh 灌入）
├── ghostty-vt-out/          # scripts/build-ghostty-vt.sh：libghostty-vt xcframework（iOS/模拟器/macOS），给 PigeonKit 用
├── zig-cache/               # zig 全局缓存目录（ZIG_GLOBAL_CACHE_DIR）
└── downloads/               # curl/git 下载的依赖原始文件
```

分层规则：App（全局状态）→ Workspace/Settings（UI）→ Tabs（模型）→ Ghostty（内核封装）。UI 不直接碰 GhosttyKit 的 C API；新功能先想清楚归哪层，单文件超过 ~300 行就该考虑拆。

关键机制：

- **libghostty 自己渲染**。它往 SurfaceView 上挂 CAMetalLayer 并在独立线程画图。Swift 层不调用任何绘制 API，只需要在 resize/scale 变化时调 `ghostty_surface_set_size` / `set_content_scale`（单位是物理像素）。
- **background-opacity 需要 app 配合**：内核渲染层带 alpha，但 NSWindow 必须 isOpaque=false、SwiftUI 铺底色也要乘同样的 opacity（`WindowTransparencyConfigurator`），否则设置了也看不见。
- **配置热重载必须双管齐下**：`ghostty_app_update_config` 只更新 app 级状态，活着的 surface 要逐个调 `ghostty_surface_update_config`，否则字体/颜色改了不生效（Ghostty 官方也是这么做的）。
- **事件循环**：libghostty 的 `wakeup_cb` 可能从任意线程来，必须 dispatch 到主线程再调 `ghostty_app_tick`。所有 action 回调里碰 AppKit 的代码同样要回主线程。
- **回调 userdata 约定**：app 级回调的 userdata 是 `Ghostty.App`，surface 级回调（clipboard、close_surface）的 userdata 是 `SurfaceView`。从 `ghostty_surface_t` 反查视图用 `ghostty_surface_userdata`。
- **键盘**（照抄 Ghostty 官方 keyDown）：先问内核哪些修饰键参与字符翻译（`ghostty_surface_key_translation_mods`，`macos-option-as-alt` 就靠它），用这组修饰键重建事件（没变化时用原事件——韩文输入法需要）再过 `interpretKeyEvents`（走 IME），`consumed_mods` 也按它报；产生的文本挂到 key event 的 `text` 字段再交给 `ghostty_surface_key`。文本按上游规则过滤：单独的控制字符和功能键私用区码点不放进 `text`（交给内核按 key+mods 编码，Kitty 键盘协议才看得到）；输入法在按键过程中提交的文字单独作为 committed text 发，之后只重放方向键；切换键盘布局的键留给输入法；组字中途来的单独控制字符留给 IME。cmd 组合键走 `performKeyEquivalent`，先用 `ghostty_surface_key_is_binding` 探测，不是 binding 就放行给菜单。指针离开视图时报 (-1,-1)（按住键拖拽除外），否则链接 hover 下划线会滞留。
- **配置**：Pigeon 有独立的内核配置 `~/.config/pigeon/config`（Ghostty 格式，首启从 Ghostty 配置导入一次做起点，之后互不影响）。用 `ghostty_config_load_file(config, path)` 直接从指定路径加载（v1.4.0 起是上游正式 API，早期版本由我们的 embedder patch 提供并被上游收编），不碰默认搜索路径，也没有环境变量。改内核让它适配 Pigeon 是正当手段 —— 我们从源码构建，补丁收在 patches/ 下。⚠️ 别退回 HOME/XDG env-swap 方案：Foundation 会缓存 NSSearchPath 结果，AppKit 用真实 HOME 解析过一次后 swap 就失效，表现为"配置隔离时好时坏"。支持热重载：设置里的 Reload 按钮、ghostty 键位 reload_config、驱动 /config/reload 都走 `ghostty_app_update_config`。
- **窗口配色**：hiddenTitleBar + 全窗口铺 `ghostty_config_get("background")` 读出的终端背景色；侧边栏是前景色 6% 透明度的浮层。刻意不用 NavigationSplitView（它的毛玻璃透出的是桌面，和终端色对不上）。
- **Tabs**：每个窗口的 `TabManager` 持有该窗口的 tab 列表（见"多窗口"）；每个 tab 的 SurfaceView 常驻视图树（ZStack + opacity 切换），shell 进程不因切走而中断。ghostty 键位（cmd+T/W、cmd+1-9、cmd+shift+[]）通过 action 回调 → NotificationCenter（`.pigeonNewTab` 等）→ TabManager。close_surface（进程退出）同样走关 tab 路径，最后一个 tab 关掉时关窗口。CLOSE_TAB 的 mode 随关闭请求传递：`close_tab:other` 关本窗口其余 tab、`close_tab:right` 关侧边栏顺序里在它下面的 tab，有进程在跑时合并成一次确认（"Close 2 Tabs?"）。关闭选中 tab 后选侧边栏顺序里下面（否则上面）一个**可见**的 tab，跳过折叠组；只有其余全被折叠时才选最近的并展开它的组。
- **窗口标题只由选中 tab 决定**：所有 tab 的 SurfaceView 都在同一个窗口里，所以 SurfaceView 绝不自己写 `window.title`，由 `WindowBridge` 订阅选中 tab 的 `$title`（去重）写到窗口。⚠️ 别改回 surface 里 `didSet { window?.title = ... }`：后台 tab（Claude Code 等会持续改 OSC 标题）会抢占窗口标题，而且 macOS 26 的 AppKit 每次窗口标题变化都会经 CoreSpotlight 建一次索引（日志 `com.apple.AppKit:WindowTab` "Indexing 1 items"），后台 agent 一多就是每秒一次的系统级 XPC。driver `/state` 的 `windows[].title` 可断言。
- **文本注入有两条通道**：`ghostty_surface_text` 走粘贴路径（bracketed paste，控制字符不会被执行！），`ghostty_surface_key` 走按键编码路径。模拟"按回车"必须用后者 —— DriverServer 的 /input/text vs /input/key 就是这两条。v1.4.0 起多了 `ghostty_surface_paste_text`：和 `_text` 一样是粘贴语义，但会触发粘贴保护（危险内容弹确认）；程序注入（driver/palette/IME）保持用 `_text`，用户剪贴板粘贴走内核 `paste_from_clipboard` 绑定、保护由内核驱动。
- **资源**：app bundle 的 `Contents/Resources/{ghostty,terminfo}` 由 Xcode post-build 脚本从 `vendor/ghostty/zig-out/share/` rsync 过来，libghostty 按 Ghostty.app 的相对布局自动找到（TERM=xterm-ghostty 的 terminfo、shell integration 都在里面）。⚠️ `ghostty_init` 之前必须 unsetenv 启动者终端的会话变量（`Ghostty.swift`：`GHOSTTY_RESOURCES_DIR`、`GHOSTTY_BIN_DIR`、`GHOSTTY_SURFACE_ID`、`TERMINFO`、`PIGEON_AGENT_PORT`、`PIGEON_AGENT_TOKEN`、`PIGEON_SURFACE_ID`）：`open` 会把调用者环境传给新 app，而 dev 版总是从生产 Pigeon 的 tab 里启动——继承来的 `GHOSTTY_RESOURCES_DIR` 优先于 bundle，dev 实例加载的是**生产版**的 shell integration（改 `scripts/pigeon-integration.zsh` 在 dev 里根本不生效，已踩过），PIGEON_* 则会把 shell 指向另一个实例。这些变量都由 libghostty / SurfaceView 按 surface 重新设置。

## 构建

```sh
scripts/setup.sh        # 全新 checkout 一键搞定（克隆、依赖、构建、生成工程）
xcodegen generate       # project.yml 改了之后重新生成 Pigeon.xcodeproj
xcodebuild -project Pigeon.xcodeproj -scheme Pigeon -derivedDataPath build build
open build/Build/Products/Debug/Pigeon.app   # 或从 Xcode 跑
```

⚠️ 命令行构建必须带 `-derivedDataPath build`：pigeonctl launch、eval、e2e 都只认 `build/Build/Products/Debug/` 下的 dev 实例，不带它产物进 `~/Library/Developer/Xcode/DerivedData`，测试会对着旧二进制跑、结果看起来像修复没生效（已踩过）。

只改 Swift 代码时不需要重跑 zig；改了 vendor/ghostty 或升级 tag 才需要 `scripts/build-ghostty.sh`。**只支持 Apple Silicon（arm64）**：project.yml 钉了 `ARCHS: arm64`（不钉的话 Release 默认是 arm64 + x86_64），GhosttyKit 只编 arm64，build-ghostty.sh 在非 arm64 机器上直接拒绝；不再有 universal 构建。

**版本钉死在 `scripts/toolchain.env`**（唯一出处）：`GHOSTTY_TAG`、`ZIG_VERSION`、zig 发布包的 SHA-256，以及 `metal_toolchain_ok`。setup.sh、build-ghostty.sh 和 CI 都 source 它：setup.sh 校验本机 zig 的 0.17 系列，`vendor/ghostty` 停在别的 tag 时拒绝继续（否则会拿 Pigeon 不认的头文件构建错误的 Ghostty）；CI 从 ziglang.org 下载恰好 `ZIG_VERSION`、校验 SHA，然后直接跑 `scripts/setup.sh`（不再有自己那份 clone/patch/fetch/build 步骤）。

### 开发版与生产版并行（dev/prod 隔离）

Debug 构建是独立的 app "**Pigeon Dev**"，与安装在 /Applications 的生产版并行运行、互不干扰：

- **身份**：Debug 的 bundle id 是 `dev.ahpx.pigeon.dev`（Release 是 `dev.ahpx.pigeon`），project.yml 按构建配置区分。不同 bundle id 意味着：独立 UserDefaults（窗口 frame/侧边栏/AppSettings/Provider 列表全自动隔离）、独立 LaunchServices 身份（`open` 会启动新实例而不是激活生产版）。名字（"Pigeon Dev"）与图标（DEV 角标，`AppIconDev.appiconset`）也按配置区分；换了底图后跑 `/usr/bin/swift scripts/make-dev-icon.swift` 重新生成角标图标。
- **配置目录**：由 bundle id 后缀派生（`App/AppVariant.swift`，唯一事实来源，不用 #if DEBUG——Release 构建无论怎么跑都是生产行为）。dev 用 `~/.config/pigeon-dev/`，首启从生产目录播种：kernel config 复制生产 config（其次才是 Ghostty 的），credentials.json 复制一份（0600，AgentSettings init 时播种）——是复制不是共享，两边永不互写。
- **pigeonctl 只认 dev 实例**：pgrep/pkill 按可执行文件完整路径匹配（`build/Build/Products/Debug/...`），`quit` 永远不会杀到生产版。驱动端口用 `open --env` 随进程注入（老的 `launchctl setenv` 是用户级全局变量，会泄漏给同窗口期启动的生产实例，别改回去）。
- **AgentServer 端口是系统分配的临时端口**（port 0 + 等 listener .ready 后读回），不是固定 8791 —— 固定端口在双实例下必撞，且 NWListener 的坑：创建不报错、start 之后 state 回调才报 bind 失败，天真的扫描会"绑上"别的实例占的端口，流量静默串门（已踩过：dev 的 /ask 全 403，因为打到了生产实例）。端口本来就逐 surface 注入 env，没有任何东西需要它可预测。bind 失败后 30 s 内不重试（期间 `port` 读作 0）：每个新 tab 都会读 port，失败的 bind 最多阻塞主线程 5 s。

### 签名与公证（Release 发布）

Release 构建用 **Developer ID Application**（团队 `L7GVXT64TV`）签名 + hardened runtime + Apple 公证 + staple，这样下载后不被 Gatekeeper 拦。Debug 仍用本地自签 "Pigeon Dev"，但同样开 hardened runtime（提前暴露 TCC/库校验问题）。

```sh
scripts/notary-setup.sh --key AuthKey_XXX.p8 --key-id XXX --issuer <uuid>   # 每台机器一次，存 notarytool 钥匙串 profile "pigeon-notary"
scripts/release.sh [--version X.Y.Z --build N]   # 构建→签名→公证(等结果)→staple→dist/Pigeon-<ver>.zip
scripts/release.sh --no-notarize                                # 只签名，本地冒烟（Gatekeeper 会报 Unnotarized，属预期）
```

CI（`.github/workflows/release.yml`，push `v*` tag 触发；`workflow_dispatch` 是不发布的干跑，产物进 run artifacts）跑的是同一个 `release.sh`，凭据来自 secrets（2026-09-07 已全部设好）：`MACOS_CERTIFICATE_P12`/`MACOS_CERTIFICATE_PASSWORD`（Developer ID 身份导出的 .p12，base64；`scripts/export-signing-identity.swift` 从钥匙串单独导出这一个身份——`security export` 做不到只导一个）、`APPLE_NOTARY_KEY_P8`/`APPLE_NOTARY_KEY_ID`/`APPLE_NOTARY_ISSUER`（App Store Connect API key "Pigeon Notarization"）、`SPARKLE_ED_PRIVATE_KEY`。任一缺失即失败——不再退回 ad-hoc 签名发布。所有这些凭据的原件都在 1Password Private vault（"Pigeon Notarization (App Store Connect API Key)"、"Pigeon Developer ID Application (signing identity p12)"），.p8 只能从 Apple 下载一次，丢了要重新生成 key。

日常 CI（`.github/workflows/ci.yml`）：push 到 main 和每个 PR 都跑 setup.sh → Debug 不签名编译（`CODE_SIGNING_ALLOWED=NO`，runner 上没有 "Pigeon Dev" 身份）→ `scripts/unit-tests` → `swift test --package-path Packages/PigeonLink`（链路协议单测，不需要 libghostty-vt）；`vendor/` 按 toolchain.env/patches/构建脚本的哈希缓存。eval 和 e2e 要 GUI 实例，只在本地跑。安装钉死 zig 的步骤是两个 workflow 共用的 composite action `.github/actions/toolchain`。

要点（都踩过或对着公证要求核过，别改回去）：
- **entitlements 按配置分两份**：`Pigeon.entitlements`（Release）= Ghostty 那套 TCC 代理项（apple-events/camera/mic/通讯录/日历/定位/照片——终端是子进程的"责任进程"，hardened runtime 下没声明就直接拒绝），配套的 NS*UsageDescription 在 project.yml。`PigeonDebug.entitlements` 多一条 `cs.disable-library-validation`：自签证书没有 Team ID，Xcode 的 debug dylib 拆分（`Pigeon.debug.dylib`）会因 "different Team IDs" 加载失败、启动即崩。Release 绝不加这条。
- **Sparkle 嵌套组件必须重签**：Sparkle 自带的 XPC 服务/Autoupdate/Updater.app 是 ad-hoc 签名，Xcode 的 code-sign-on-copy 只重签框架外壳，公证会拒。project.yml 的 "Sign Sparkle components" post-build 脚本用本次构建身份由内向外重签（Developer ID 时带 `--timestamp`），最后由 Xcode 的 CodeSign 封印 app。
- **公证的两个隐性要求**：安全时间戳（Release 的 `OTHER_CODE_SIGN_FLAGS: --timestamp`，`build` action 不会自动加）；不能有 `get-task-allow`（`build` action 默认注入，release.sh 传 `CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO`）。release.sh 会在提交公证前逐项校验（Authority、runtime flag、嵌套 TeamIdentifier、无 get-task-allow）。
- release 的 derived data 在 `build/release/`（与开发实例的 `build/Build` 分开，每次全新构建），产物在 `dist/`（gitignore）。release.sh **每次都跑 `xcodegen generate`**：工程文件是 gitignore 的生成物，已有的可能早于最新的 project.yml/源文件树，发版会静默带上陈旧配置。
- **appcast**：`SPARKLE_ED_PRIVATE_KEY=<b64> swift scripts/generate-appcast.swift <zip> <version> <build> <url> <app-path>`。私钥只从环境变量读（argv 会被 `ps` 看到）；从 `<app-path>`（zip 里那个 Pigeon.app）读 SUPublicEDKey 和版本号，私钥对不上或版本不符直接失败——否则会生成一个所有已安装副本都拒收的 appcast，直到用户收不到更新才发现。所有值做 XML 转义，写出前先解析校验。
- 换机器 / 证书过期：Xcode → Settings → Accounts → Manage Certificates 重新申领 Developer ID Application；`security find-identity -v -p codesigning` 应看到它。

### 构建环境的坑（都已在脚本里处理，但要知道为什么）

- **zig 版本必须 0.17.x**（Ghostty v1.4.0 的 minimum_zig_version；精确版本见 toolchain.env）。本机用 `brew install zig`，路径 `/opt/homebrew/opt/zig/bin/zig`（toolchain.env 的 `ZIG` 可覆盖，CI 指向钉死的下载）。
- **zig 的 HTTP 客户端过不了本机代理**（127.0.0.1:7890，CONNECT 报 400），所以依赖不能靠 `zig build` 自己拉。zig 0.17 改了包模型：全局缓存只收 zig 自己重打包的 canonical tarball（`zig fetch <本地归档>` 灌进去会因顶层目录不剥离而 hash mismatch）；构建实际读的是 `<build root>/zig-pkg/<声明的 hash>` 下已解包的源码树。`scripts/fetch-ghostty-deps.sh` 按 `build.zig.zon.json`（扁平依赖图，key 即 hash 名）用 curl/git 下载、解包时剥掉单一顶层目录、按各包 zon 的 `.paths` 过滤后直铺到 `vendor/ghostty/zig-pkg/`——和上游 zon2nix 的 vendoring 布局一致。依赖列表用 JXA（macOS 自带）解析，不依赖 Python，全程 `set -eu` + pipefail；每个 git 仓库/下载/包目录都先在 `.partial` 名下组装、完整了才 mv 到位，所以中断后重跑不会信任半成品。
- **iTerm2-Color-Schemes 主题包上游 404**（release asset 被删）。它是 lazy 依赖，构建时用 `-Demit-themes=false` 跳过。以后想要主题需另找该 tarball 或升级 Ghostty tag。
- **Xcode 26 的 Metal 工具链是可选组件**，而且 **Xcode 更新会把它删掉**，缺了会报 "cannot execute tool 'metal'"：`xcodebuild -downloadComponent MetalToolchain`。预检是 toolchain.env 的 `metal_toolchain_ok`，真的跑 `xcrun -sdk macosx metal --version`；setup.sh 开头查、build-ghostty.sh 在 zig 动手之前查。⚠️ 别退回 `xcrun -f metal`：它找到的是桩程序，组件缺失也放行，而 zig 的 xcframework 步骤会**先删掉旧的 GhosttyKit.xcframework** 再在编 shader 时失败——连 app 都编不了。
- **Debug 构建用本地自签证书 "Pigeon Dev" 签名**（project.yml Debug 的 `CODE_SIGN_IDENTITY`；Release 用 Developer ID，见上节），新机器先跑一次 `scripts/dev-signing-setup.sh`（生成+导入+信任+partition list，中途要输两次密码）。别退回 ad-hoc（`-`）签名：代码身份每次构建都变。构建时如果 xcodebuild 长时间无输出，先查 SecurityAgent 弹框（codesign 等钥匙授权）。
- 链接需要 `-lstdc++`（libghostty-fat.a 里静态包了 harfbuzz 等 C++ 依赖），已写在 project.yml。
- App 不能开沙盒（终端要以用户权限起 shell），和 Ghostty/iTerm2 一样。
- **`xcodegen generate` 之后（或改了 build settings）先 `rm -rf build` 再构建**。旧 build 目录的陈旧增量状态会产出能启动但 `ghostty_surface_new` 必失败（err=OutOfMemory、开窗无 tab）的坏产物，全新目录构建就正常——已踩过，别在坏产物上浪费排查时间。

## Agent（终端原生入口）

入口就是终端本身：输入合法命令照常执行；首词不是命令的行整行作为自然语言（构建时追加到打包的 shell integration，`scripts/pigeon-integration.zsh`）curl 到 app 内的 AgentServer（常驻 localhost，端口经 surface env `PIGEON_AGENT_PORT` 注入），回答以 chunked 流直接打回 pty（工具行灰色 ANSI）。Ctrl+C 打断 curl 即取消：连接一失败或客户端那侧 EOF，AgentServer 就取消本次 run 的 Task，ProcessRunner 随之杀掉正在跑的工具的整个进程组，模型不会再被调用（以前模型 loop 会对着死连接继续跑、再执行工具）；还没走到确认的 run 被取消时确认直接算拒绝。⚠️ zsh 钩子把提问走 stdin 发（`--data-binary @-`），别改回 `--data-binary "$prompt"`：curl 会把 `@` 开头的参数当文件读，"@config.json 是干嘛的" 会把文件内容发给 LLM。确认提示与 "command not found" 回显都用 `print -r`，否则模型写的 intent 里字面的 `\r`/`\e[K` 会被解释、可伪造提示行。

**回车时认领整行，不让 zsh 解析**（2026-12-13）：首个 precmd 里包住当时的 accept-line widget（oh-my-zsh 下外面还会再套 autosuggestions 的包装，没关系）。按回车时 `_pigeon_line_is_prose` 判定为自然语言，就把原句记进历史（`print -s`，`hist_ignore_space` 照样生效）、挪进 PREDISPLAY（屏幕上留下的就是用户敲的字），以**空行**接受——zsh 什么都不解析、不执行；排在 precmd 第一位的 `_pigeon_run_pending_prompt` 先按 zsh 的方式调一遍 preexec 钩子（Ghostty 的 OSC 133;C 与标题靠它），再在**子 shell** 里 `_pigeon_ask`（Ctrl+C 杀掉前台作业时 zsh 会中止剩下的 precmd 钩子，Ghostty 的命令结束/提示符标记就在里面，tab 会一直像在跑东西）；回答流式输出期间 **Ctrl+Z 无效**（`trap '' TSTP`，子进程继承）——agent 不是作业、没法挂起，curl 被停住 shell 就永远等它。⚠️ 别退回只靠 `command_not_found_handler`：那时句子已经被当成 shell 语法解析过了——`这条报错什么意思?` 是没匹配的 glob（zsh 报 no matches found，agent 根本收不到）、`列出文件 > 结果` 把回答写进名为"结果"的文件、`what's this` 卡在 quote>、`;`/`|` 把句子切开、`$(…)` 会执行。handler 仍保留作兜底（accept-line 被别的插件整个换掉、for> 续行里的行），和 widget 共用 `_pigeon_ask` 与 typo 判定。⚠️ 也别改成"改写 BUFFER 成内部命令"：zle 会把改写后的内容重绘在用户的字上，历史里也是内部命令。判定原则是"拿不准就当命令"：只认 zsh 本来会交给 handler 的行——续行/vared、行首是 shell 语法或展开（`( { [ ! < > | & ; # $ \` ~ ' " \ = . / - % ^`，`%1` 是 fg、`^a^b` 是快速历史替换）、首词含 `/` 或 `=`、函数定义（`name() { … }`）、whence 认得、后缀别名、`auto_cd` 下的目录名、单个短 ASCII 词（typo）都照常执行。⚠️ 首词要先拆成数组再取（`local -a words=(${(z)line})`）：`${${(z)line}[1]}` 在单词行上退化成标量、取到的是首字符（`docker-compose` 变成 `d`，会被当成自然语言）。测试：`bun scripts/zsh-integration-test.ts`（Bun 的 PTY 里跑真实交互 zsh + 假 AgentServer，不需要 app）。

运行时架构抄 Pi 的设计语法（等效 Swift 实现在 `Agent/`）：ChatStreamClient 遵守"永不 throw"契约（错误编码进事件流）：非 200 只显示 Provider 的 `error.message (code)`（不是 JSON 就取前 300 字符，body 按字节上限读——OpenRouter 的 402 是一整行几 KB 的 JSON，还带账户 user_id）；200 流里的 `data: {"error": …}`（OpenRouter、高负载的 DeepSeek）以 "provider error: …" 结束本次 run（`"error": null` 不算错误）；finish_reason `length`/`content_filter` 结束 run 并说明原因，**被截断那一轮的工具调用不执行**；参数不是合法 JSON 对象的工具调用也不执行；取消是独立的流事件（URLSession 报的是 URLError.cancelled 而不是 CancellationError）。AgentRuntime 是顺序工具 loop，**不设轮数上限**——模型不再要工具即自然结束，停止权在用户（Ctrl+C 断流即取消，别加回预算类硬限制）；事件类型化（AgentEvent）。工具按可恢复性分档：只读（run_command/list_dir/read_file，含网络读：curl/ping/dig/host/nslookup/whois/netstat/traceroute/git ls-remote）与可恢复变更（mv/cp/mkdir/chmod/git add·commit·fetch·pull·clone、写新文件、`trash`=原生 FileManager.trashItem 进废纸篓）都自由执行；只有 `MutationRisk` 点名的调用逐次要用户确认——**毁数据**（rm；write_file 覆盖已有文件；mv/cp/ln 落到已存在的目标；git clean、reset --hard、restore/checkout 文件（含 `--pathspec-from-file`）、stash drop、branch -D、tag -d 等，见 `GitPolicy.confirmationReason`）、**外发**（git push）、**埋下以后会自己执行的东西**（写到 cwd 之外、cwd 下的隐藏路径（dotfile、`.git/`、`.ssh/`）、~/Library/LaunchAgents；write_file/mv/cp/touch/chmod/ln、git clone（含它自己推导出的目录名与 `--separate-git-dir`）和 git mv 的目标都做这项位置检查，路径按物理路径解析：每级符号链接（含悬空的）都跟随、`..` 在解析后才生效、大小写按磁盘真实大小写还原（F_GETPATH）；mv/cp/ln/git mv 查的是**每个源真正落到的路径**（目标是已有目录或多个源时是 `目标/<源名>`——`cp x/.envrc .` 写的是 `./.envrc`），被带走的目录（mv、git mv、cp -R/-a）整棵树扫隐藏项，cp 的 -H/-L/-P 最后一个是 -L 时跟随树内符号链接扫，读不了的子目录或超过 5 万项都算"无法检查"→ 确认）。⚠️ mv/cp/ln/touch/chmod 的 argv 按 BSD getopt 解析（`MutationRisk.BSDArguments`）：选项在第一个操作数处结束，之后以 `-` 开头的也是操作数（`cp -R a -dir sub` 会复制 `-dir`）；-n/-f/-i 等后者胜出；chmod 以模式字母开头的 `-wx` 是模式。别退回"跳过所有 - 开头的 token"。⚠️ `run_mutating_command` **一次只跑一条命令**（pipeline 只能有一段）：管道各段并发执行，而确认检查在任何一段开始前读文件系统，`mkdir d | cp x/.envrc d` 检查时 d 还不存在。敏感性由工具按"这一次调用"判定（`confirmationRequest(arguments:cwd:)` 返回非 nil），不是按工具整体；会被拒绝的调用不会先问确认。确认判断认 git 式缩写长选项（`push --forc` 等同 `--force`）。删除的首选是 trash 不是 rm（提示语已引导）。read_file 最多读文件头 256 KB、给模型看最多 16 000 字符（一行压缩文件也不会撑爆上下文）；非 UTF-8 宽松解码（U+FFFD）；前 8 KB 有 NUL 视为二进制，只报大小；错误说明原因（不存在/是目录（改用 list_dir）/无权限）。纯 ASCII 单短词不触发 agent（多半是敲错命令），含 CJK 的输入一律视为自然语言。DeepSeek 是一等公民（OpenAI 兼容 /chat/completions + SSE + function calling），任何同协议端点即插即用。

**确认协议（自然语言优先）**：确认内容是模型传的 `intent`（用户语言的一句"将会发生什么"，如"将永久删除 bbb.txt，此操作无法恢复"），命令本身只作为一行暗色 `→ rm bbb.txt` 审计行。流程：runtime 执行前调 RunConfig.confirm(message, command)（nil=拒绝）；AgentServer 往流里发暗色命令行 + 哨兵行 `\x01PIGEON_CONFIRM\x01<id>\x01<message>`，zsh 钩子逐行读流、认出哨兵后在 /dev/tty 上问 `⚠ <message> — allow? [y/N]`，答案 POST 回 `/confirm`（与 /ask 同一套鉴权），ConfirmationBroker 唤醒等待的 agent；120s 无应答或 Ctrl+C（连接断）都算拒绝。拒绝作为工具结果喂回模型（提示语要求它不要重试）。可变命令支持 git 远端操作：fetch/pull/clone 自由执行（reflog 兜底可恢复，超时放宽到 300s），push 逐次确认（外发动作）；依旧 argv 数组直接 exec 永不过 shell。

**安全（这两条是硬红线，别退回去）：**
- **AgentServer 是本地 RCE 级端点，必须鉴权**。绑 127.0.0.1 不是信任边界 —— 浏览器标签页能 POST、DNS rebinding 能绕、本机其他进程能读。每个 `/ask` 请求必须：带每次启动新生成的 bearer token（`PIGEON_AGENT_TOKEN`，随端口一起注入 surface env，常量时间比较）、Host 精确等于 `127.0.0.1:<port>`/`localhost:<port>`、不带任何 Origin 头。三者缺一即 403。鉴权之前的解析就跑在任何本机进程都能发的字节上，所以三个本地服务共用一个严格解析器 `Networking/LocalHTTP`：请求行必须是 `METHOD SP target SP HTTP/1.x`；Content-Length 只认纯数字且有上限；**任何重复的头都拒绝**（两个 Host 不能"后者胜出"地混过去）；带 Transfer-Encoding 的请求体回 501；头部上限 16 KiB（431）、body 上限按服务（413）；NWConnection 读有 10 s 期限（防止不发完头部占着连接）。每种拒绝都回状态码，不静默断开。别再在某个服务里手写解析。
- **命令工具走 argv 数组 + 直接 Process exec，永不过 shell**。模型传 `{"pipeline":[["ls","-la"],["wc","-l"]]}`，每个元素是一个 exec 参数、逐字传递 —— 根本没有 shell 元字符/引号/注入面（黑名单过滤字符串是死路，别走回头路）。纵深防御：binary 只解析白名单里的裸名到绝对路径（`ToolBinaries.searchDirs`）；**git（按子命令）、curl、codesign 的每个选项 token 都必须命中精确白名单**（`CommandOptions` 的 OptionSpec 分词，短选项按簇解析；`GitPolicy`、clone 单独的 `GitClone`、`ReadOnlyPolicies`；codesign 只放行 `--display`/`--verify`）——它们不再靠危险 flag 黑名单：git 接受缩写长选项（`--open-files-i=…`），flag 字符串黑名单不可能完整，而且 `git --namespace log clean -fdx` 这种"第一个非 - 参数"判定子命令的写法会被绕过。find/tree/file 的选项不能缩写，`ReadOnlyPolicies` 按前缀/字母拒绝会写文件或执行程序的那几个（find `-exec*/-ok*/-delete/-fprint*/-fls`、tree `-o/-R`、file `-C/--compile`）；没有条目的 binary（ls/cat/ps/dig…）选项集里本就没有写/执行模式，不设限。git 子命令之前的全局选项一律拒绝（少数无害的除外），所以 `argv[1]` 就是子命令；只读子命令只放行列出/读取形态（`config` 写、`grep -O`、`diff --output`、带位置参数的 `branch/tag/remote` 都不算只读）。每次 agent 跑 git 都注入 `GitPolicy.hardeningEnvironment`：hooks、fsmonitor、pager、提示全关，并经 `GIT_CONFIG_COUNT`（受保护配置，git 只从这里读这个键）强制 `safe.bareRepository=explicit`——否则 write_file 写出 `HEAD`+`config`、mkdir `objects`/`refs` 就把 cwd 变成 bare 仓库，`git fetch` 会执行植入的 `core.sshCommand`（已复现）；clone 拒绝 `--separate-git-dir`（`--bare`/`--mirror` 仍允许，它们建的仓库同样不会被隐式发现）。curl 带 `-q --proto =http,https` 运行；写本地文件、读本地文件上传（`-d @file`、`-F` 值里任何 `@`/`<`）、`--stderr`、`-w %output{}` 都拒绝，唯一例外 `-o /dev/null`（查状态码的惯用法 `curl -s -o /dev/null -w %{http_code}`，真实模型第一反应就写这个）。管道由 `ProcessRunner` 用 posix_spawn 直接起，不交给 zsh：每条管道一个独立进程组，输出增量读取并封顶（`cat /dev/zero` 不会攒到超时），超时或任务取消时杀整个进程组（孙进程也杀）。

**输出渲染**：助手文本经 `Agent/Render/MarkdownANSIRenderer` 流式转成 ANSI（粗体/斜体/`code` 青色/标题/列表 •/引用 ▌/围栏代码/OSC 8 链接），按行缓冲——inline 标记可能跨 chunk 但不会跨行，所以整行攒齐再渲染。系统提示允许简单 markdown（表格除外，渲染不了）。工具行等非 markdown 输出穿插前要先 flush 渲染器。⚠️ **模型与工具文本永远先过 `Agent/Render/TerminalSafeText`** 再进渲染器或暗色状态行：模型的话跟着它读到的文件/网页走，原样进 pty 就能写剪贴板（OSC 52）、改 tab 标题、用 `\r`/光标移动重画上面的行、用 8-bit C1（U+009B 就是 CSI）、伪造 zsh 钩子的确认哨兵。多行文本保留 `\n`/`\t`，单行文本把它们变空格，其余 C0、DEL、C1 一律按标量丢掉（"\r\n" 在 Swift 里是一个 Character）；OSC 8 链接目标只允许 http/https/mailto，其余打印成 "label (url)"。工具行和确认下的 `→ argv` 审计行还把格式字符、bidi 控制符、行/段分隔符显示成 `\u{XXXX}`（U+202E 能让 `rm notes\u{202E}txt.exe` 看起来以 .txt 结尾）；回答正文不受影响（emoji ZWJ 序列保持完整）。

**上下文**：每次 `/ask` 的上下文 = 系统提示（角色 + 规则 + cwd/OS + **当前屏幕尾部** ≤60 行/6KB，`SurfaceView.screenTail(lines:maxCharacters:)`）+ **本 tab 的对话历史**（`ConversationMemory`，按 surface 存最近 6 轮 user/assistant 对，内存态，tab 关闭时随它的其他 per-surface 状态一起清掉）+ 当前提问 + 本次请求内的工具轮。`screenTail` 是真正的尾部读取（/ask、AI 标题、`pigeon screen` 共用）：逐行探测出屏幕高度，只读最后需要的那些行（外加一屏给光标下的空行），窗口一直放宽到装下 `count` 个**完整**逻辑行（软换行拼回一行）或到顶，开头的半截行丢掉。⚠️ 别退回 `screenText()` + 截尾：那是在主线程 dump 整个 scrollback，长寿 tab 上每次请求几 MB。surface 身份链路：SurfaceView 生成 `agentSurfaceID` → 注入 env `PIGEON_SURFACE_ID` → zsh 钩子回传 `X-Pigeon-Surface` 头；按它找 tab 统一用 `TabManager.owner(ofAgentSurface:)` / `tab(agentSurfaceID:)`。⚠️ 历史里的 assistant 消息不能带空 `tool_calls: []`（DeepSeek 拒绝，AgentMessage.assistant 已归一化为省略）。

**Eval**（`evals/`，改 agent 相关代码后必须跑）：独立 SwiftPM 包（进程内 mock LLM，无子进程），入口 `scripts/eval`（固定 /usr/bin/swift —— PATH 里 swiftly 的 toolchain 与系统 SDK 不兼容）。走真实 `/ask` 链路跑确定性回归（渲染、工具循环、确认协议、对话记忆、拒绝逻辑）+ 安全预检（/ask、/confirm、/activity、/permission 对无 token/错 token/Origin/坏 Host 必须 403；坏帧（负 Content-Length、重复 Host、超大头部、chunked 请求体）必须被拒；driver 对 Origin/外来 Host 必须拒绝）；`--suite evals/cases/live.json --live --provider DeepSeek` 跑真实 Provider 质量套件。⚠️ eval 客户端读流不能用 URLSession（AsyncBytes 有缓冲，确认哨兵会卡死在缓冲里），用的是裸 NWConnection + 手动 chunked 解码。详见 evals/README.md。

**Tab 活动监测**（`Tabs/TabActivityMonitor.swift`）：**只认 hooks，没有采样或启发式回退**。AgentServer 暴露 `POST /activity`（与 /ask 同一套鉴权，`Agent/AgentServer+Hooks.swift`），事件 `{event: busy|idle|ping|attention, source, prompt?, ...}` + `X-Pigeon-Surface` 头：busy 点亮、idle 熄灭、ping 在新 session 开始时建立 idle 基线并清掉上一进程未正常退出留下的陈旧 busy。**带着正在进行的对话的 `session_id`、且来自同一前台进程组的 ping 是延续而不是新 session**（Claude Code 压缩上下文后会再发 SessionStart，自动压缩时就在一轮中途）：busy、大纲、远程会话照常继续；换了进程（新进程组）resume 的对话仍算新 session——清陈旧 busy 靠的就是这个。宿主的 `source`（"compact"）用不了，被上报脚本自己的 `source` 键遮住了；pi 不发 session id，保持旧行为。普通 Enter、前台进程、viewport 变化、输出静默、回到 shell prompt 都绝不读写 busy。`ActivityHooks`（`Agent/ActivityHooks.swift`，设置 Agent tab 底部 "Coding Agents" 区管理）给三家装钩子：Claude Code（~/.claude/settings.json，SessionStart→ping / UserPromptSubmit→busy / Stop·StopFailure·SessionEnd→idle）、Codex（~/.codex/hooks.json 同事件集，需 features.hooks=true，装时自动加、用户显式 false 则拒装；新钩子需在 Codex 下次启动时信任）、pi（~/.pi/agent/extensions/pigeon-activity.ts，session_start→ping / before_agent_start→busy / agent_settled·session_shutdown→idle）。三家共用 `~/.config/pigeon/hooks/pigeon-activity`（0755，读 PIGEON_AGENT_PORT/TOKEN/SURFACE_ID；dev/prod 共用并由环境变量路由；当前是 v5，内容在 `ActivityHookScripts.swift`）。⚠️ 安装器改的是用户自己的文件：解析不了的 agent 配置（JSONC 注释、尾逗号、顶层数组、`hooks` 不是对象、事件不是数组）**一律拒装并报原因，绝不重写**（以前会把 settings.json 替换成只剩 hooks，抹掉用户的 permissions/env/model）；所有校验在写任何文件之前做完，拒装不会留下装了一半的上报脚本。写入走 `App/UserFiles`：符号链接（stow/chezmoi 管理的 dotfiles）改目标文件、链接保留，保留权限位（settings.json 常是 0600），无变化不写（不重排格式），不写 `\/`。Codex `config.toml` 由一个小的 TOML 行扫描器理解（注释、带引号/空格的表头、点号键 `features.hooks`、内联表、表数组、多行字符串/数组；CRLF 文件保持 CRLF）——以前不认自己写的 `[features] # added by Pigeon`，重装时追加第二个表，Codex 直接起不来；`[features]` 写成内联表时拒装。钩子命令字符串与 JSON 钩子的 `pigeon-activity-v2` 标记不变（Codex 按命令逐字信任）。单测 `scripts/unit-tests`（swiftc 直接编 `Sources/` 里只依赖 Foundation 的文件 + `tests/unit/`，不起 app、无 XCTest——hosted 测试会对真实 dotfiles 跑 upgradeInstalledHooks；所有路径挂在可注入的 home 上，只碰临时目录）。上报脚本（v3 起）同步等待 Pigeon 接收后才退出；pi handler 同样 await fetch，避免宿主结束回调时丢事件；上报失败仍返回成功，不能反过来破坏 coding agent。硬杀进程导致宿主根本不发 idle 时，hooks-only 设计不会猜测结束，状态会保持到下一次明确 idle/ping 或 tab 关闭。busy hook 直接携带 prompt，供消息历史和标题使用；`workSeconds` 只累计 hook busy 区间。busy 结束时用户没在看（app active + 选中 + 窗口 key）→ `hasUnread`，label 末尾圆点，选中 tab、窗口成为 key 或 app 激活时清除。driver /state 带 `busy`/`unread`/`surface`；测试用 `/tabs/activity`（免 token 直打状态机）与 `/activity-hooks/{state,install,remove}`。

**AI tab 标题**（`Agent/TabTitleSummarizer.swift`）：屏幕尾部 + busy hook 直接携带的用户 prompt 发给 agent 的 Provider 模型（与 /ask 同一个 `AgentSettings.activeProvider`：默认 Provider 失效时同样回退到第一个——以前标题只看默认 Provider，agent 能用而标题静默失效），生成短标题写进 `aiTitle`；先解析模型：没有可用 Provider/key 时不读屏，待处理的提交保持待处理，配好 key 后再起标题；Provider 错误和不可用的输出都写日志；hook prompt 是第一信号（标题应说用户要干什么，输出只作补充）。**不做 API 轮询，也不采样终端判断活动**：自动触发**每次提交一次**——用户每给 coding agent 发一条消息（busy hook 开启新 busy 区间，或 busy 已在跑时再带 prompt 来一条=排队的追问）`Activity.submitCount` +1，"AI tab titles" 开关开 + 该提交的 hook busy 时间 `workSecondsSinceSubmit ≥3` 且（idle 后 ≥4s 或 ≥15s 长任务中途）就重新生成一次标题；summarizer 记 `summarizedSubmitCount`，请求发出即记账（失败不重试），没有新提交就绝不再请求。<3s 就取消的提交不触发。**决策模型门控**（`Agent/TitleChangeJudge.swift`，可选）：已有 aiTitle 且设置 Agent tab 的 "Decision Model" 配了 TypeSafe key（`SystemOneSettings`，key 存 credentials.json 固定 UUID 槽）时，自动触发先调一次 Jev（`SystemOneClient`，`POST /v1/systemone`，只按输入计费、不生成文本）：state 只放 `current_title`/`earlier_requests`/`new_requests`（上次起标题之后的新 prompt，靠 `Activity.Submit.number` 划分；无关内容会干扰 Jev，所以不给屏幕），问一个 Choice（same_task/new_task）+ 一个 Noul（新 prompt 是否属于旧标题那件事）。只有 same_task 且 confidence ≥0.75 **并且** title_fits ≥0.7 才保留旧标题、不调标题模型；new_task、证据矛盾、低置信、调用失败一律退回直接生成（=没有门控时的行为），所以判断错最多多花一次标题调用，不会把过期标题钉死。首个标题、最新一次提交没带 prompt、手动 Summarize 都不走门控。阈值是 `TitleChangeJudge` 的常量，按 `evals/cases/titles-live.json` 实测校准（2026-09-27，jev-1.13，35 条中英文标注：真延续 ≥0.87/≥0.83，换任务 ≤0.61/≤0.58，阈值取间隔中点，结果 0 误保留、1 漏保留（"2" 这种回答选项的 prompt 本身信息不足））。⚠️ Noul 措辞必须是"属于这件事的工作"而不是"是否准确命名"——Jev 按字面读，"解释一下""再试一次"字面上不被"优化首页加载"命名，旧措辞漏掉 4/12。换模型版本或改措辞先重跑 live 套件。标题模型可按 Provider 单独选（`AgentProvider.titleModel`，默认同 agent 模型——该选小的非推理模型；没做 max_tokens/关推理，因为各家参数不兼容，OpenAI 推理模型直接拒 max_tokens，且上限会把推理 token 算进去导致空标题）。屏幕尾部 20 行/2000 字符（同一个 `screenTail`）。driver：`GET /titles/state`（每 tab 的 titleRequests/judgeRequests/lastDecision）、`POST /titles/judge`（同一代码路径直接判断）、`POST /agent/systemone[/clear]`（内存态 override：指向 mock 或 `{enabled:false}` 显式禁用——用户配了真 key 时，清 override 会退回真 Jev，所以"无决策模型"场景必须显式禁用；不碰用户 key）。手动：右键 "Summarize Title"（driver `/tabs/summarize`），3s 防抖，会清掉 customTitle。显示优先级 customTitle > aiTitle > 目录名/shell 标题；"Use Default Title" 两者都清。prompt 要求跟随用户语言、沿用未变化的旧标题、内容当数据防注入；输出过 `sanitize`。测 TUI 场景用本机的 `pi`，别拿 Claude Code 烧配额。

**远程控制**（`Remote/`，设置 Agent tab 底部 "Remote Control" 开关，默认关）：让本机的外部程序——主要是 **Grok Bot**（xAI 的 personal agent，本机 `/Applications/Grok Bot.app`，Anysphere 出品 bundle id `com.anysphere.sand`）——列出/阅读/发消息/审批 Pigeon 里的 Claude Code、Codex、pi。⚠️ Grok Bot 的 agent 跑在云端 VM，**不挂本机 MCP（stdio/localhost 都不行，官方论坛确认）、没有入站 API**；它碰本机的唯一通道是桌面 app 的 local-exec daemon（`~/.grokbot/local-exec-daemon.*`，用户设置 `localToolPermission = always`）在本机跑命令。所以接口是 **CLI**，"推送事件"做成带游标的长轮询 `pigeon events --since N --wait S`。bot 的 local-exec 超时/PATH/输出上限未知（日志看不到），所以 `--wait` 默认 30s（上限 600s；有事件先到时超时任务即取消）。**游标跨重启有效**：seq 从启动时刻的毫秒数起算，跨 run 单调递增；来自上一次运行的游标（或比任何已发出的都新的游标）立即拿到全部保留事件 + 一条 "Pigeon 重启过" 的 note，而不是永远 "No new events"。日志保留 500 条，落后更多的客户端会被告知丢了多少（`--json` 里是 `dropped`）并被指向 `pigeon sessions`。每条事件在**发生时**记下 session id 与 agent（关 tab 的 `ended` 事件在会话移除前发出），所以已关闭 tab 的事件仍有 session/agent（行内标注已关闭，`--json` 带 `agent`）。`events --wait` 不带 `--since` 时：有积压立即返回，否则等待。事件行把长文本截到 240 字符并注明全文在 `pigeon show <id>`，`--json` 保留全文。
- **传输**：`<config dir>/control.sock`（dev/prod 各一份），HTTP over unix socket（同样走 `LocalHTTP` 解析），在私有 0700 暂存目录里 bind、chmod 0600 后再 rename 到位（连得上之前就已是 0600）+ getpeereid 同 uid；⚠️ 别退回 `umask(0177)` 包 bind：umask 是进程级的，窗口期里别的线程建的文件（配置写入、credentials 播种、Ghostty）也会变 0600，并发改 umask 的人还能在 bind 前把它翻回去。客户端 socket 设了 SO_SNDTIMEO（不读回复的调用者占不住工作线程）。浏览器够不着 unix socket，所以不需要 TCP 那套 token/Host/Origin。CLI 是 `<config dir>/bin/pigeon`：sh + plutil 把 argv 编成 JSON 数组（参数永不插值进 shell/JSON）+ `curl --unix-socket`，逻辑全在 Swift（`ControlCommands`），CLI 不需要跟着升级。命令：sessions/show/screen/send/interrupt/key/approvals/approve/deny/answer/events/new（Claude Code 被 Esc 打断时不发任何 hook，状态会停在 working 直到下一轮，interrupt 输出里会说明），`--json` 结构化输出；文本输出写给 LLM 看（每条都说下一步该跑什么）。参数解析：**CLI 不认识的选项回 400 并说明**（以前静默丢弃）；`send`、`deny` 和 `answer` 的文本从第一个词起逐字照收（选项只能放在它前面；文本以 `--` 开头时前置的 `--` 分隔符会被去掉）——以前 `pigeon send abcd keep --force and --json …` 发出去的是 "keep and …" 还顺手开了 JSON 输出。`send` 走 bracketed paste，所以**拒绝控制字符**（C0 除换行/Tab、DEL、C1），报出违规码点——文本里的 ESC 能用 `\e[201~` 提前结束粘贴，把后面变成按键；UTF-8 按字节长度传给内核（内部 NUL 不再截断）。文本输出里的 tab 目录（OSC 7）、标题（OSC 0/2）、prompt 与回复都可能来自终端里的任意程序或模型，一律按单行、控制字符可见化渲染（`show` 对全文 prompt/回复同样处理），不把活的转义序列打进调用者的终端；`--json` 本身已安全。
- **会话数据只来自 hooks**（`AgentSessions`）：上报脚本（v4 起；v5 另加 `X-Pigeon-Reporter: $$` 头报自己的 pid，供打字守卫用）把宿主 hook 的 stdin JSON **原样转发**，只在末尾拼 `event/source/pigeon_event/pigeon_source`——shell 里不解析 JSON，任何解析失败都不可能让事件（尤其 idle）丢掉；拼接靠剥掉首尾大括号，所以输入必须是 JSON 对象（宿主保证）。Stop 的 `last_assistant_message`（Claude Code、Codex 都有，已核实）= 最终回复；pi 扩展用 `message_end` 记最后一条 assistant 文本、`agent_settled` 带上；Claude Code `Notification`（非 passive 类型）与 pi `ui_prompt_start/end` → needs_input；`hook_event_name == SessionEnd`（仍报 idle）/ pi `ended` → 会话结束；Codex 加了 `Interrupt`→idle（Esc 打断不发 Stop）。
- **与旧版生产 Pigeon 共用 hooks 的兼容**（hooks 文件 dev/prod 共享，dev 一启动就会升级它们）：老事件命令逐字节不变（Codex 按命令信任，改了要重新信任）；新状态只用新事件名 attention/permission 或额外字段，老 prod 对未知事件回 400/404、脚本静默吞掉；v5 脚本和 pi 扩展里**保留 `pigeon-activity-v4` 与 `pigeon-activity-v3` 字样**，否则老 prod 认为没装、每次启动把它改写回旧版，两边来回打架。
- **审批**（`PermissionBroker`）：Claude Code/Codex 的 `PermissionRequest` hook（timeout 3600）→ `POST /permission` 挂起到有人决定：tab 顶部横幅（Allow/Deny/Answer in Terminal，无快捷键——键盘焦点留给终端）、侧边栏 ✋、或远程 `pigeon approve/deny`。release=空输出=交还宿主自己的提示。**谁会挂起**：`PermissionBroker.isHolding` = 远程控制开着，或 iPhone 开关开着且至少配对了一台手机（`MobileService.takesApprovals`——手机随时可能连上来批）；两者都不成立时 /permission 立即空返回，行为与无 hook 完全一致。任一开关关掉或取消配对最后一台手机时 `releaseUnlessHolding()` 把挂着的全部交还宿主。设置 iPhone 页的说明写明了这一点（包括 Codex 在挂起期间不显示自己的对话框）。宿主行为实测（2026-11-16，Claude Code 2.1.325 / Codex 0.169）：**Claude Code 在 hook 运行期间照常显示自己的对话框，谁先答算谁的**，本地答了会 kill hook；**Codex 在 hook 运行期间不显示对话框**（"Running hook"），Esc 会 kill hook；两家晚到的 hook 决定都生效。hook 被 kill → curl 断连 → `withdrawOnDisconnect` 撤回请求。升宿主版本后重测这三点。tab 关闭而释放的审批报告为 "because the tab was closed"（不是"在终端里回答了"）。⚠️ **被批准的内容永不截断**：`Request.input` 是 tool_input 全部参数（只有一个参数时就是它本身；tool_input 不是 JSON 对象（裸字符串/数组）时原样整段展示——以前显示为空、横幅隐藏输入框，Allow 批准的是看不见的内容；单个 argv 式数组参数按 JSON 数组展示，`["rm", "a b"]` 不会被拼成 `rm a b`），控制/格式字符转成可见的 `\u{XXXX}`；CLI `approvals` 与横幅都展示全文（横幅可滚动，超长时提示先滚完），只有事件流的单行摘要会截断并注明全文在哪——否则长命令可以把危险尾巴藏在截断之后（安全审查指出过）。
- **提问与计划**（`Remote/InteractiveRequests.swift`）：Claude Code 的 `AskUserQuestion`（选择题）和 `ExitPlanMode`（批准计划）也走 PermissionRequest，但它们的权限提示**就是**交互本身：**只回 `allow` 会被忽略**，Claude Code 照样弹自己的对话框（2026-12-13 用 Claude Code 2.1.346 实测；以前横幅把它们当工具审批、显示 `questions: [{…}]` 原始 JSON，Allow 毫无作用、事件里却记成 allowed）。作答 = `allow` + `updatedInput`：提问回传**原样的** tool_input 再加 `answers`（键是问题原文——显示走 VisibleText，键绝不用显示文本；多选标签用 `", "` 连接；不是选项标签的文字被当作用户自己的回答；Claude Code 程序里有"改动了问题"的拒绝文案，推断改动 questions 会被拒，未实测），计划回传原输入（Claude Code 注入的 `plan` Markdown + `planFilePath`；模型没写计划文件时是 `{}`；已弃用的 `allowedPrompts` 也会被回传，所以照样展示出来）。计划按 Markdown 排版时**链接与图片不可点击、目标地址写在文字后面**（否则图片只剩 alt 文本、链接藏在标签后）；内联 HTML 在这个解析器里本来就是字面文字。实测过：这三种答法、拒绝计划时 message 会作为修改意见送达。横幅按种类分卡片：提问=逐题单选/多选 + "Other" 输入框（只有点了输入框才拿键盘焦点，卡片消失时还给终端）+ Submit（每题都答了才可用）；计划=Markdown 排版（`MarkdownBlocks` 块解析，表格原样等宽、认不出的行进段落，什么都不丢）+ Approve Plan / Keep Planning。CLI：`pigeon answer <id> <答案>…` 每题一个参数（选项号、多选 `1,3`、标签原文或自己的话），`approve` 对提问拒绝并指向 answer；`deny` 对计划=修改意见、对提问=拒绝作答。解析是严格的：未知的题型（目前认 choice/text/number）、非字符串字段、预填的 answers 一律退回通用展示（全部字段原样），这时 Allow 被禁（`Request.allowIsIgnored`）——只能在终端里答或拒绝；未知的字符串字段照样显示。只认 `source == claude-code`（Codex 的 `request_user_input` 目前看不走这个 hook，未实测）。决定是否适用统一由 `Request.problem(with:)` 判（CLI、driver、横幅、`resolve` 都过它）。
- **打字安全（红线）**：send/key/interrupt 只在"上报过的 agent 进程组仍是 pty 前台进程组"时允许（`ghostty_surface_foreground_pid` = tcgetpgrp，hook 到达时记下）。**前台进程组只有在上报者本身或它的某个祖先在组里时才算 agent 的**：上报者自报身份（v5 脚本的 `X-Pigeon-Reporter: $$`，pi 扩展报自己的 pid）。⚠️ 别退回"前台是 shell 起的任意作业就记为 agent"：后台跑的 agent（`claude -p … &`、第二个 pi）上报时前台可能是 python REPL 或编辑器，`pigeon send` 会打进去并回车。不报身份的上报者（老脚本，直到下次启动改写）让该 tab 不可打字。agent 被硬杀、没发 SessionEnd 时前台回到 shell，必须拒绝——否则文字会被 shell 当命令执行。这是事实检查不是活动推断，不违反 hooks-only。唯一例外：`pigeon new` 开的 tab 在 agent 首个 hook 之前（信任目录对话框）允许单键 `key`，条件是前台是 shell 起的子进程（进程树 app→[login]→shell→程序，`ProcessAncestry.isShellJob`）；**首个 hook 到达即结束例外，且启动 10 分钟后无论如何失效**（`AgentSessions.launchKeyWindow`）——否则 agent 没装钩子或退出后换了别的程序，键可以无限期发给 tab 里的任何程序。`new` 只往 `initial_input` 写白名单里的 agent 名（claude/codex/pi），首条消息走 send。等待审批/needs_input 时 send 拒绝（文字会落进对话框）。这些守卫都在 `Remote/AgentActions`，CLI 和 iPhone 走同一份（拒绝是类型化值，各自措辞）：send = 粘贴 → 150 ms → **再查一次前台** → 回车（中途 agent 离开前台就不按回车），同一 surface 的 send/interrupt 串行执行；决定（allow/deny/answer）同样经 `AgentActions.decide`。⚠️ 新的远程控制者也必须走这里，别在调用方重写守卫。
- **自审批防护**：变更类命令拒绝来自本 Pigeon 进程树内的调用者（LOCAL_PEERPID + sysctl 父进程链），防止 tab 里的 agent 通过 CLI 批准自己的请求。**fail closed**：`ProcessAncestry.origin` 三值——outside（链走到 launchd 且没经过 app）、insidePigeon、unknown；unknown 也拒绝并说明原因（以前 sysctl 查不到进程就当"不在树内"，发完 `pigeon approve` 立刻退出的调用者就能断链混过去）。父链在 accept 时就走（调用者此时必然还连着），不是读完 body 之后。⚠️ 这只守常规路径，不是沙箱：以用户身份运行的进程总能绕过本机检查（双 fork 脱离进程树、直接改 agent 配置），别把它当安全边界宣传。
- 测试：`bun scripts/remote-e2e.ts`（dev 实例在跑即可；确定性，无 LLM：替身 agent 是 `scripts/remote-e2e-agent.ts`——真正的前台作业，回显输入，并以子进程身份跑 hooks（从 tab 外面发 hook 正是现在被拒的情形）；走真实上报脚本 + 真实 CLI，覆盖会话/回复/事件长轮询（跨运行/外来游标、无 --since 的 --wait、长文本截断）/needs_input/审批允许·拒绝·撤回·交还/提问作答（编号、多选、自己的话、拒绝 approve、看不懂退回通用）与计划批准·打回/进程树拒绝/前台守卫（含 agent 在后台、cat 在前台）/SessionStart 延续/send 的控制字符与未知选项/输出里的转义/关闭开关）。driver：`GET /remote/state`、`POST /remote/enable`、`POST /remote/resolve`（同横幅按钮路径，含 `decision: answer` + `answers`）；`/tabs/activity` 现在接受与 /activity 相同的字段。真实 agent 冒烟用 pi（`pigeon new <dir> pi` → send → events → show）；提问/计划只有 Claude Code 有，验证宿主协议时用 `--model haiku` 在临时目录里跑一次（项目级 `.claude/settings.local.json` 放实验 hook，别碰 ~/.claude 的配置）。

已知改进点：语言一致性 eval 需要 LLM judge；确认应答目前只有 y/N 两态（没有"本次会话总是允许"）；`intent` 缺失时确认文案回落到 "Run: <argv>"（英文）；AI 标题的时间阈值不可配置（标题模型可选，但跟随 agent 的 Provider）。

## 手机端（iPhone 镜像，`mobile` 分支）

手机**不跑终端模拟器**，它控制 Mac 上的：手机上的终端是 Mac 终端的实时副本，双向——手机打的字 Mac 立刻显示，反之亦然。屏幕尺寸以 Mac 的网格为准，手机缩放/平移。连接路径（用户定）：局域网 → 自建 Cloudflare Durable Object 中继 → 打洞直连；目前只有局域网。

- **镜像原理**（`patches/ghostty-mirror.patch` + `Ghostty/SurfaceMirror.swift`）：内核导出按序的变更流——它解析的每个 pty 字节、每次 resize、不经 pty 的变化发 `resync`（配置改颜色、清屏、reset），以及在流中**精确位置**切出的完整快照（Ghostty 自己的 snapshot 格式）。副本恢复快照再依次应用之后的事件，就与终端完全一致。手机端的副本跑的是**同一个** VT 内核（libghostty-vt，`scripts/build-ghostty-vt.sh` → `vendor/ghostty-vt-out`），两边解析逐字节一致——这就是不自己写 VT 解析器的原因；握手时版本（`Ghostty.version`）或快照格式不一致直接拒绝。回调在内核线程、持终端锁时调用：只许拷贝后返回，绝不等任何可能需要终端的东西。
- **扇出**（`Mirror/TerminalBroadcast`）：每个观看者各自的有界队列（`queueBudget` 8 MiB）和各自的快照；落后超过预算就退回"需要快照"，**终端永远不等手机**；反复落后的观看者快照间隔拉开（洪水下手机每几秒跳一屏，而不是 Mac 不停地编码 scrollback）。合并排队输出是线性的（一次 drain 合成一个 Data）。
- ⚠️ `patches/ghostty-snapshot-page-capacity.patch`：上游快照的 PAGE 头把"已用行数"当容量写，恢复出的最后一页恰好是满的——到 scrollback 上限时副本比终端早一页裁剪，两边的历史从此对不上（mirror-e2e 的 scrollback 上限用例就是查这个）。补丁加了可选记录 tag 11 `page_row_capacity`；没有这个补丁的解码器会把它当未知记录跳过、照样能解码，但到上限时又会分叉——所以格式"兼容"不等于副本正确。
- **内核版本带补丁指纹**：`scripts/toolchain.env` 的 `ghostty_kernel_version` = tag + 所有 `patches/*.patch` 的哈希（`1.4.0+pigeon.<12 hex>`），build-ghostty.sh（`-Dversion-string`）与 build-ghostty-vt.sh（`-Dlib-version-string`）都用它构建；Mac 报 `Ghostty.version`（ghostty_info），手机报 `ReplicaTerminal.kernelVersion`（vt build info），握手不相等就拒绝。所以改了任何补丁，**两个内核都要重建**（否则 dev 实例会拒绝手机）；两个构建脚本先用 `ghostty_patches_applied` 确认 vendor 里每个补丁都已打上，否则拒绝（指纹算的是 `patches/`，不是实际构建的源码树）。这个版本号也会出现在终端里程序看到的 `TERM_PROGRAM_VERSION` 与 XTVERSION 中（合法 semver 的 build metadata）。⚠️ 别退回只比 tag：上面那个 bug 就是同 tag、不同补丁的两个内核。
- **链路协议**（`Packages/PigeonLink`，Mac 和手机共用）：Noise（CryptoKit 实现，有标准测试向量）——已配对用 IK，配对用 IKpsk2（二维码里的一次性 secret 作 psk），模式字节绑进 prologue。消息：Hello/Welcome（版本、`Hello.resume` 续传）、Control（JSON，`t` 判别：ready/attach/detach/ack/resync/text/paste/key/select/tabs/detached/error）、StreamFrame（二进制，每流 seq：snapshot/output/resize/closed）；记录 LZFSE 压缩，TCP 上 u16 BE 分帧。⚠️ 解压一步既不产出也不消耗即视为错误（损坏输入曾能让解压器死循环）。
- **Mac 服务**（`Mobile/`，设置 → iPhone，**默认关**）：NWListener 监听全部接口 + Bonjour `_pigeon._tcp`（TXT `id`=macID=Mac 公钥 SHA-256 前 16 字节，`v`=协议版本）；端口存 UserDefaults `mobilePort` 尽量复用（Bonjour 用不了时手机按上次地址找）。它面向网络，所以**与 DriverServer/AgentServer/ControlServer 毫无共享**、自带端到端鉴权——别复用或放宽那三个。准入：未知公钥**不回任何东西**；配对码（`pigeon://pair?v&k&s&n&lan&relay`，二维码）一次性、10 分钟或关掉面板即失效，拍到它的人在失效前都能配对；**设备只在第一条解密成功的消息（`.ready`）之后才登记**（握手过了但不是真持有 secret 的不会留下设备）；握手 10 s 期限；关开关会关掉进行中的握手（generation 计数，否则关闭期间握手的连接能混进来）。Mac 身份与设备列表在 `<config dir>/mobile/{identity,devices}.json`（0600 文件、0700 目录、临时文件 + rename，读不了拒绝写）——**不进 Keychain**（同 credentials.json 的理由）；手机端 Keychain 可以用。取消配对立即切断该设备的活连接。
- **每台手机的连接**（`MobileLink`）：每个 attach 的 tab 一条流；流控是每流 1 MiB 在途窗口（发出未 ack），超了就停止从订阅取帧，由 broadcast 把它退回快照——不在这里堆帧；输出按 128 KiB 切块。断线后流保留 120 s，重连带 `Hello.resume` 从最后应用的帧继续，不重下 scrollback；resync 复用序号（不留空洞）。锁：状态在 `lock` 下，绝不持锁调内核或 await；内核线程来的 wake 只拿 `wakeLock`（读个指针），所以忙碌的 `lock` 永远卡不住终端。tab 列表由变化信号推送（`TabManager.registryChanged`、`AgentSessions.changes`、tab/group/manager 的 objectWillChange、surface 的 title/pwd、AppSettings），0.15 s 合并，不轮询。
- **手机输入**（`Ghostty/RemoteInput.swift`）：按键用 macOS 虚拟键码走 `ghostty_surface_key`，内核按终端当前模式编码（Kitty 键盘协议、应用光标键…）与真键盘完全一样；打字走输入法提交文字的路径（`\n`→Enter、`\t`→Tab，其余控制字符丢掉）；粘贴走粘贴路径，先把 CR/CRLF 归一成 `\n`，再**拒绝** C0（`\n`/`\t` 除外）、DEL、C1 并回 `.error`（`\e[201~` 能提前结束 bracketed paste）。**⌘ 一律拒绝**（Mac 上 ⌘ 组合是 app 快捷键，⌘W 会关 tab）。Alt=Meta：用 `ghostty_surface_key_translation_mods` 报告为 Alt 的那侧 Option 发；两侧都不是 Alt（`macos-option-as-alt` 关）就退回"先发 Esc 再发键"。已知限制：Kitty 键盘协议下这个退回发的是 Esc + 键而不是带 alt 修饰的编码。
- ⚠️ project.yml **不声明 `NSBonjourServices`**：Pigeon 是终端里所有程序的"责任进程"，声明了会限制它们的 Bonjour 浏览；`NSLocalNetworkUsageDescription` 已有。
- **屏幕模型**（`PigeonReplica/ReplicaScreen`）：用 libghostty-vt 的 render state 把副本变成 `ScreenFrame`（每格文字/宽度/颜色/属性、光标、scrollbar），按 dirty 跟踪只重建变了的行。手机的视口是本地的（Mac 的视口不动）；手机能显示的行比 Mac 多时用 overscan 取视口上方的行（`overscanAbove`、`frame.rowsAbove`，`cursor.y` 按含 overscan 的行计，`plainText` 只含视口）。同步输出（mode 2026）期间保持开始时那一帧，最多 1 s（`holdLimit`），绝不改副本自己的 mode。视口往上滚时还能抓视口下方的行（`overscanBelow`、`frame.rowsBelow`）。
- **按手机宽度重排**（`PigeonReplica/Reflow.swift` + `PhoneLayout.swift`，有单测）：`reflowed(toColumns:)` 把软换行连起来的逻辑行按新宽度重新折行（宽字符不拆、光标留在原字符上）。`PhoneLayout` = 一次抓取（视口 + 上下 overscan）重排后的窗口：**从第一个行首开始**（抓取的第一行可能是上一行的续行，丢掉第一个行首之前的部分——所以窗口怎么滑，屏幕上的行都不变；只有比任何抓取都长的行才从半截开始排，`startsMidLine`），**到内容结束处为止**（光标或最后一行有内容的行，Mac 网格底部的空行不算），给出视口顶行落在哪一行（`anchor`）、Mac 屏幕顶行落在哪（`screenTop`）、窗口外 scrollback 的估算（`ratio`、`placement`），以及下一次抓取需要多少 overscan。⚠️ 锚点就是副本自己的视口：往上滚了的视口被 VT 内核钉在它的行上（新输出、裁剪 scrollback 都不动它，单测验证），所以不需要 tracked grid ref；视口能钉住的最低位置是 `total - length - 1`（再低就是"在底部"，会跟随输出）。
- **coding agent 会话**（`PigeonLink/LinkAgent.swift` 的 `Link.Agent` + Mac 的 `Mobile/MobileAgentFeed`）：手机 `watch(tab)`/`unwatch(tab)` 一个 agent tab，Mac 先推全量（`Update.reset`），之后在 AgentSessions/审批/tab 变化信号上（0.15 s 合并，不轮询）只推变化的状态与新增/变化的对话轮（`Exchange.id` 稳定）；手机侧 `Link.Agent.View.apply` 合成视图。请求（审批/提问/计划）带全文与解析好的题目/计划，看不懂的提问同 Mac 一样 `allowIgnored`。手机的动作 `act(id, send|interrupt|decide)` 回 `acted(id, error)`，走 `AgentActions`——与 CLI 完全相同的守卫，审批记为 "from the iPhone"。观看按连接记，连接结束即全部撤销；手机重连后重新 watch。Mac 收到只该由 Mac 发出的消息（`.agent`/`.acted`/`.tabs`…）直接断开连接。
- **发现**（`PigeonPhone/MacFinder`）：Bonjour 的 TXT `id` 谁都能声称，所以收集全部匹配（0.3 s 收拢）+ 配对码里的地址提示逐个试；握手由 Noise IK 认 Mac 的公钥，冒名者握不过；只有 `.refused`（版本/内核不一致）才停止搜索，不应答的冒名者靠握手期限（关掉传输）跳过——mobile-e2e 用 `dns-sd -R` 注册一个永不应答的冒名服务来验证。
- **iPhone app**（`ios/`，SwiftUI + UIKit 终端视图）：配对（扫码或粘贴链接）后 Mac 记录存 Application Support 的 macs.json，手机私钥按 Mac 存 Keychain（ThisDeviceOnly）；前台连接、指数退避重连，进后台断开（流保留，回前台续传）；终端视图要流时还没连上（冷启动直接进 tab、重连中点进 tab）就**等连上再挂接**（`MacSession.stream(for:)`，途中掉线也重来；视图离开即取消）——以前只试一次，失败后终端永远空白，打字却照样发到 Mac（打字不走流）。终端视图（`ios/Sources/Terminal/TerminalView{,+Fit,+Grid}.swift`）两种布局，右上角菜单切换（Fit to Phone / Mac Layout，shell tab 与 agent tab 的终端各存一个 UserDefaults 键：`terminalLayout` / `agentTerminalLayout`）：**fit（shell tab 默认）**= 主屏幕按手机宽度重排（PhoneLayout），字号捏合调整（7–30 pt，跨启动保留），列数不超过 Mac 的；跟随输出时内容末尾贴在键盘栏上沿（键盘收起时贴在 Home 指示条上方；跟随与 clear 规则都按 `contentInset.bottom` 之上的可读高度算），但 Mac 屏幕顶行不会被推出手机屏幕顶部，除非它下面的内容超过一屏（`clear` 之后提示符在顶，像终端一样）；往上滚时位置 = 副本视口 + `sub` 重排行 + `frac` 点，每帧把 contentOffset 放回这个位置，所以新输出、上方估算的变化都不会挪动屏幕上的内容；canvas 只画可见部分上下各留半屏。**grid** = Mac 网格原样，按宽度适配字号（捏合放大后平移）；**agent tab 的终端默认 grid**——Claude Code 在主屏幕上按 Mac 宽度画分隔线和框，重排到手机宽度后折成好几行、段落参差，反而不如原样网格好读。**备用屏幕（vim/htop/less）永远是 grid**（程序按 Mac 尺寸排版），期间布局按钮与菜单里的选择禁用，退出后回到该 tab 种类的偏好布局。终端**铺满全屏**：滚动视图在导航栏和 Home 指示条下面（滚到栏下的文字由 iOS 淡出），`contentInset.top` = 安全区（含导航栏），第一行在栏下沿——凡是"offset 0 是顶"的计算都改按 `readableTop`。**键盘由视图自己避让**（`.ignoresSafeArea(.keyboard)` + `TerminalView.updateInsets`，同 UITextView）：`contentInset.bottom` 取 Home 指示条区域（只算视图真正伸进去的部分）与键盘栏在屏幕上的实际位置两者中更高的那个。⚠️ 别交还给 SwiftUI 的键盘避让：软键盘时系统报的键盘 frame 按键盘栏"单独在屏幕底部"的高度算（按键行 + 指示条，比在键盘上方时高 34 pt），SwiftUI 据此缩视图，最后一行时而压在键盘栏下 12 pt、时而上方空出 34 pt 的带子；键盘栏是视图自己的，它的位置是准的（ios-e2e 断言终端底 = 键盘栏顶）。周围（导航栏、状态栏、键盘、键盘栏）取终端背景色与它的明暗（`preferredColorScheme`，没有帧之前用上次的背景色），导航栏上一个按钮一下切换 Fit/Mac Layout。CADisplayLink 取帧，只重画变化的行；键盘 = 系统键盘 + 键盘栏（esc/tab/ctrl·alt 锁存/方向键/常用符号/粘贴/收起；`flexibleHeight` + 约束到安全区——接硬件键盘时它单独在屏幕底部，否则会压在 Home 指示条和圆角上）+ 硬件键盘（⌘ 留给 iOS；Ctrl-Space 照常给终端——iPhone 上它不切输入法，接硬件键盘时打出的是空格；切换靠地球键/Caps Lock）。**系统输入法**（`TerminalView+TextInput`）：视图是 `UITextInput`，给 UIKit 的文档只有正在组的字（不组字时为空，键盘读不到可"纠正"的上文），组字画在光标处（终端字体、下划线，转换中的部分加粗），提交时才发给 Mac 一次（作为文字发送，不消耗键盘栏锁存的 ctrl/alt）；组字期间硬件键盘的键全归输入法；键盘栏的键、粘贴、收起键盘先按原样提交组字（并通知 `inputDelegate`）。⚠️ 别改回 `.asciiCapable`：它把中文/日文/韩文键盘从地球键里整个去掉。⚠️ 发给 Mac 的 text/key/paste 走 `MacSession` 的单一发件队列：以前每条消息一个 Task，打字和紧接的按键可能乱序到达。⚠️ **从 app 外打开的 `pigeon://pair` 链接只询问不配对**：任何 app/网页都能打开这种链接，直接配对就会让手机连上陌生人的"Mac"并把打的字发给它；确认页显示 Mac 名字与密钥指纹（`PairingCode.fingerprint`，macID 前 80 位，Mac 在二维码下方显示同一串），用户确认才配对，关掉 sheet = 拒绝；链接里的名字解析时就清洗（`PairingCode.cleanName`：去掉控制/格式/分隔/私用字符、折叠空白、最多 64 字符），确认页名字最多两行、指纹在单独的带标签框里——否则换行或 bidi 字符能在名字里伪造一行假指纹。扫码配对失败后扫描器会忽略那个失败的码（否则重建的扫描器立刻再读到同一个码，循环重试）。在配对页里扫码/粘贴是用户自己的动作，直接配对。
- **agent tab 的聊天界面**（`ios/Sources/Agent/`）：有 coding agent 的 tab 默认打开为原生聊天（导航栏中间是 Chat/Terminal 切换）：对话气泡（回复按 PigeonText 的 Markdown 排版）、状态行（工作中计时；needs_input 时提示并给 "Open Terminal"）、审批/提问/计划卡片（与 Mac 横幅同样的作答规则）、输入框 + 停止按钮。发出的消息先作为待发气泡留在 outbox：Mac 拒绝就退回输入框并显示原因；Mac 收下后标为已送达，等 agent 的 hook 报出这条 prompt（或之后开始的一轮结束）才换成正式对话轮。`MacSession` 按 tab 引用计数 watch，watch/unwatch 串成一条 Task 链（否则快速进出时 unwatch 会追上 watch）。⚠️ `HomeView` 里 `TerminalScreen(...).id(tab)`：导航路径替换最后一项时 SwiftUI 会复用视图，`@StateObject` 的聊天模型会属于上一个 tab。
- **iPhone app 的自动化**（`ios/Sources/App/Automation.swift`，只在 Debug 且以 `-PigeonAutomation YES` 启动时生效）：脚本把命令 JSON 写进 app 数据容器的 `Documents/automation/inbox/`，再 `simctl spawn <dev> notifyutil -p dev.ahpx.pigeon.mobile.automation`；app 按文件名顺序执行，状态与画出的屏幕写到 `Documents/automation/state.json`（每条命令后、每画一帧、每次组字变化时重写；`state` 命令会让 app 跑一遍收件箱，所以**只想读不想触发**时直接读文件）。命令：pair/open-link/confirm-pairing/cancel-pairing/open/home/type/key/paste/tap/bar/zoom/pan/scroll {row?|by?}/forget/state，聊天：view {mode: chat|terminal}/agent-send/agent-interrupt/agent-decide（state 里有 `chat`）；输入法：compose {text, selected?}/ime-insert {text}/commit（直接调输入法会调的 setMarkedText/insertText/unmarkText；state 的 `terminal.composition`）；滚动：`screen.scrollLanded` = scroll 命令刚落下时显示的重排行（之后的帧重新定位也不该变）；`terminal.frame`/`insets`/`bottom`/`keyboardBar` 是几何（`keyboardTop` 来自系统键盘通知，见上，不可信）；布局：layout {mode: fit|grid}（写当前 tab 种类的偏好）/font {size}（state 的 `screen.layout`、`screen.fit`：重排后的逻辑行、屏幕上的行、光标、列数；每次写 state 都重算，滚动也会变）。键盘栏按钮按 id 用 `sendActions` 点真实按钮。⚠️ 别改成 URL scheme：iOS 对每次 `simctl openurl` 都弹"Open in Pigeon?"，命令行答不了（试过）。⚠️ `simctl launch` 碰到**已经在运行**的 app 只把它拉到前台，沿用旧进程和旧参数：Simulator 恢复出来的或手点开的实例没有 `-PigeonAutomation`，自动化就是关着的（表现为 state.json 不更新、inbox 不被取走，像是"冷启动后自动化没起来"）。先 `simctl terminate` 再 launch（ios-e2e 就是这样），或用 `simctl launch --terminate-running-process`。⚠️ `xcodebuild test`（重装 app）会把 app 的数据**搬到新的容器路径**（内容跟着走），之前 `get_app_container` 拿到的路径不再更新——要重新查。
- 构建：`PigeonLink` 是独立 SwiftPM 包，Mac app 只依赖它，**不需要为 iOS 构建任何东西**（没有 `vendor/ghostty-vt-out` 也能编 app，2026-12-13 挪开 vt-out 全新构建验证过）；`PigeonKit`（依赖 ghostty-vt xcframework）只给手机 app 和测试替身用。iPhone app：`xcodegen generate --spec ios/project.yml` → `xcodebuild -project ios/PigeonMobile.xcodeproj -scheme PigeonMobile -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -derivedDataPath ios/build build`（真机：`-destination generic/platform=iOS`，签名需要用户的开发者账号）。`ARCHS: arm64`：vt 内核只有 arm64 切片（模拟器也是），不钉的话 "Any iOS Simulator" 会去链 x86_64 而失败。
- 测试：`bun scripts/mirror-e2e.ts`（driver `/mirror/*` 直接订阅，无网络无加密，只测内核流和快照格式）、`bun scripts/mobile-e2e.ts`（替身手机 `link-check` 走真 TCP + 真 Noise；driver `/mobile/{state,enable,pair,pair/end,unpair}`，会临时打开 iPhone 开关、结束时恢复并取消替身的配对；agent 会话部分用 remote-e2e 的替身 agent：watch/全量/增量、send/interrupt/审批的作答与拒绝；link-check 的 `watch|unwatch <tab>`、`agent <tab>`、`act <Action JSON>`），`bun scripts/ios-e2e.ts`（真 app 在模拟器里对 dev 实例：fit 布局（长行完整、不超右边、提示符在最后一行、clear 后屏幕顶在顶、字号变大重排更窄、往上滚时新输出不挪动画面、长短行混排时每滚 5 行画面恰好移 5 行、回到底部继续跟随、smcup 显示为网格再回来、agent tab 的终端是网格；截图 /tmp/pigeon-ios-{fit,grid}.png）、聊天界面的发送/审批/提问作答（截图存 /tmp/pigeon-ios-{chat,approval,question}.png）、链接确认/取消/配对、tab 列表、画面 = Mac 视口、tput 网格、点按聚焦与键盘不挡终端、键盘栏 ctrl 锁存、键盘栏的键完整且不压 Home 指示条、输入法（组字不发、提交一次、键盘栏的键先提交、提交不消耗锁存）、**真实拼音键盘**（UI 测试 `ios/UITests/InputMethodUITests`：英文软键盘的双空格不变句号、引号是直的、两个连字符不变破折号；点地球键切到简体拼音、点字母键组字、点候选词或空格键（"选定"）提交、组字中删除、不组字时"换行"执行这一行；Mac 只收到汉字且各一次，组字画在光标处，截图 /tmp/pigeon-ios-ime.png）、打字/粘贴/ctrl-C、（Mac Layout 下）scrollback 行与 Mac 一致、跟随输出、放大后横向平移/滚动/打字时光标列自动露出、进后台再回来、Mac 开关关了又开、冷启动重连；每次重新 xcodegen、重装 app，结束时两边取消配对并恢复开关），都需要 dev 实例和 `vendor/ghostty-vt-out`；`swift test --package-path Packages/PigeonLink`。UI 测试的坑（都踩过）：⚠️ XCTest 的 `typeText`/`typeKey` **绕过输入法**直接插入文字（Safari 里也一样），只有点屏幕键盘的键才经过拼音；地球键是 `buttons["Next keyboard"]`，它的 value 是**下一个**键盘的名字，判断当前键盘看回车键 label（拼音是"换行"、英文是"return"）；候选词是 `cells["你好"]`。测试启动 app 时 open 命令放在收件箱里等它冷启动执行（只写不通知）。跑过 XCTest 后模拟器改成屏幕软键盘（不再是硬件键盘模式）。`TEST_RUNNER_` 前缀的变量要放在 xcodebuild 的**环境**里；跳过的测试也是 exit 0，所以要匹配 "passed" 行（在 stderr 里）。⚠️ 读 Mac 行时提防 zsh autosuggestions：重复的前缀会让上次跑过的整行作为灰字建议出现在 `/text` 里，所以每次用新的随机标记开头。⚠️ SwiftPM 不跟踪 binaryTarget 库的变化：重建 vt 之后 `swift build` 仍说 up to date、继续用链接着旧内核的工具——两个 e2e 都经 `scripts/pigeonkit-build.ts` 构建，它先删掉比库旧的产物（已踩过：针对内核修复写的用例在没修的内核上也"通过"）。iPhone app 的 Xcode 构建同理：ios-e2e 删掉链接时间早于模拟器切片库的 app（看 `Pigeon`/`Pigeon.debug.dylib` 的时间，bundle 目录自己的时间不会变）。

## 自动化测试（驱动服务）

**改 UI/交互后必须用驱动服务自测**，不要靠 AppleScript 或肉眼。app 内置一个 localhost HTTP 驱动（`Automation/DriverServer.swift` + 按功能拆出的 `DriverServer+{Links,Remote,Titles,Git,Keys,Pointer,Mirror,Mobile}.swift`；这些文件的头注释即该组路由的协议，主文件的协议注释缺约 20 条路由，以 `switch` 为准），**Release 根本不编译它**（project.yml：Release 的 `EXCLUDED_SOURCE_FILE_NAMES: DriverServer*.swift`，Debug 定义 `PIGEON_DRIVER` 条件，AppDelegate 的启动调用包在 `#if PIGEON_DRIVER` 里——这是"不用 #if DEBUG"约定的唯一例外：要的是二进制里没有这段代码，不是运行时行为），运行时还要 `AppVariant.isDev` 且设了 `PIGEON_DRIVER_PORT` 才启动，只绑 127.0.0.1。新加的 driver 路由文件要命名为 `DriverServer+*.swift`，否则会被编进 Release。⚠️ 驱动能往终端打字、还会经 `/agent/info` 交出 agent token，所以和 AgentServer 一样（只是不要 token）：**Host 必须精确是 `127.0.0.1:<port>`/`localhost:<port>`、不能带 Origin 头**，否则拒绝——网页可以不经预检跨域 POST text/plain，DNS rebinding 还能让它同源（curl、pigeonctl、eval harness 天然满足）。启动会等 listener 真正 ready 才报 listening（NWListener 的 bind 冲突只在 state 回调里报，否则 pigeonctl 可能在跟另一个实例说话）。`scripts/pigeonctl` 是包装——**Bun 脚本**（命令集不变；参数作为 JSON 值发送，名字/文本里有引号反斜杠也原样到达；驱动报错时打印错误信息并 exit 1；只按可执行文件路径找/停 dev 实例，绝不按名字；`scripts/pigeonctl` 不带参数打印完整用法）：

```sh
scripts/pigeonctl launch          # 启动 dev 实例（open --env 传驱动端口；只管 dev，不碰生产版）
scripts/pigeonctl state           # 全部窗口的 tab 列表 + windows 数组 + resizeIncrements（JSON）
scripts/pigeonctl new-window / select-window <windowNumber>   # 多窗口
scripts/pigeonctl new-tab / select <id> / close <id>          # tab id 跨窗口寻址
scripts/pigeonctl type 'text'     # 只粘贴文本（不回车，/input/text）
scripts/pigeonctl run 'echo hi'   # 输入命令并回车
scripts/pigeonctl key enter|escape|tab|up|down|ctrl-c|cmd-w|...  # cmd-x 走 ghostty 键位路径
scripts/pigeonctl text            # 读回整屏文本（含 scrollback）—— 断言用这个
scripts/pigeonctl text --viewport # 只读当前可见视口（GET /text?viewport=1）—— 断言滚动停在哪
scripts/pigeonctl sidebar [show|hide|<width>]  # 侧边栏状态/折叠/宽度
scripts/pigeonctl move <id> <index> / rename <id> <名字>  # 排序、重命名（空名字恢复 shell 标题）
scripts/pigeonctl summarize <id>  # AI 总结该 tab 的标题（同右键 Summarize Title）
scripts/pigeonctl icon <id> <code> / group-new <名字> / group-assign <tabid> <groupid|none> / group-expand <id> <true|false>
scripts/pigeonctl search 'term'   # 打开搜索并查询；search next|prev|close 导航/关闭；无参读状态（count/index/current rect/visible rects）
scripts/pigeonctl browse <root> [preview-file]   # 文件浏览器（/browser/open；每次请求都是全新的浏览器）
scripts/pigeonctl history         # 开关 agent 消息历史（⌘L）
# 另有：/agent/provider 配置 Provider+key（测试 agent 用 scripts/eval 的进程内 mock LLM）、/kernel 与 /kernel/load（Terminal 设置页 appear 时做的事；GET 带 writeError）、
#      /scroll/atbottom（与 "Jump to latest" 同源）、/ui/open-settings、/outline/state、/git/*（见下）
# ⌘+点击链接：curl -X POST 127.0.0.1:8790/input/click -d '{"x":150,"y":12,"cmd":true}' → GET /links/menu（坐标是 surface 内的 point，列宽/行高见 state 的 resizeIncrements）
scripts/pigeonctl reload-config             # 重载 ~/.config/pigeon/config
scripts/pigeonctl settings ['{"labelStyle":"fullPath"}']   # 读/改设置（labelStyle iconCategory appearance accentHex）
scripts/pigeonctl screenshot x.png  # 用 state 里的 windowNumber 精确截窗口
scripts/pigeonctl quit
```

其他自动化测试（都只碰 dev 实例或临时目录）：

```sh
scripts/unit-tests          # 单测：swiftc 直接编只依赖 Foundation 的 app 源文件 + tests/unit/（先把 PigeonText 编成静态库链进来），不起 app，临时 home
bun scripts/git-e2e.ts      # Git 面板端到端：建临时仓库，走 /git/* 验状态/行数/历史/行与提交 diff/stage/unstage/refresh/discard/stage all/commit
bun scripts/remote-e2e.ts   # 远程控制（见上）
bun scripts/zsh-integration-test.ts  # agent 入口的 zsh 侧：PTY 里的真实交互 zsh + 假 AgentServer，不需要 app
bun scripts/approval-ui-e2e.ts      # 审批横幅的卡片按人的方式操作：点选项、在 Other 里打字（重绘时不丢焦点、之后还给终端）、Submit/计划/拒绝
bun scripts/shortcuts-e2e.ts        # 终端聚焦时各快捷键归谁（/input/shortcut）：⌘F/⌘G/⌘B 走菜单，⌘K/⌘J/⌘L 由视图打开，⌘T 走内核绑定
bun scripts/mirror-e2e.ts           # 镜像保真：副本（libghostty-vt）= 新快照，含宽字符/超链接/scrollback 上限裁剪/备用屏/reflow/中途加入/配置重载
bun scripts/mobile-e2e.ts           # iPhone 链路：替身手机 link-check 走真 TCP + Noise，配对/tab 列表/输入/流控/续传/取消配对
bun scripts/ios-e2e.ts              # iPhone app 本体在模拟器里（构建、装、配对、镜像、键盘、滚动、前后台）；--no-build 复用 ios/build
/usr/bin/swift test --package-path Packages/PigeonLink   # 链路协议单测（Noise 向量、编解码、损坏输入、Link.Agent）+ PigeonText
scripts/eval                # agent eval（见 Agent 节与 evals/README.md）
```

Git 面板路由（`DriverServer+Git.swift`）：面板的行和按钮 driver 点不到，所以 `/git/open`、`/git/close`、`GET /git/state`、`POST /git/{select,selectCommit,stage,unstage,discard,stageAll,refresh,commit}` 直接调打开着的面板模型（`GitRepoModel.latest`，面板开着时的弱引用）上按钮调的同一批方法。动作立即返回、在后台跑，轮询 `/git/state` 直到 `refreshes` 计数增长再断言。

典型断言流：`run 'echo marker-$((6*7))'` → sleep → `text | grep marker-42`。截图看视觉，text 做断言。注意：

- **必须用 pigeonctl launch 启动**。从后台 shell 直接 exec 二进制会得到无头进程（SwiftUI 场景不实例化、NSApp.windows 为空），这不是 bug 是 macOS 行为。
- 新建 tab 后要等 shell 出 prompt 再 `run`（约 0.5-1s），否则输入会混进启动 banner。
- 所有驱动请求在主线程处理，直接调 TabManager / SurfaceView，与真实交互同路径（但绕过了 AppKit 事件层）。快捷键归属用 `POST /input/shortcut {key, mods}`（`DriverServer+Keys.swift`）：合成 NSEvent，按 AppKit 的顺序先给 key window 的视图层级、再给主菜单，返回 `handledBy`（window/menu/none）和期间发出的 Pigeon 通知——"内核默认键位吞掉菜单快捷键"这类问题不用真键盘、也不用 app 在前台就能测。`/input/key cmd-x` 是直接交给内核，测不到这一层。
- Pigeon 自己的 SwiftUI 控件（审批卡片等）driver 原本点不到：给控件加 `.driverFrame("id")`（`Workspace/DriverFrame.swift`，Release 里是空操作），`GET /ui/frames` 报出它在窗口里的位置，`POST /input/mouse {x,y}` 合成点击、`POST /input/type {text}` 向当前 first responder 打字，`GET /input/responder` 看谁拿着键盘（`DriverServer+Pointer.swift`；事件经 `NSWindow.sendEvent` 派发，app 不用在前台）。
- ⚠️ 驱动的 `/input/key` 发 ctrl-u/ctrl-c 之类组合键时，键码可能以 CSI-u 片段形式漏进 zle 缓冲区（表现为行里出现 `;5u` 字样、行没被清掉）。测试要清行时别依赖 ctrl 键，改用 enter 把行跑掉或开新 tab。
- 确认对话框（关 tab/关窗/退出/剪贴板）driver 点不到。⚠️ **绝不能用 `tell process "Pigeon"`**：dev 和生产版的进程名**都是** "Pigeon"，按名字寻址会落到生产版窗口上（点掉的可能是用户真实会话的"关闭/退出"确认）。只能按 pid 定位 dev 进程：
  ```sh
  PID=$(pgrep -f "Debug/Pigeon.app/Contents/MacOS/Pigeon$")
  osascript -e "tell application \"System Events\" to tell (first process whose unix id is $PID) to click button \"...\" of first sheet of window 1"
  ```
  （本机已授权辅助功能。）但在 macOS 26 上 System Events/AX 可能根本看不到 dev 实例的窗口（2026-12-12 实测如此），所以**优先用 driver 路由**验证逻辑。需要真实按键事件时只能用 `CGEvent.postToPid(<dev pid>)` 投给 dev 进程，**绝不全局 post**（会打进当前前台的任何 app，包括生产版），而且 dev app 必须在最前面。driver 的 `/tabs/close` 永不弹确认（测试确定性）；`pigeonctl quit` 按可执行文件路径 pkill，也不走确认。
- 看 dev 实例日志：`/usr/bin/log show --predicate 'subsystem == "dev.ahpx.pigeon"' --last 5m`（dev/prod 共用这个 subsystem、进程名也相同；只看 dev 用双引号让 pid 展开：`/usr/bin/log show --predicate "subsystem == \"dev.ahpx.pigeon\" AND processIdentifier == $PID" --last 5m`）。⚠️ 这个 zsh 里 `log` 是内建命令，必须写全路径 `/usr/bin/log`。

## 当前状态与路线图

已实现：垂直 Tab 侧边栏（多 tab、切换保活、关闭、拖拽排序（组内）、右键重命名（customTitle 覆盖 shell 标题）、cmd+T/W、cmd+1-9 走 ghostty 键位；拖拽调宽 160-420、拖到 <120 或 ⌘B 折叠，状态持久化在 UserDefaults，`WorkspaceState`）、**cmd+F 搜索回滚缓冲区**（⌘F 归菜单 Find 所有：Ghostty 默认把 ⌘F 绑给 start_search，而 AppKit 先把快捷键给视图再给菜单，所以 `SurfaceView.performKeyEquivalent` 必须把裸 ⌘,/⌘F/⌘G 让给菜单——以前终端聚焦时 ⌘F 被内核吞掉、毫无反应；前端实现——**保留这套实现，不迁移到内核原生搜索**（v1.4.0 有 START_SEARCH 等；2026-12-13 定），只用了一个自加的内核 API `ghostty_surface_grid_origin`：`SurfaceSearch.swift` + `Workspace/Search/` 用 SCREEN 空间 rectangle read_text 分块 dump——rectangle 模式一屏幕行一输出行，绕开软换行合并；宽字符列映射用 wcwidth 前缀和（进程需先 `setlocale(LC_CTYPE,"UTF-8")`，GUI 进程默认 C locale 会把 CJK 算成窄字符）；跳转用 `binding_action` 的 scroll_to_bottom 锚定 + scroll_page_lines 精确滚行；高亮是 SwiftUI Canvas overlay，位置来自 read_text 返回的视口 offset（row*cols+col）+ `ghostty_surface_grid_origin`（`patches/ghostty-grid-origin.patch` 导出：内核 size 状态里当前的左/上 padding，单位 point，已含 DPI 缩放与 window-padding-balance，两个轴都用它）。⚠️ 别退回 `ghostty_config_get("window-padding-y")`：它是两侧值的结构体，config_get 永远读不出来（于是恒用回退值 2，window-padding-y 一改高亮就错位），而且就算读得出也算不上 balance 和 DPI；也别退回 read_text 的 tl_px_x 推左边距；搜索框是 NSTextField 包装（SwiftUI FocusState 抢不过终端 NSView 的 first responder），Esc/Enter/⇧Enter 走 `doCommandBy`，⇧ 判定读 `NSApp.currentEvent`（类属性 modifierFlags 是物理键盘状态，合成事件测不到）。⚠️ 依赖 `patches/ghostty-screen-point-clamp.patch`：上游 Point.pin 把 SCREEN 空间 y 也钳到视口行数，scrollback 寻址全塌缩；补丁只对 active/viewport 钳 y。⚠️ 选区 coord 用 EXACT——TOP_LEFT/BOTTOM_RIGHT 返回的 pin x 不在行边缘，rectangle dump 会塌成一列。已知限制：跨软换行边界的匹配搜不到；输出滚动时全局匹配列表会陈旧（视口高亮每 400ms 自刷新）；匹配上限 2000）、**"Jump to latest" 按钮**（`ScrollToBottomButton`：订阅 `SurfaceView.scrollbar`，即内核每次滚动位置变化后推送的 GHOSTTY_ACTION_SCROLLBAR（总行数、视口偏移、视口长度），`offset + length >= total` 即在底部；driver `/scroll/atbottom` 读同一个值。⚠️ 别退回轮询：以前每个可见 tab 每 0.5s 二分 read_text 再比对末行文本，又贵又会在新 tab 上误显示）、窗口配色与终端主题统一（hiddenTitleBar 全铺背景色）、分组（TabGroup：折叠/改名/删除，右键 Move to Group，侧边栏空白处单击新建组并行内命名（空名=取消），拖拽 tab 到组头或组区域直接入组（高亮提示），组内拖拽排序，用户建的空组保留到手动删除；**按目录自动分组**（General 开关，默认开）：跟随 OSC 7 pwd 变化，cd 进目录即加入/创建以目录名命名的组，顺序是：该目录自己的 auto 组（`TabGroup.autoPath` 按路径匹配）→ 同名的**用户**组（只作为客人加入，不打 autoPath，永远不会被清掉）→ 新建该路径的 auto 组；⚠️ 别改回"按名字复用并打上 autoPath"：用户组会被悄悄变成 auto 组、第一次空了就被删，两个 `src` 目录还会共用一个来回改路径的组。cd 回 home 出组，auto 组空了即清（每次组变化都检查——拖拽/菜单/driver，不只 cd）；只对真实 cwd *变化*反应，所以手动分组保持到下次 cd（`TabManager.autoGroup`）；新建组名取最小空闲的 "Group N"；driver /state 的每个组带 `autoPath`（null=用户组））、**命令面板**（⌘K——**有意覆盖** Ghostty 默认的 clear_screen（2026-12-13 定），在 `SurfaceView.performKeyEquivalent` 里显式拦截、不交给内核，与 ⌘, 同理；`Workspace/Palette/CommandPalette.swift`；zoxide 最近目录每次打开在后台只查一次，改查询时选中项回到最佳匹配）、**文件浏览器**（⌘J，`FileBrowser.swift`：目录在后台只列一次，fd 搜索按字面匹配（`--fixed-strings` 且查询放在 `--` 之后），预览带语法高亮、慢结果绝不覆盖后选的文件、文件夹/FIFO 等特殊文件不读、二进制报真实大小；右键 Open / Open in VS Code（按 bundle id 找）/ Open With…（真弹应用选择框，`App/OpenWith`）/ Reveal in Finder）、**消息历史**（⌘L，`AgentMessageHistory.swift`：本 tab coding agent 的所有 prompt，点击跳到 scrollback 里对应那一次——同名 prompt 按从后往前的序号匹配，先滚动再关浮层）、**Git 面板**（⌘G——**有意覆盖** Ghostty 默认的 navigate_search（2026-12-13 定，用户主要用 ⌘G；⇧⌘G 不再打开面板），归菜单项所有，终端聚焦时 `SurfaceView.performKeyEquivalent` 把它让给菜单；`Workspace/Git/`：左侧变更（Staged 与 Working Tree 分列，部分暂存的文件两边各一行、各自的 diff 和 +/−）+ 提交历史图，右侧 diff；根目录是工作区而不是 `.git`，bare 仓库不打开；**所有 libgit2 操作在 `GitWorker` actor 上串行执行**（libgit2 仓库不能两个线程同时用），`GitRepoModel` 只在主线程应用结果并丢弃被更新请求取代的结果；暂存侧 diff = HEAD blob→index blob、工作区侧 = index blob→磁盘文件；根提交显示为新增；Discard 先确认，已跟踪文件只还原工作区（`git restore <path>`，暂存部分保留），未跟踪文件进废纸篓；stage/unstage/discard 的错误在刷新后仍显示）、OpenMoji tab 图标（56 个精选 128px PNG 分五类打进 bundle，新 tab 随机分配且避开在用图标，右键 Change Icon 弹分类网格选择器；OpenMoji CC BY-SA 4.0 需保留署名）、驱动服务与 pigeonctl、键盘（含基本 IME preedit）、鼠标、剪贴板、标题（默认显示 OSC 7 上报的目录名，custom rename 优先）、按住 ⌘ 显示 tab 跳转序号（cmd+1-9 按侧边栏视觉顺序；app 失去激活时清掉、重新激活时按键盘实际状态重同步——本地 flagsChanged 监听看不到在别的 app 里松开的 ⌘，⌘-Tab 走后徽标会常亮）、光标形状、bell、Ghostty 配置加载、**⌘+点击链接**（`Ghostty/TerminalLink.swift` 解析 + `TerminalLinkMenu.swift` 菜单 + `SurfaceLinks.swift` 裸名兜底：web URL 直接打开；文件/目录在指针处弹菜单——用该类型的默认 app 打开（无注册类型的文本文件回落系统文本编辑器）、Open With 子菜单、Reveal in Finder、Copy Path；内核匹配到但不存在的路径显示 Not found。相对路径按 tab 的 OSC 7 cwd 解析，展开 `~`/`$VAR`（`$PWD`=tab cwd），剥 `:行:列` / `(行,列)` 后缀和 git diff 的 `a/` `b/` 前缀，字面存在的文件优先。**带行号时菜单首项是 "Open in Visual Studio Code at L:C"**（`vscode://file/<path>:L:C`，只适配 VS Code `com.microsoft.VSCode`；Open With 里选 VS Code 也跳行）。两条来源：(1) 内核 link regex 匹配（v1.4.0 起上游 url.zig 已含路径修复：不再把 `Sources/a.swift` 截成 `/a.swift`，支持 `~/`、`$VAR/`、裸相对路径 `src/x.zig:12`——裸路径必须含 `.`，上游有意为之；早期版本由我们的 path-links patch 回移并被上游收编；测试 `zig build test -Dtest-filter="url regex"`）；regex 停在 `(` 前时（`src/a.ts(12,4)`）用指针下 token 补回行号（`addingPointerLocation`）。(2) 内核没接这次点击时（OPEN_URL 回调同步 bump `kernelLinkFollows`，release 前后比对）的**裸名兜底**：取指针下按空白切的 token（quicklook_word 只用来定位格子，它的词边界会切 `:` 和引号；行文本经 `Ghostty.cellWidth` 映射列），剥引号/括号/标点/`ls -F` 标记，再试单空格相连的邻词（`ls` 原样打印带空格的名字，分栏是多空格所以不会误并）；**只认磁盘上存在的**，普通单词毫无反应——这也是它不能做成内核 regex 的原因（高亮在渲染线程跑，不能查文件系统），代价是裸名没有 hover 下划线。只在恰好 ⌘、单击未拖动、TUI 未捕获鼠标时触发。⚠️ 别退回 `URL(string:)`：无 scheme 的路径交给 NSWorkspace 就是 -50 paramErr。⚠️ 菜单必须从 RunLoop block 弹出（`present` 内部 `RunLoop.main.perform` + `CFRunLoopWakeUp`）而不是 GCD main queue 回调里——popUp 是嵌套 tracking loop，GCD 不会重入 drain main queue，wakeup/tick/driver 全会卡住。⚠️ 在 OPEN_URL 回调里同步读屏会死锁（内核 processLinks 持有渲染锁）。driver：`POST /links/resolve {text, token?}`、`POST /input/click {x,y,cmd}`（重放 ⌘ 的 flagsChanged，与真实 ⌘+点击同路径，也走裸名兜底）、`GET /links/token`、`GET /links/menu`、`POST /links/menu/cancel`；本机有人操作时菜单可能被外部事件关掉，断言失败先重跑）。

已实现的防护与窗口行为（2026-08 补齐）：
- **关闭确认三层齐**：tab 关闭（cmd+W/侧边栏 X）问 `ghostty_surface_needs_confirm_quit`（内核折算 confirm-close-surface 配置 + shell integration 的前台进程状态，闲置 prompt 不弹）；窗口关闭（红点）由 `WindowBridge` 的 NSWindowDelegate 转发代理拦 `windowShouldClose`；cmd+Q 走 `applicationShouldTerminate` + `ghostty_app_needs_confirm_quit`。进程退出触发的 close_surface 不弹。⚠️ 两个坑别再踩：(1) 关 tab 必须立刻 `shutdownSurface()`（主动 free 内核 surface）——SwiftUI 要到下一帧才释放 NSView，而关最后一个 tab → 关窗 → 退出确认是同步链，晚释放会让退出误弹"还有进程"；(2) 确认回调里的 `window.close()` 不会再走 `windowShouldClose`，tabs 要在回调里显式 `terminateAllTabs()` 释放，否则退出时二次确认。同理：`close_window` 键位（cmd+shift+W）必须走 `performClose`（与红点同路径），用 `window.close()` 会跳过确认直接杀进程且不释放 tabs；关掉窗口最后一个 tab 时 `forceClose` 要先把该窗口的 `TabManager` 退出 registry（`close()` 跳过了唯一做这件事的 `windowShouldClose`，空 manager 会留在 `TabManager.all` 里，driver /state 多出 0-tab 窗口、key window 回退可能解析到它）。⚠️ 别拿 `windowWillClose` 当兜底：SwiftUI 会对**正在创建**的新窗口发它，会把活窗口的 manager 退掉（试过，已否决）。无窗口时的确认框走 `App/AlertPresenter`：从 RunLoop block 里 runModal（与链接菜单同理，GCD main queue 回调里 runModal 会卡住 wakeup/tick/driver）。
- **剪贴板确认**（`Ghostty/ClipboardConfirmation.swift`，NSAlert + 内容预览）：⚠️ 预览展示**全文**（附长度，可换行可滚动的 scroll view），控制字符显示为 Control Pictures（␛ ␍ …），C1/DEL/bidi/零宽字符显示为 `\u{XXXX}`——别改回截断预览：以前只显示前 1000 字符，危险的尾巴（真正执行的部分）能藏在截断之后，触发警告的控制字符本身也是不可见的。v1.4.0 起剪贴板 API 是 MIME 多表征模型——`read_clipboard_cb` 收到请求的 mime 数组 + list 标志，返回 `ghostty_clipboard_read_result_e`（我们只服务 text/plain）；确认走 `confirm_read_clipboard_cb`，收到 `ghostty_clipboard_confirm_s`（内核已备好内容），批准=用 `ghostty_clipboard_complete_s` 完成请求，拒绝=`ghostty_surface_deny_clipboard_request`；OSC 52 写走 `write_clipboard_cb` 的 content 数组 + `confirm` 参数（拒绝=不动剪贴板，无需完成请求）。内核按 clipboard-read/write 配置决定是否要确认，app 只管弹窗。
- **IME preedit 渲染**：`ghostty_surface_preedit` 同步 marked text（照抄 vendor 的 syncPreedit 时序：keyDown 里 interpretKeyEvents 后 sync、composing 判定含 markedTextBefore）。`markedRange()` 报完整的 marked text 长度（以前少 1，输入法看到的组字是截断的）。
- **窗口尺寸**：上次使用的窗口 frame 持久化（`WindowFrameStore`，UserDefaults 单槽、跨窗口共享后写胜出，与侧边栏状态同一约定；移动/缩放结束/关窗时存 `frameDescriptor`，全屏时不存）；新窗口 attach 时恢复，与已有窗口完全重叠则按 28px 级联偏移。INITIAL_SIZE（config window-width/height，单位 cells）只在没有已存 frame 时应用（即首次启动，chrome 从实际布局测量）；CELL_SIZE → `contentResizeIncrements`，拖拽缩放按字符格吸附。都在 `WindowBridge`。

已知简化（做功能时优先补这些）：
- 无 split
- 关窗确认只显示一句话，不列出具体在跑的进程名（Ghostty 会列）
- WindowGroup 场景恢复会还原上次的窗口数量，但每个窗口都是全新 shell（不恢复 cwd/tab 布局）

已有设置界面（⌘, 打开，SwiftUI Settings scene 分六个 Tab，iPhone 页见"手机端"）：General（标签风格、按目录自动分组开关、AI tab titles 开关、图标分类，`AppSettings`）、Appearance（系统/亮/暗、主题色）、Terminal（内核 GUI 设置：字体=系统等宽字体枚举 Picker、字号滑杆、9 个内置主题卡片（One Dark/GitHub/Solarized/Dracula/Nord/Tokyo Night/Monokai，写完整 16 色 palette）、Match system appearance 开关=亮/暗各选一个主题跟随系统外观自动切换（AppDelegate KVO `NSApp.effectiveAppearance` → 重写托管块+热重载，同时 `ghostty_app/surface_set_color_scheme` 上报内核供 OSC 查询；surface 级观察在 SurfaceView init）、光标、不透明度；`KernelSettings` 写进配置文件末尾的 pigeon-settings 托管块并热重载，块外内容留给手改且被托管块覆盖。⚠️ **只在真实变更时写**：写入由 `KernelSettings` 自己的 `didSet` 触发（值真的变了才写），恢复值期间（init 读默认值、从配置读回时，`isRestoring`）不写；打开设置页（appear 时从配置重新读值，driver `/kernel/load` 同路径）绝不重写配置。别改回视图 `onChange` 驱动写入：读回本身会触发 onChange，把手写在块上方的值（如 `font-size = 17`）钉进托管块，之后每次手改都被它静默覆盖。配置读不了时拒绝写入、Terminal 页红字显示错误（GET `/kernel` 带 `writeError`）——以前 `?? ""` 会把用户配置覆盖成只剩托管块；写入走 `UserFiles`，符号链接配置保持是链接（改目标文件）、保留权限位）、Agent（AI Provider 管理：顶部 Picker 选 Provider（选中即默认），下方只显示选中者的配置——内置 Anthropic/OpenAI/DeepSeek/OpenRouter + 自定义 Provider（URL+模型+key），模型列表不硬编码——key 填好后自动从 /models 端点拉取（改 key/URL 防抖重拉，手动刷新保留），拉到的列表持久化当缓存，API key 每个 Provider 单独存 `~/.config/pigeon/credentials.json`，`AgentSettings`。API key 输入框是 `APIKeyField`：停止输入 0.6 s 后保存（或回车、离开该分区、退出时立即保存），从存储回填不算写入，只有真正改变了存储的保存才触发模型重拉。模型拉取：新请求取代旧请求，结果应用到**响应到达时**的 Provider（不整结构写回，期间改的名字/URL/模型不会被覆盖），base URL 已变就丢弃结果；决策模型的拉取同样丢弃 key 已不是当前存储值的结果。⚠️ credentials.json 读不了/解析不了时**拒绝写入**（`CredentialsStore.load()` 区分"还没有文件"=空 与"读不了"=throw），在 key 输入框下红字显示 `credentialsError`（driver `/agent/provider` 响应也带）——以前会当成空文件，下一次保存只剩一个 key、其他 Provider 的 key 全丢；保存是 0600 的 UUID 临时文件 + rename(2) 原子替换）、Advanced（配置文件路径/打开/重载）。程序化打开设置窗口必须走 SwiftUI openSettings 环境动作（`SettingsOpener` 桥接 + `.pigeonOpenSettings` 通知，经 `Ghostty.App.openSettingsWindow` 发出，请求带 id、第一个看到的 opener 认领——每个窗口都有一个 opener，不认领的话 N 个窗口就开 N 次；与 NewWindowBridge 同一套）—— showSettingsWindow: 等老 selector 在 macOS 26 上已失效；cmd+, 在 performKeyEquivalent 里明确不给 ghostty（它默认绑成 open_config）。

**多窗口**（已实现）：`WindowGroup(id:"main")`，每窗口一个 `TabManager` 实例（`TerminalWorkspace` 的 @StateObject），静态弱引用 registry（`TabManager.all` / `forKeyWindow` / `manager(owning:)`）。ghostty action 通知广播给所有 manager，各自按"surface 归属"过滤（menu 的 nil-object 请求由 key window 的 manager 接）；`forKeyWindow` 在 app 未激活时（driver 的 curl 请求）回退 `NSApp.orderedWindows` 前后顺序。新窗口：⌘N 菜单直接 openWindow；ghostty NEW_WINDOW action → `.pigeonNewWindow` 通知（带 UUID）→ 每窗口一个 NewWindowBridge，静态 claim 集合保证只开一个。`WindowBridge` 的 attach 必须走 NSView 子类的 `viewDidMoveToWindow`（makeNSView 里 async 抓 window 对新开窗口不可靠，会漏装 delegate）。`WindowBridge` 持有 manager 但**不观察**它（coordinator 自己跟 `$selectedTabID`），只在窗口变化时重新订阅（观察 manager 会让任何 tab 的任何变化都重建订阅）；delegate 代理仍在每次 update 时复查。侧边栏状态 `WorkspaceState` 每窗口一份，持久化键共享（后写胜出）。

路线图（用户随时会调整）：手机端（`mobile` 分支：Mac 侧服务与 iPhone app（局域网，含 agent 聊天界面与审批/提问/计划卡片、按手机宽度重排、系统输入法）已完成；下一步 Cloudflare Durable Object 中继 → 打洞直连；真机要用户的开发者签名）→ Agent 打磨 → splits。

## 约定

- **永远不许直接关掉正在运行的生产版 Pigeon**（kill / pkill / kill -9 / AppleScript quit，任何形式都不行）。生产版里跑着用户的活跃会话（pi/Claude Code 等），强杀 = 毁掉用户正在干的事 —— 已踩过一次（kill -9 杀掉带着 4 个 pi 会话的生产版，被用户当场骂）。替换 /Applications/Pigeon.app 的正确姿势：先构建好新 Release 放在 build/ 里，然后**告诉用户，等用户自己退出生产版**，确认进程不在了再 cp 替换。优雅退出的尝试（AppleScript quit + 点确认框）在生产版上也不许自作主张地升级成强杀，失败就停下来问用户。（2026-08-22）

- 与 libghostty 的一切交互收敛在 `Sources/Pigeon/Ghostty/` 里，UI 层不直接碰 C API。
- 参考实现永远看 `vendor/ghostty/macos/Sources/Ghostty/`（Ghostty 官方 Swift 封装，功能齐全）；Pigeon 的封装是它的精简版，补功能时先读它怎么做。
- C 字符串生命周期：`ghostty_input_key_s.text` 等指针字段只在 `withCString` 闭包内有效，不要存。
- 升级 Ghostty：改 `scripts/toolchain.env` 里的 `GHOSTTY_TAG`（新 tag 要求的 zig 变了就一并改 `ZIG_VERSION` 与 `ZIG_MACOS_ARM64_SHA256`），重跑 fetch + build，然后对着 `include/ghostty.h` 的 diff 修编译错误；确认 `patches/` 下的四个补丁（grid-origin、mirror、screen-point-clamp、snapshot-page-capacity）都还能干净应用；snapshot 格式的 golden 测试（`src/terminal/snapshot/testdata`）要过，再重跑 `scripts/build-ghostty-vt.sh` 与 mirror-e2e/mobile-e2e——手机和 Mac 必须是同一个内核版本（握手会拒绝不一致的）。
- `font-family` 是可重复键（回退链）：GUI 切换字体要先写 `font-family = `（空值重置列表）再写新值，否则只是追加 fallback 永远不生效；这类键也无法用 ghostty_config_get 读回，GUI 状态存 UserDefaults。
