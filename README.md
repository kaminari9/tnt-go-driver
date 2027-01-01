# TNT Go Driver for macOS

<img src="AppIcon.svg" width="96" alt="TNT Go Driver 图标">

让 Smartisan TNT go 在 Mac 上重新好用：触控板、触屏、手写笔、屏幕亮度、音量、电量和摄像头开关，都收进菜单栏的一把小锤子里。

<img src="docs/menu.png" width="420" alt="TNT Go Driver 菜单：电量、屏幕背光、声音输出、音量、触控板、触屏、手写笔、摄像头开关">

*点开菜单栏的小锤子，就是这个界面（v6.2）。图中的电量、背光等读数为示例。*

> **English**: An unofficial, user-space macOS driver and menu bar utility for the Smartisan TNT go portable display (USB `31CE:5101`). It adds touchpad gestures, touchscreen, pressure-sensitive pen, hardware backlight, volume, battery and camera power control. No kernel extension, no SIP changes. Build from source with `bash install.sh`. MIT licensed.

## 为什么做这个

TNT go 的硬件放到今天依然讲究，只是官方早已不再更新，接上 Mac 后很多功能用不了。

这个项目的代码是一位多年的锤粉和 AI 一起写的：第一版由 Antigravity 完成，之后由 Hermes Agent 搭配 Claude 接手排障和重构。老设备不该因为没人维护就变成电子垃圾，大语言模型让普通用户也有机会自己把它修好。

## 功能
- **屏幕亮度**：菜单滑杆、快捷档位、键盘亮度键（按住连续调）。`AT+BKL=9..2000`，锤子出厂感知曲线。重新连接后恢复上次亮度。
- **声音**：Mac 扬声器 / TNT Go 一键切换。TNT Go 没有硬件音量，经 `BlackHole 2ch` 转送来调音量，需要麦克风权限（只转送，不录音）。
- **触控板**：移动、点按、拖拽、双指滚动（带惯性）、捏合缩放、三指手势或三指拖移、打字防误触。
- **触屏**：点按、拖动、长按右键、双指滚动和缩放。手指按下后先判断意图再发点击。
- **手写笔**：1:1 映射、压感三档、侧键右键。“绘图软件模式”额外发送倾斜和橡皮擦，默认关。
- **键盘**：亮度键、截屏键、搜索键；7 个专用键（usage `0xA5..0xAB`）可在“键盘专用键设置”里分配。
- **摄像头**：菜单勾选即开关，关闭是断电（`AT+CAMON` / `AT+CAMOFF`）。
- **退出**：菜单最下方“退出 TNT Go 驱动”。退出后不会自动拉起；双击 `~/Applications/TNTGoDriver.app` 重新打开，重新登录 Mac 也会自动启动。
- **电量**：菜单栏显示，15% 以下未充电时显示低电量图标。

## 和 TNT Studio 有什么区别

两个项目服务同一台设备，但装在不同的地方，互不依赖：

