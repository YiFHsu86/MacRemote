# MacRemote 开发日志

[2026-12-16] 创建项目：Package.swift、readme.md、deploy.md；PRD/MacRemote.md 写入需求与开发计划
[2026-12-16] RemoteKit：BinaryIO、Framing（类型+长度帧，握手帧 1 KB 上限）、SecureChannel（PSK + X25519 握手，HKDF-SHA256 派生上下行密钥，ChaCha20-Poly1305 隐式计数器 nonce）、Messages（控制消息 JSON、VideoPacket 二进制）、PairingLink、KeyCodes（字符 / HID → macOS 键码）、NetworkInfo（地址分类，排除 169.254 与 198.18/15）、Keychain、Connection（NWConnection 封装；处理器未挂上时缓存控制消息；支持竞速后已连接的连接）、VideoCodec（VT 低延迟 HEVC/H.264 编码、VideoPacket → CMSampleBuffer）
[2026-12-16] 修复 SessionCipher.seal 返回带偏移的 Data 切片导致下标越界（Data(box.ciphertext)）
[2026-12-16] HostCore：DeviceStore（钥匙串 / 文件两种实现）、SystemSupport（显示器、权限、电源断言）、FrameSource（ScreenCaptureKit 采集、合成画面）、InputInjector（CGEvent 指针 / 按键 / 修饰键 / Unicode 文本）、HostSession（在途 ≤3 帧背压、补发静止画面、每秒按丢帧率与时延调码率 1.5–30 Mbps，起步 ≤10 Mbps）、HostServer（固定端口 47420、Bonjour、一次性配对码 5 分钟、新连接顶替旧连接、撤销即踢下线）
[2026-12-16] MacRemoteHost：菜单栏 + 设置窗口（权限、二维码、地址、当前连接统计、选项、已配对设备）；--headless --synthetic 无界面测试模式；--selftest 打包自检
[2026-12-16] MacRemote（iOS）：AppModel（Mac 列表、设备 ID、Bonjour 发现）、Session（多地址并行竞速、握手、断线退避重连、网络变化与回前台重连、ping）、VideoPipeline（网络队列上组样本送 AVSampleBufferVideoRenderer 并回 ack）、ScreenCanvas（点按、长按拖、单指滚动、双指右键、捏合缩放）、Trackpad（移动带加速、轻点 / 连点、双指右键、双指滚动、长按或轻点后拖拽）、KeyCaptureField（软键盘含中文上屏、外接键盘组合键）、KeyBar、Home / 扫码 / 设置 / Mac 编辑 / 诊断页面；-MRPairLink 启动参数供模拟器测试
[2026-12-16] 构建：build_dmg.sh、build_ios_common.sh、build_ios_sim_app.sh、build_ios_device_app.sh；scripts/create_signing_identity.sh（登录钥匙串自签名证书 MacRemote Local Signing）、scripts/make_icons.py（图标输出到 Dependence/Exclusive/MacRemote/icon，Resources/icon 为软链接）
[2026-12-16] 修复 build_dmg.sh：测试计数取最大值；$SIGN_ID 后紧跟全角字符被 bash 当作变量名一部分
[2026-12-16] 修复 iOS 重连：系统弹窗盖住 App（inactive）时不调度重试 → 改为只在后台时不重试

## 验证记录（2026-12-16）
- swift test：15 项全部通过（协议 12 + 回环 2 + 服务端 1）
- M0 回环（本机 TCP + 加密 + HEVC 硬编 → 硬解，1920×1080，90 帧）：编码中位 4.9–6.4 ms；采集 → 解码完成中位 5.6–8.3 ms，P95 6.1–9.0 ms
- 模拟器端到端（无界面合成画面主机 + iPhone 18 Pro 模拟器）：配对成功，1920×1080 HEVC 60 fps，采集 → 客户端确认 6.2–7.3 ms，丢帧 0；主机重启后 App 自动重连；杀掉 App 重开后用长期密钥自动连接
- MacRemoteHost 0.1.0：自签名身份签名，designated requirement = identifier + 证书叶哈希；--selftest 通过（HEVC，1 台显示器）
- 未验证（需真机 / 授权）：真实屏幕采集与输入注入、触控板与键盘手感、蜂窝 + Tailscale、锁屏行为、CGVirtualDisplay

