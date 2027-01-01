# TNT Go Driver for macOS

<img src="AppIcon.svg" width="96" alt="TNT Go Driver 图标">

让 Smartisan TNT go 在 Mac 上重新好用：触控板、触屏、手写笔、屏幕亮度、音量、电量和摄像头开关，都收进菜单栏的一把小锤子里。

<img src="docs/menu.png" width="420" alt="TNT Go Driver 菜单：电量、屏幕背光、声音输出、音量、触控板、触屏、手写笔、摄像头开关">

*点开菜单栏的小锤子，就是这个界面（v6.3）。图中的电量、背光等读数为示例。*

> **English**: An unofficial, user-space macOS driver and menu bar utility for the Smartisan TNT go portable display (USB `31CE:5101`). Touchpad gestures, touchscreen, pressure-sensitive pen, real backlight control, volume, battery, voice key and camera power switch. No kernel extension, no SIP changes. Download the DMG from [Releases](https://github.com/kaminari9/tnt-go-driver/releases), drag it to Applications, then allow it in System Settings > Privacy & Security. The interface follows your system language ([screenshot](docs/menu-en.png)). MIT licensed.

## 为什么做这个

TNT go 的硬件放到今天依然讲究，只是官方早已不再更新，接上 Mac 后很多功能用不了。

这个项目的代码是一位多年的锤粉和 AI 一起写的：第一版由 Antigravity 完成，之后由 Hermes Agent 搭配 Claude 接手排障和重构。老设备不该因为没人维护就变成电子垃圾，大语言模型让普通用户也有机会自己把它修好。

## 功能
- **屏幕亮度**：菜单滑杆、快捷档位、键盘亮度键（按住连续调）。`AT+BKL=9..2000`，锤子出厂感知曲线。重新连接后恢复上次亮度。
- **声音**：Mac 扬声器 / TNT Go 一键切换。TNT Go 没有硬件音量，经 `BlackHole 2ch` 转送来调音量，需要麦克风权限（只转送，不录音）。
- **触控板**：移动、点按、拖拽、双指滚动（带惯性）、捏合缩放、打字防误触，以及多指手势：

  | 手势 | 效果 |
  | --- | --- |
  | 三指或四指左右滑 | 切换桌面 |
  | 三指或四指上滑 / 下滑 | 调度中心 / 当前 App 的所有窗口 |
  | 四指捏合 / 张开 | 打开“App” / 显示桌面 |
  | 三指拖移（默认关） | 拖动窗口或选字，打开后切桌面改用四指 |

- **触屏**：点按、拖动、长按右键、双指滚动和缩放。手指按下后先判断意图再发点击。
- **手写笔**：1:1 映射、压感三档、侧键右键。“绘图软件模式”额外发送倾斜和橡皮擦，默认关。
- **键盘**：亮度键、截屏键、搜索键、语音键，另有 7 个专用键可在菜单里分配。语音键默认启动系统听写（需在“系统设置 → 键盘 → 听写”里把快捷键设为“按两下 Control 键”），也可以改成发送 F15，给其他语音输入软件用。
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
- **系统**：macOS 13 或更高，Apple 芯片和 Intel 都提供。
- **真机用过的版本**：v6.1，TNT go 无线版（用线连接）、Mac mini（M4）、macOS 27.3。
- **v6.3 是预发布版**：四指手势、三指下滑、语音键，以及 v6.2 的设备识别，都通过了模拟数据测试，**还没有接 TNT go 验证**。
- **未测试**：其他 Mac 机型、更早的 macOS、Intel Mac（能编译，没有实机跑过）、TNT go 有线版。

欢迎在 Issues 里反馈你的机型、系统版本和结果，成功或失败都有用。

## 安装 / 更新

### 下载安装包（推荐）

1. 从 [Releases](https://github.com/kaminari9/tnt-go-driver/releases) 下载 DMG，把 `TNTGoDriver` 拖进“应用程序”，再从那里打开。
2. 第一次会被 macOS 拦下，因为这个项目没有付费的苹果开发者签名。到“系统设置 → 隐私与安全性”，往下找到 TNTGoDriver，点“仍要打开”。
3. 点菜单栏的小锤子，按提示打开**输入监控**和**辅助功能**。
4. 可选：想用 TNT go 的扬声器并调节音量，先装 [BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole)，再按提示允许麦克风权限。只用 Mac 的扬声器，可以不装。

之后登录 Mac 会自动启动。更新时下载新版覆盖即可，不用重新授权。

### 从源码安装

```bash
xcode-select --install     # 已装过可跳过
git clone https://github.com/kaminari9/tnt-go-driver.git
cd tnt-go-driver
bash install.sh            # 装到 ~/Applications
```

脚本会在本机生成一个自签名证书（`~/Library/Application Support/TNTGoDriver/signing`），这样重新编译后不用重新授权，别删这个目录。

想要更大的显示空间：`sudo bash enable-hidpi.sh`（`--remove` 还原）。

## 卸载

```bash
launchctl bootout gui/$(id -u)/com.ray.tnt-go-driver
rm ~/Library/LaunchAgents/com.ray.tnt-go-driver.plist
rm -rf /Applications/TNTGoDriver.app ~/Applications/TNTGoDriver.app
rm -rf ~/Library/"Application Support"/TNTGoDriver
```

## 隐私

驱动没有联网功能，“查看更新”只是打开浏览器里的下载页。输入监控用来读取 TNT go 的触控和按键；麦克风权限只用于把系统声音从 BlackHole 转送到 TNT go，不录音。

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

## 参与开发

- `tnt_core.h` 是纯逻辑（亮度曲线、四指手势识别），`tnt_trackpad.m` 是驱动本体。
- `./tests/run.sh` 用模拟的硬件数据检查手势和按键，不需要 TNT go，也不会操作你的电脑。
- `./build.sh` 编译，`./package.sh` 生成 DMG。

## 同类项目

TNT go 在 Mac 上不止这一个选择，按需要挑：

- [tntgo-mac](https://github.com/TZDXF/tntgo-mac)：手写笔支持最细，触屏是系统原生触摸；需要 macOS 27，按它的开发文档，没有苹果开发者签名时，触屏驱动要关闭 SIP 才能安装。
- [tntgo-bridge](https://github.com/MIANBIZHEJIHUA/tntgo-bridge)：上手简单，有语音键映射和悬浮键盘，音量调节自带虚拟声卡。

本驱动的长处是直接控制硬件：屏幕背光、电量和摄像头断电。

它们都会接管同一套触控设备，**只能运行一个**，同时运行时小锤子菜单会提醒。另外，tntgo-mac 安装音量驱动时会移除 BlackHole 2ch，换回本驱动后要重新安装 BlackHole 才能调 TNT go 的音量。

更多锤子相关项目见 [awesome-smartisanOS](https://github.com/CashewTeam/awesome-smartisanOS)。

## 致谢

- [Smartisan-Powertoys](https://github.com/DionysusDWI/Smartisan-Powertoys)（MIT）：亮度量程和感知曲线参考了它的研究。
- [BlackHole](https://github.com/ExistentialAudio/BlackHole)：虚拟声卡，需自行安装，本仓库不包含它的代码。

## 许可与声明

代码采用 [MIT 许可证](LICENSE)。

这是爱好者项目，与锤子科技、字节跳动、Apple 均无关联。Smartisan、TNT 名称和锤子标志归各自权利人所有，仅用于说明适配的设备，不在 MIT 许可范围内。如权利人有异议，请提 Issue，会及时处理。
