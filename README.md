# Lightbar

在 Mac 上直接控制**米家显示器挂灯 2**（`xiaomi.light.bar2`）的小工具：一个随手可开的面板，加上全局快捷键和几项自动化。

<p>
  <img src="docs/panel-light.png" width="300" alt="Lightbar 面板（浅色）">
  <img src="docs/panel-dark.png" width="300" alt="Lightbar 面板（深色）">
</p>

> 非小米官方产品。通过开源库 [mijiaAPI](https://github.com/Do1e/mijia-api) 走米家云端控制，和你在米家 App 里操作是同一条通道。

## 能做什么

- **开关、亮度（1–100%）、色温（2700–6500K）**：滑杆拖动，旁边有 ＋/－ 微调（1% / 50K）。
- **色温预设**：2700 / 3000 / 4000 / 5000 / 5700 / 6500K 一键切换。
- **专业预设**：专注（5000K·80%）、阅读（4000K·70%）、校色（6500K·60%，D65）、夜间（2700K·25%）。
- **灯内模式**：电脑、温馨、休闲、办公。
- **延时关灯**：5–60 分钟。
- **自动化**（默认全部关闭，在面板里按需打开）：
  - 打开电脑时开灯：开机登录、唤醒、解锁时开灯（会把 Lightbar 设为登录时启动）。
  - 离开时关灯：锁屏、屏幕休眠、电脑睡眠，或若干分钟没有键鼠操作时关灯，回来自动恢复。不使用摄像头；看视频、开会时不算离开。
  - 节律色温：白天 5000K，傍晚起逐渐变暖，睡前降到 2700K。手动调过色温后暂停 2 小时。
  - 光感亮度：读取 Mac 自带的环境光传感器，房间暗就补光，靠窗很亮就调低；全黑环境下不会开到最亮，避免桌面和周围反差太大。你手动调的亮度会被记成偏好，之后同样的环境光就给同样的亮度。需要带光感器的 MacBook 且开着盖子；台式机或合盖使用时不工作。
  - 只在挂灯所在的网络生效：带着笔记本去别处开机时，不会把桌上的灯点亮。

## 全局快捷键

按住 ⌃⌥⌘ 再按：

| 键 | 作用 |
|---|---|
| K | 打开 / 收起面板 |
| 0 | 开关灯 |
| 9 | 在电脑模式和办公模式之间切换 |
| = / - | 亮度 ±10% |
| ] / [ | 色温变冷 / 变暖 400K |

可在面板右下角「…」菜单里关闭。

## 安装

要求：Apple 芯片的 Mac，macOS 13 或更新；米家账号的地区是**中国大陆**。

1. 在 [Releases](../../releases) 下载 `Lightbar-<版本>-arm64.zip`，解压后把 `Lightbar.app` 拖进「应用程序」。
2. 第一次打开会被系统拦住，因为这个 App 没有 Apple 开发者签名。二选一放行：
   - 打开「系统设置 → 隐私与安全性」，拉到底部，在 Lightbar 的提示旁点「仍要打开」；
   - 或在终端运行：

     ```bash
     xattr -dr com.apple.quarantine /Applications/Lightbar.app
     ```
3. 打开后点「扫码登录」，用米家 App 首页右上角「＋」→「扫一扫」扫码并在手机上确认。

之后按 ⌃⌥⌘K 打开面板。如果菜单栏太满、图标被挤掉，可以在「…」菜单里打开「在程序坞显示图标」。

## 需要知道的

- **走云端**：每次调节经米家服务器下发，通常 1 秒内生效，需要联网。拖动滑杆时只发送最新的值。
- **登录凭证只在本机**：保存在 `~/Library/Application Support/Lightbar/auth.json`，不会上传到别处。登录过期后面板会回到扫码页。
- **支持的设备**：完整功能只针对米家显示器挂灯 2。账号下其他米家灯会出现在列表里，但只有开关、亮度、色温，且未逐一测试。
- **调不了色调**：这盏灯只有冷暖两路光，没有 RGB。
- **光感亮度量的是电脑前的环境光**：传感器在屏幕顶部，不是桌面照度计。数值约 30 秒平滑一次，变化不到 6% 不动灯，所以不会随着云飘过来回闪。

## 卸载

退出 Lightbar，删除 `/Applications/Lightbar.app` 和 `~/Library/Application Support/Lightbar`。如果开过「登录时启动」，先在「…」菜单里关掉。

## 从源码构建

需要 Xcode 命令行工具（`swiftc`）和 [uv](https://docs.astral.sh/uv/)。

```bash
./build.sh            # 生成 build/Lightbar.app
./build.sh install    # 并安装到 /Applications 后启动
./build.sh dist       # 并生成 dist/Lightbar-<版本>-<架构>.zip
```

构建脚本会把一份可重定位的 Python 3.12 和 mijiaAPI 打进 App，所以成品不依赖使用者机器上的 Python。

开发用的开关：

```bash
build/Lightbar.app/Contents/MacOS/Lightbar --selftest            # 用模拟挂灯跑逻辑自测
build/Lightbar.app/Contents/MacOS/Lightbar --render-preview DIR  # 离屏渲染各状态的界面
build/Lightbar.app/Contents/MacOS/Lightbar --mock --show         # 不联网，用模拟挂灯打开界面
```

## 结构

| 路径 | 内容 |
|---|---|
| `Sources/` | Swift 界面：面板、快捷键、自动化（AppKit + SwiftUI，直接用 `swiftc` 编译） |
| `helper/helper.py` | App 的子进程，逐行收发 JSON，调用 mijiaAPI 读写设备属性 |
| `build.sh` | 编译、打包 Python 运行环境、签名、出 zip |

设备属性来自公开的 [MIoT 规格](https://home.miot-spec.com/spec/xiaomi.light.bar2)：开关 2.1、亮度 2.2、色温 2.3、模式 2.4、延时 3.1–3.3。

## 许可

[GPL-3.0](LICENSE)。依赖的 [mijiaAPI](https://github.com/Do1e/mijia-api) 同为 GPL-3.0；随包分发的 Python 及其他依赖各自的许可见 App 包内 `Contents/Resources/python` 下对应的许可文件。

「米家」「小米」是小米公司的商标，本项目与小米无关。
