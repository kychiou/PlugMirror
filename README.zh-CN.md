# PlugMirror

[English](README.md) | [日本語](README.ja.md) | 简体中文 | [繁體中文](README.zh-TW.md)

在 Mac 上通过 USB 镜像并控制 Android 设备。

## 功能

- 同时镜像多台设备，每台设备各有一个窗口
- 用鼠标和键盘控制设备
- 截屏，以及将屏幕录制为 MP4（可选择是否录制声音）
- 在 Mac 上播放设备的声音（Android 11 或更高版本；Android 11 和 12 播放期间设备会静音）
- 旋转屏幕、锁定／唤醒、关闭设备屏幕、保持唤醒、显示触摸点、拷贝 Logcat
- 将 APK 拖到窗口上即可安装
- 通过 Wi-Fi 连接
- 界面支持 English、日本語、简体中文、繁體中文

## 系统要求

- 搭载 Apple 芯片的 Mac，macOS 14 或更高版本
- adb：`brew install --cask android-platform-tools`
- 已开启 USB 调试的 Android 设备

## 安装

构建 App（需要 Xcode 27）：

```bash
./scripts/build.sh
```

然后将 `build/PlugMirror.app` 移到“应用程序”文件夹。

如果将 App 拷贝到其他 Mac，首次打开时会被 macOS 阻止：请前往“系统设置”→“隐私与安全”，点按“仍要打开”。

## 使用方法

连接设备后，在“我的设备”窗口中点按“查看”。窗口工具栏上有截屏、录屏和声音；齿轮菜单中有设备控制项和“设置…”。

| Mac | 设备 |
| --- | --- |
| 点按、拖移 | 轻点、滑动 |
| 右键点按 | 返回 |
| 滚动 | 滚动 |
| Control＋拖移 | 双指缩放 |
| 键入 | ASCII 文字、Return、Delete、方向键 |
| ⌘V | 粘贴（任意文字） |
| 拖入 `.apk` | 安装 |

如需通过 Wi-Fi 连接：在设备通过 USB 连接、且与 Mac 处于同一网络时，从该设备的 **⋯** 菜单中选择“通过 Wi-Fi 连接”。

如果 PlugMirror 找不到 adb，请选择“PlugMirror”→“指定 adb 位置…”。

## 许可

PlugMirror 采用 [Apache License 2.0](LICENSE) 许可。

## 致谢

PlugMirror 内附 [scrcpy](https://github.com/Genymobile/scrcpy) v5.1 的设备端 server（Copyright © 2018 Genymobile、© 2018–2026 Romain Vimont，采用 Apache License 2.0 许可）。其许可与版权声明见 [`Resources/scrcpy-server-LICENSE.txt`](Resources/scrcpy-server-LICENSE.txt)，也已包含在 App 中。PlugMirror 与 scrcpy 项目无关。