## v0.2.0（2026-12-16）
[2026-12-16] 协议：控制消息解密成功但无法解析时忽略（新旧版本互通）；新增 clipboard / power / unlock / unlockResult；HostInfo 新增可选 locked、virtualDisplayID、clipboardSync；StreamRequest 新增可选 virtualDisplay（VirtualDisplaySpec，等比规范到短边≥640、长边≤3840、比例≤3:1）
[2026-12-16] 新增 VirtualDisplayShim（ObjC）：运行时查 CGVirtualDisplay 私有类，系统不支持时返回 nil
[2026-12-16] HostCore：PowerAndClipboard.swift（锁屏检测 CGSessionCopyCurrentDictionary、⌃⌘Q 锁定、pmset 息屏/睡眠、系统/内存剪贴板、VirtualDisplayManager 断开后 30 秒释放）；HostSession 0.5 秒轮询剪贴板与锁屏状态、锁屏解锁流程（唤醒→Esc→逐键输入→回车→2.5 秒后核对）、虚拟显示器申请与切回实体显示器；InputInjector.typeSecret（不写日志）；ScreenSource 等待新显示器出现在可采集列表
[2026-12-16] MacRemoteHost：设置里新增“同步剪贴板”开关、虚拟显示器状态；--virtual-display-test 自测
[2026-12-16] iOS：UnlockVault（钥匙串 + userPresence，仅本机）、Shortcuts（可自定义快捷键栏与编辑器）、ScreenCanvas 直触模式与 iPad 鼠标/触控板（悬停、副键右键、滚轮、按住拖动）、更多菜单（快捷键栏、直触、发送剪贴板、锁定/息屏/唤醒/睡眠、解锁密码、诊断）、显示器菜单（手机尺寸屏幕开关、显示器列表、适应屏幕）、锁屏卡片 + 面容 ID 解锁、提示条、设置页新增剪贴板/虚拟屏幕/直触/快捷键；Info.plist 加 NSFaceIDUsageDescription

### 验证记录
- swift test：20 项全部通过（新增兼容性 4 项、剪贴板双向 + 解锁消息 1 项）
- 虚拟显示器自测（M0 #6）：创建 1280×800 HiDPI → 系统识别为 1280×800 点、2560×1600 像素 → 释放后消失，通过；采集虚拟显示器需屏幕录制权限，未验证
- 模拟器端到端：重新配对成功，1080p HEVC 60 fps，时延 6.1–7.1 ms，快捷键栏显示正常
- MacRemoteHost 0.2.0 与 0.1.0 的 designated requirement 相同，已授予的权限沿用
- 未验证（需真机 / 授权）：真实采集与注入、锁屏解锁（M0 #7）、剪贴板真实系统剪贴板、iPad 指针、面容 ID