| | [TNT Go Driver](https://github.com/kaminari9/tnt-go-driver) | [TNT Studio](https://github.com/kaminari9/tntstudio-desk) |
| --- | --- | --- |
| 一句话 | 让 Mac 认识 TNT go | 让 TNT go 自己好用 |
| 装在哪里 | Mac 上 | TNT go 里（内置的安卓 9） |
| 什么时候用 | 接上 Mac，当外接屏、触控板和手写板 | 不接电脑，当一台独立的小平板 |
| 做什么 | 手势、触屏、压感笔、亮度、音量、电量、摄像头开关 | 悬浮窗切换模式、桌面、应用查找、画板、局域网快传、摄像头推流、功能键 |
| 需要什么 | 一台 Mac | 无线版 TNT go，并已打开 ADB 网络调试 |
| 形式 | macOS 菜单栏程序（Objective-C） | 安卓桌面应用（Java） |

**只想接 Mac 用，装本项目就够了。** TNT Studio 需要内置安卓的无线版，有线版用不了。

## 适用环境

- **设备**：Smartisan TNT go，USB `31CE:5101`，用支持视频的 USB-C 线连接。视频口不给 TNT go 充电，需要另接电源。
- **已测试**：TNT go 无线版（用线连接）、Mac mini（M4）、macOS 27.3，真机使用的是 v6.1。
- **v6.2 的改动**：改为按硬件型号识别串口、自动识别 Mac 内置扬声器，好让其他人的设备也能用。识别逻辑已单独测试，**还没有接 TNT go 做完整真机验证**。
- **未测试**：其他 Mac 机型、更早的 macOS、Intel Mac（能编译，没有实机跑过）、TNT go 有线版。

欢迎在 Issues 里反馈你的机型、系统版本和结果，成功或失败都有用。

## 安装 / 更新

目前只提供源码安装，没有打包好的 App。

1. 安装 Xcode 命令行工具（已装过可跳过）：`xcode-select --install`
2. 下载并安装：

   ```bash
   git clone https://github.com/kaminari9/tnt-go-driver.git
   cd tnt-go-driver
   bash install.sh
   ```

3. 在“系统设置 → 隐私与安全性”里，给 TNT Go Driver 打开**辅助功能**和**输入监控**。
4. 可选：想用 TNT go 的扬声器并调节音量，先装 [BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole)，再按提示允许麦克风权限。只用 Mac 的扬声器，可以不装。

脚本会在本机生成一个自签名证书（`~/Library/Application Support/TNTGoDriver/signing`），这样重新编译后不用重新授权，别删这个目录。

想要更大的显示空间：`sudo bash enable-hidpi.sh`（`--remove` 还原）。

## 卸载

```bash
launchctl bootout gui/$(id -u)/com.ray.tnt-go-driver
rm ~/Library/LaunchAgents/com.ray.tnt-go-driver.plist
rm -r ~/Applications/TNTGoDriver.app ~/Library/"Application Support"/TNTGoDriver
```

## 隐私

驱动没有联网功能。输入监控用来读取 TNT go 的触控和按键；麦克风权限只用于把系统声音从 BlackHole 转送到 TNT go，不录音。

## 音量和亮度是怎么实现的

**亮度**：直接调屏幕自己的背光，不是在画面上盖一层黑，所以画质不变，调暗还更省电。

**音量**：TNT go 的喇叭只告诉 Mac“可以静音”，没有提供音量调节，所以系统音量条对它没用。驱动让声音先经过虚拟声卡 BlackHole，在那里调大小，再送到 TNT go：

```
音乐 → BlackHole 2ch（调音量）→ 本驱动 → TNT go 喇叭
```

- 切换输出请用小锤子菜单，或在系统里选 `Smartisan TNT go`，**不要手动选 BlackHole**，否则可能没有声音。
- 中低音量会偏小，觉得轻可以拉到 70% 以上。

为什么不用现成的软件、插上后滑杆为什么会拖不动、线该插哪里，都写在[方案选择与避坑](docs/WHY.md)里。

## 维护要点
- **退出码有含义**：LaunchAgent 用 `KeepAlive.SuccessfulExit=false`，`exit(0)` 是退出，非 0（重启、崩溃）会被拉起。
- **HID 读取和点击拦截必须在独立线程**，放主线程时菜单一打开就停摆。
- **幽灵按键**：键盘接口 Report 4 把状态位声明成 Button 504~511，macOS 会当成鼠标键一直按着，所有滑杆都拖不动。`release_phantom_buttons` 负责释放，别删。自查：空闲时 `[NSEvent pressedMouseButtons]` 应为 0。
- **重复点击拦截**按事件来源设备判断，只丢 TNT 触控板的系统副本；来源未知时才退回 200ms 时间窗。
- **BlackHole 输入输出共用一个音量**，不要把“输入音量”设为 1.0。
- 找不到 TNT 屏幕时丢弃笔和触屏输入，不要回落到主屏。
- 串口命令表里有关机、升级、写 flash 的命令，不要逐条试。
- 诊断：`defaults write com.ray.tnt-go-driver debug -bool YES` 后重启驱动，日志 `~/Library/Logs/tnt-go-driver.log`，用完 `defaults delete com.ray.tnt-go-driver debug`。
- 笔的落点微调：`defaults write com.ray.tnt-go-driver pen_offset_x -float 2`（`pen_offset_y` 同理），重启驱动生效。

## 同类项目

TNT go 在 Mac 上不止这一个选择，按需要挑：

- [tntgo-mac](https://github.com/TZDXF/tntgo-mac)：有 DMG 安装包，支持 macOS 27 原生触屏，手势更丰富。
- [tntgo-bridge](https://github.com/MIANBIZHEJIHUA/tntgo-bridge)：有 DMG 安装包，支持语音键映射和悬浮键盘。

它们都会接管同一套触控设备，不要和本驱动同时运行。

更多锤子相关项目见 [awesome-smartisanOS](https://github.com/CashewTeam/awesome-smartisanOS)。

## 致谢

- [Smartisan-Powertoys](https://github.com/DionysusDWI/Smartisan-Powertoys)（MIT）：亮度量程和感知曲线参考了它的研究。
- [BlackHole](https://github.com/ExistentialAudio/BlackHole)：虚拟声卡，需自行安装，本仓库不包含它的代码。

## 许可与声明

代码采用 [MIT 许可证](LICENSE)。

这是爱好者项目，与锤子科技、字节跳动、Apple 均无关联。Smartisan、TNT 名称和锤子标志归各自权利人所有，仅用于说明适配的设备，不在 MIT 许可范围内。如权利人有异议，请提 Issue，会及时处理。
