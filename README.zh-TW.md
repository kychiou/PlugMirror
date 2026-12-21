# PlugMirror

[English](README.md) | [日本語](README.ja.md) | [简体中文](README.zh-CN.md) | 繁體中文

在 Mac 上透過 USB 鏡像並操控 Android 裝置。

## 功能

- 同時鏡像多台裝置，每台各自一個視窗
- 用滑鼠和鍵盤操控裝置
- 截圖，以及將螢幕錄成 MP4（可選擇是否錄製聲音）
- 在 Mac 上播放裝置的聲音（Android 11 或以上版本；Android 11 和 12 播放期間裝置會靜音）
- 旋轉螢幕、鎖定／喚醒、關閉裝置螢幕、保持喚醒、顯示觸控點、拷貝 Logcat
- 將 APK 拖到視窗上即可安裝
- 透過 Wi-Fi 連線
- 介面支援 English、日本語、简体中文、繁體中文

## 系統需求

- 搭載 Apple 晶片的 Mac，macOS 14 或以上版本
- adb：`brew install --cask android-platform-tools`
- 已開啟 USB 偵錯的 Android 裝置

## 安裝

編譯 App（需要 Xcode 27）：

```bash
./scripts/build.sh
```

再將 `build/PlugMirror.app` 移到「應用程式」資料夾。

如果將 App 複製到其他 Mac，第一次打開時會被 macOS 阻擋：請前往「系統設定」→「隱私權與安全性」，按一下「強制打開」。

## 使用方式

連接裝置後，在「我的裝置」視窗按一下「檢視」。視窗工具列有截圖、錄影和聲音；齒輪選單裡有裝置控制項目和「設定…」。

| Mac | 裝置 |
| --- | --- |
| 按一下、拖移 | 點一下、滑動 |
| 按右鍵 | 返回 |
| 捲動 | 捲動 |
| Control＋拖移 | 雙指縮放 |
| 輸入文字 | ASCII 文字、Return、Delete、方向鍵 |
| ⌘V | 貼上（任何文字） |
| 拖入 `.apk` | 安裝 |

如要透過 Wi-Fi 連線：在裝置以 USB 連接、且與 Mac 位於同一網路時，從該裝置的 **⋯** 選單選擇「透過 Wi-Fi 連線」。

如果 PlugMirror 找不到 adb，請選擇「PlugMirror」→「指定 adb 位置…」。

## 授權

PlugMirror 採用 [Apache License 2.0](LICENSE) 授權。

## 致謝

PlugMirror 內附 [scrcpy](https://github.com/Genymobile/scrcpy) v5.1 的裝置端 server（Copyright © 2018 Genymobile、© 2018–2026 Romain Vimont，採用 Apache License 2.0 授權）。其授權與版權聲明見 [`Resources/scrcpy-server-LICENSE.txt`](Resources/scrcpy-server-LICENSE.txt)，也已包含在 App 中。PlugMirror 與 scrcpy 專案無關。