## v0.3.0（2026-12-16）
[2026-12-16] 协议：StreamRequest.localCursor；新增 cursor / cursorImage / clipboardImage / fileChunk / fileAck / fileResult / requestApps / apps / openApp
[2026-12-16] 修复 Connection：未挂 onVideo 时 `onVideo?(try open)` 不会执行解密，接收计数器落后导致后续所有帧校验失败（真实客户端总会挂处理器，但改为无条件先解密）；新增回归测试 LargeMessageTests
[2026-12-16] HostCore：Clipboard 改为 ClipContent（文字 / PNG 图片，TIFF 转 PNG，上限 12 MB）；InputInjector.dryRun（合成模式不发真实事件，测试不会动到用户鼠标）；HostExtras.swift（CursorShapeWatcher 主线程 0.15 秒读 NSCursor.currentSystem，空图时用自绘箭头——本机系统上 NSCursor.arrow 图像为空；FileReceiver 顺序写临时文件、文件名去路径、重名追加序号、2 GB 上限；AppCatalog 运行中应用 + 常见目录已安装应用，64px 图标缓存）；HostSession 本地光标模式下采集不带光标、90 Hz 推送光标位置（变化 ≥0.5 点才发）；HostConfig.downloadsDirectory（默认 ~/Downloads/MacRemote，无界面模式放到存储目录）
[2026-12-16] iOS：本地光标图层 + 预测（触控板 / 直点立即移动，停手 350 ms 后以 Mac 回报为准）；剪贴板图片双向；照片 / 视频（PhotosPicker，保留原文件名与格式）与文件（fileImporter）发送，256 KB 分块、6 块滑动窗口、进度条可取消、发完删临时文件；应用切换器（搜索、正在运行 / 全部应用，点按切换或打开）；设置新增“在本机绘制光标”

### 验证记录
- swift test：24 项全部通过（新增 V3 消息往返、大消息 + 无视频处理器回归、主机光标 / 文件 / 图片剪贴板 / 应用列表端到端）
- 模拟器端到端：重新配对，1080p HEVC 60 fps，时延 5.7–6.8 ms；本地光标正确绘制在合成画面指针位置
- MacRemoteHost 0.3.0 designated requirement 不变
- 未验证（需真机 / 授权）：真实光标形状跟随（I 形、手形等）、真实应用切换、相册导入大视频、iPad 指针

## v0.4.0（2026-12-17）
[2026-12-17] 协议：FrameType.audio（0x22）；0x20 以上未知加密帧也解密以推进计数器后丢弃（以后新增帧类型不会让旧版断开）；StreamRequest.audio、ControlMessage.setAudio
[2026-12-17] RemoteKit/AudioCodec.swift：AudioPacket；AudioEncoder（AVAudioConverter，Opus 20 ms / 96 kbps，失败回退 AAC；输入格式不同时自动重采样）；AudioDecoder
[2026-12-17] HostCore：ScreenSource 按需 capturesAudio（48 kHz 立体声，排除本进程声音）并把 CMSampleBuffer 转 AVAudioPCMBuffer；SyntheticSource 生成 440 Hz 正弦波；HostSession 独立队列编码并经 sendAudio 发送，setAudio 中途开关
[2026-12-17] iOS：AudioPlayer（AVAudioEngine，排队超过 200 ms 丢包）；“播放 Mac 的声音”开关（设置页与更多菜单）；PointerLock（GCMouse 相对位移、左中右键、滚轮，点击计数）；入口从 SwiftUI App 改为 UIKit 场景（RootHostingController 覆盖 prefersPointerLocked），远程画面改为根视图内叠加而非 fullScreenCover
[2026-12-17] 修复升级黑屏：0.3.0 的 SwiftUI 入口会留下场景会话，系统恢复时用 SwiftUI.AppSceneDelegate，新入口下窗口不出现。改为监听 UIScene.willConnectNotification，代理不是 SceneDelegate 时接管并手动搭窗口（已用“装 SwiftUI 版 → 升级”实测复现并验证）

### 验证记录
- swift test：28 项全部通过（新增 Opus 往返能量保持、单声道 + 格式转换、未知加密帧不断流、合成声音推流与中途关闭）
- 模拟器：从 SwiftUI 版升级后正常显示首页；重新配对，1080p HEVC 60 fps，时延约 6 ms；手机端音频引擎以 48 kHz 立体声启动输出
- 未验证：真实 Mac 声音、iPad 指针锁定（需实体 iPad + 鼠标）

