# MacRemote

用 iPhone / iPad 远程查看并控制 Mac mini、MacBook。两个程序：

- **MacRemote**（iOS / iPadOS 17+）：看 Mac 画面，触控板、画面直点、键盘控制。
- **MacRemoteHost**（macOS 14+，菜单栏）：采集屏幕、硬件编码推流、注入键鼠；负责配对与设备管理。

局域网扫码配对直连；外网用你自己的 Tailscale / VPN。连接端到端加密（PSK + X25519 握手，ChaCha20-Poly1305），无中继服务器。

- 需求与计划：`PRD/MacRemote.md`
- 当前版本：v0.6.0（2026-12-17，外网中继）

## 目录

| 路径 | 说明 |
|---|---|
| `Sources/RemoteKit` | 两端共用：帧协议、加密握手、消息、配对链接、视频编解码封装、键码表、网络地址 |
| `Sources/HostCore` | Mac 端核心：监听与会话、屏幕采集、合成画面、输入注入、设备存储 |
| `Sources/MacRemoteHost` | Mac 菜单栏 App 界面与无界面测试模式 |
| `Sources/MacRemote` | iPhone / iPad App |
| `Tests/RemoteKitTests` | 单元测试与回环集成测试 |
| `Sources/VirtualDisplayShim` | 虚拟显示器私有 API 的 ObjC 封装 |
| `Driver/` | “MacRemote 麦克风”虚拟音频驱动（C）与自测程序 |
| `Relay/` | 外网中继服务（Python）、systemd 单元、部署脚本 |
| `scripts/` | 签名身份、图标生成、驱动构建 |

## 构建

```bash
swift test                       # 单元测试 + 回环测试（不需要任何系统权限）
./build_dmg.sh                   # Mac 伴侣程序 → Publish/MacRemoteHost_<版本>_arm64.dmg
./build_ios_sim_app.sh --run     # 安装到 iOS 模拟器
./build_ios_device_app.sh        # 未签名 ipa → Publish/MacRemote_iOS_v<版本>_unsigned.ipa
```

## 版本记录

- v0.1.0（2026-12-16）：M0 技术验证 + M1 可用版。
  - 扫码 / 链接配对，一次性配对码；长期密钥存两端钥匙串；Mac 端可撤销设备
  - 局域网（Bonjour + IP）与 Tailscale / 手填地址并行竞速连接；断线、回前台、网络切换自动重连
  - 画面：HEVC 低延迟硬编，按网络背压降帧、自适应码率；缩放、平移、多显示器切换
  - 控制：触控板（移动、单击 / 双击、右键、滚动、拖拽）、画面直点、软键盘（含中文）、修饰键栏、外接键盘组合键
  - 伴侣程序：菜单栏、权限引导、二维码、连接统计、保持唤醒、登录启动

- v0.2.0（2026-12-16）：M2 第一批。
  - 剪贴板：Mac 拷贝的文字自动同步到 iPhone；iPhone 剪贴板一键发到 Mac（避免 iOS 每次读剪贴板弹提示）
  - 快捷键栏：默认 9 个常用组合键，可增删、排序、自定义
  - 直触模式：单指拖动 = 按住鼠标拖；iPad 外接鼠标 / 触控板：悬停移动、右键、滚轮、拖动
  - 电源：锁定、关闭显示器、唤醒、睡眠；锁屏时弹出卡片，面容 ID 验证后自动输入 Mac 密码解锁（密码只存本机钥匙串）
  - 手机尺寸的屏幕：在 Mac 上创建与画面比例一致的虚拟显示器（私有 API CGVirtualDisplay），断开 30 秒后移除
  - 协议容错：新旧版本互通，无法识别的消息会被忽略

- v0.3.0（2026-12-16）：
  - 本地光标：Mac 只推光标位置和形状，iPhone 自己画并在触控板操作时立即移动，体感延迟更低
  - 剪贴板支持图片（截图等），双向
  - 照片 / 视频 / 文件发到 Mac：存到 Mac 的“下载/MacRemote”，带进度、可取消，最大 2 GB
  - 应用切换器：列出 Mac 上正在运行和已安装的应用，点一下切换或打开
  - 语音输入：直接用系统键盘的麦克风键即可（听写结果作为文字发到 Mac）

- v0.4.0（2026-12-17）：Mac 的声音传到手机（Opus，可随时开关）；iPad 外接鼠标 / 触控板指针锁定（相对移动、左中右键、滚轮）；协议加固（新帧类型不会让旧版断开）；修复从 0.3.0 升级后黑屏
- v0.5.0（2026-12-17）：iPhone 当 Mac 的麦克风——伴侣程序里一键安装“MacRemote 麦克风”虚拟音频驱动，iPhone 打开“用作 Mac 的麦克风”后，Mac 上的应用选它作输入即可（可自动切换默认输入并在结束后恢复）
- v0.5.1（2026-12-17）：修复虚拟麦克风偶发静音（驱动时间线改为连续；Mac 端改用 AudioQueue 按设备 UID 写入）。驱动已在本机实装并通过端到端录音测试
- v0.5.2（2026-12-17）：真机反馈修复——手机尺寸的扩展屏幕强制 HiDPI（宽 ≥ 800、高 ≥ 600）；显示器菜单始终可切回 Mac 原来的桌面，并在显示扩展屏时给出提示
- v0.6.0（2026-12-17）：外网中继——在自己的 VPS 上部署 `Relay/`，Mac 伴侣程序填中继地址和口令，iPhone 在外面也能连；端到端加密不变，局域网可用时优先局域网

## 外网中继部署

```bash
Relay/deploy_relay.sh root@你的VPS [ssh端口]   # 需要 python3 + systemd；云厂商安全组放行 TCP 47421
```
脚本最后打印口令；在 Mac 伴侣程序“外网中继”里填 `VPS地址:47421` 和口令，保存后显示“已连上中继”。iPhone 在家连一次即记住中继地址。

## 测试工具

- `MacRemoteHost --virtual-display-test`：创建并移除一块虚拟显示器，确认系统支持

- `MacRemoteHost --headless --synthetic [--log-input] [--port N] [--store DIR]`：无界面主机，合成画面，不需要任何权限，打印配对链接
- `xcrun simctl launch <模拟器> com.ifanhsu.macremote -MRPairLink "<配对链接>"`：模拟器直接配对（不弹系统确认框）