## v0.5.0（2026-12-17）
[2026-12-17] 新增 Driver/MacRemoteAudio.c + Info.plist：AudioServerPlugIn 回环设备“MacRemote 麦克风”（单声道 48 kHz Float32；输出流按采样时间写环形缓冲，输入流同一时间读出后清零；只可作默认输入，不抢默认输出；无音量控件）；Driver/test_driver.c 自测（dlopen 后检查工厂、COM、设备列表、名称、UID 转换、流、默认设备能力、格式、未知属性、缓冲过小报错、跨环形缓冲末尾的回环与读后清零）；scripts/build_audio_driver.sh（arm64 + x86_64，-Werror，构建后自测）
[2026-12-17] 协议：HostInfo.micAvailable；ControlMessage.micState / micStatus；客户端 → Mac 方向复用音频帧
[2026-12-17] HostCore/MicBridge.swift：MicSink（VirtualMicSink 经 AVAudioEngine 输出到虚拟设备、排队上限 150 ms、可在使用期间设为默认输入并在结束时恢复；MemoryMicSink 测试用）、AudioDevices（UID 查设备、读写默认输入）、MicDriverInstaller（管理员授权复制到 /Library/Audio/Plug-Ins/HAL 并重启 coreaudiod）
[2026-12-17] MacRemoteHost：设置新增“iPhone 麦克风”分区（驱动状态、安装 / 卸载、自动切换默认输入）；build_dmg.sh 把驱动编进 App 的 Resources 并临时签名
[2026-12-17] iOS：MicStreamer（AVAudioEngine 输入 + 语音处理回声消除 → Opus 单声道）、AudioSessionCoordinator（播放 / 开麦共用会话）、“用作 Mac 的麦克风”开关与红色使用中提示条；切后台自动关麦；Info.plist 加 NSMicrophoneUsageDescription

### 验证记录
- swift test：29 项全部通过（新增手机麦克风 → Mac 接收端）
- 驱动自测通过（打包流程内置）；DMG 内驱动为 x86_64 + arm64、临时签名，App 签名校验通过
- 未验证：驱动装进系统后的实际加载与录音（需要管理员密码）、iPhone 真机开麦

## v0.5.1（2026-12-17）
> 0.5.0 的包（Publish/MacRemoteHost_0.5.0、MacRemote_iOS_v0.5.0）是修复前打的，按规则保留，不要再分发。

[2026-12-17] 真机安装驱动实测（用户授权）：系统识别“MacRemote 麦克风”（1 入 1 出、48 kHz、Virtual）；首次回环 1 kHz 正弦波 rms 0.354、频率 1000 Hz
[2026-12-17] 修复驱动时间线：原先每次 IO 从 0 启动都重置锚点（NullAudio 写法），多个 IO 上下文反复启停时采样时间可能对不上；改为 Initialize 时锚定一次、零时间戳按当前时间直接算出所在周期；自测新增“启停后时间线不倒退”
[2026-12-17] 修复 VirtualMicSink 偶发静音：查明是 AVAudioEngine 绑定非默认输出设备不可靠（同一驱动下 AudioQueue 播放 + AudioQueue 录音 6/6 正常，AVAudioEngine 播放约 1/3 静音）；改用 AudioQueue 按 UID 绑定输出，10 ms × 3 块轮转，自带 30 ms 预缓冲与 150 ms 上限的抖动缓冲，非 48 kHz 单声道输入自动转换
[2026-12-17] 新增 VirtualMicDeviceTests（仅在装了驱动时运行）：VirtualMicSink 写入 → 另一 AudioQueue 从虚拟设备输入端录音，校验 rms，并校验使用期间默认输入被切换、结束后恢复

### 验证记录
- swift test：30 项全部通过（含真实驱动端到端，连跑 3 次均通过）；测试后默认输入为原设备 External Microphone
- 驱动已以 0.5.1 同版代码装在本机 /Library/Audio/Plug-Ins/HAL/MacRemoteAudio.driver
- 未验证：iPhone 真机开麦（需真机）

## v0.5.2（2026-12-17）
[2026-12-17] 用户反馈：手机能看到桌面，但与 Mac 实际显示的不同（声音正常）。排查：Mac 上多了一块 1280×1312 的“iPhone 屏幕”虚拟显示器（1x，非 HiDPI），手机显示的是这块新建的空扩展屏幕，不是 LG HDR 4K 主屏；且开着虚拟屏时显示器菜单把实体显示器隐藏了，用户找不到回原桌面的入口
[2026-12-17] 实测 HiDPI 虚拟屏尺寸下限：宽 < 800 或高 < 600 时创建失败（720×740、656×640 失败；800×600、800×820 起成功）。之前带 1x 后备模式，系统悄悄退回 1x，所以“成功”但画面字小
[2026-12-17] 修复：VirtualDisplaySpec.normalized 改为宽 ≥ 800、高 ≥ 600 等比放大；ObjC shim 去掉 1x 后备模式；VirtualDisplayManager 创建后主动选中 HiDPI 模式；--virtual-display-test 支持 --size 并校验 HiDPI
[2026-12-17] iOS：显示器菜单始终列出“Mac 的显示器（原来的桌面）”，点选即切回并关闭扩展屏；扩展屏改名“手机尺寸的扩展屏幕”并放在单独分区；切到扩展屏时提示 6 秒说明这不是原桌面及如何切回；设置页说明文字更新
[2026-12-17] 消除 MicBridge 中 CFString 指针转换警告

### 验证记录
- swift test：30 项全部通过；--virtual-display-test 1280×800 HiDPI 通过

## v0.6.0（2026-12-17）外网中继
[2026-12-17] 用户要求外网连接。排查本机网络：默认出口走代理 TUN（utun4，出口 IP 为代理服务器），en0 仅 192.168.1.36、无公网 IPv6，路由器 NAT-PMP / UPnP 均无响应 → 无法直连，用户选择自建中继
[2026-12-17] 新增 Relay/macremote_relay.py（Python 3 asyncio 单文件，无依赖）：Mac 常驻控制连接（HMAC-SHA256 挑战应答鉴权，口令不上线）、手机按 Mac ID 拨入、Mac 为每次来电建数据连接（HMAC 校验）、双向转发；心跳、每台 Mac 最多 16 个待接通；Relay/macremote-relay.service（systemd，DynamicUser 等加固）；Relay/deploy_relay.sh（scp + systemd 安装，首次生成随机口令）
[2026-12-17] RemoteKit/Relay.swift：RelayProtocol（常量、HMAC、地址解析含 [IPv6]:port）、RelayDialer（手机端）、RelayAgent（Mac 端：控制连接、心跳、指数退避重连、口令错误不重试、来电建数据连接）；AddressKind.relay；HostInfo.relay；PairingLink 新增可选参数 r
[2026-12-17] HostServer.configureRelay；经中继的连接以已启动的 NWConnection 交给 RemoteConnection（alreadyConnected）；快照带中继状态；配对链接带中继地址
[2026-12-17] MacRemoteHost：设置新增“外网中继”（地址存偏好设置、口令存钥匙串、状态显示）；配对区显示中继地址；无界面模式 --relay / --relay-token
[2026-12-17] iOS：SavedMac.relay（配对链接 / HostInfo 自动学习，可在 Mac 详情手填）；竞速时中继晚 0.4 秒起跑，局域网通则优先局域网；-MRForceRelay 测试参数

### 验证记录
- swift test：33 项全部通过（新增中继端到端：经中继配对 + 推流 + Mac 端识别线路为中继、Mac 不在线、口令错误不重试、地址解析）
- 本机中继 + 无界面主机 + 模拟器：首次配对因 Bonjour 走了局域网（符合“局域网优先”设计）；加 -MRForceRelay 后用长期密钥经中继重连成功，主机显示“iPhone 18 Pro @ 中继”，1080p 60 fps
- 待做：部署到 VPS（等待用户提供服务器与登录方式，安全组放行 TCP 47421）
