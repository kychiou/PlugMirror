# PlugMirror

[English](README.md) | 日本語 | [简体中文](README.zh-CN.md) | [繁體中文](README.zh-TW.md)

MacからUSB経由でAndroidデバイスをミラーリングし、操作します。

## 機能

- 複数のデバイスを同時にミラーリング（デバイスごとに1つのウインドウ）
- マウスとキーボードでデバイスを操作
- スクリーンショットの撮影と、MP4への画面録画（音声の有無を選択可能）
- デバイスの音声をMacで再生（Android 11以降。Android 11と12では再生中はデバイス側が消音されます）
- 画面を回転、ロック／スリープ解除、デバイスの画面をオフ、スリープしない、タップを表示、Logcatをコピー
- APKをウインドウにドラッグしてインストール
- Wi-Fiで接続
- English、日本語、简体中文、繁體中文に対応

## 動作環境

- Appleシリコン搭載のMac、macOS 14以降
- adb：`brew install --cask android-platform-tools`
- USBデバッグをオンにしたAndroidデバイス

## インストール

アプリケーションをビルドします（Xcode 27が必要です）：

```bash
./scripts/build.sh
```

`build/PlugMirror.app`を「アプリケーション」フォルダに移動します。

別のMacにコピーした場合、初回はmacOSによってブロックされます。「システム設定」→「プライバシーとセキュリティ」で「このまま開く」をクリックしてください。

## 使い方

デバイスを接続し、「マイデバイス」ウインドウで「表示」をクリックします。ウインドウのツールバーにはスクリーンショット、録画、音声があり、歯車メニューにはデバイスの操作と「設定…」があります。

| Mac | デバイス |
| --- | --- |
| クリック、ドラッグ | タップ、スワイプ |
| 右クリック | 戻る |
| スクロール | スクロール |
| Control＋ドラッグ | ピンチ |
| 文字入力 | ASCII文字、Return、Delete、矢印キー |
| ⌘V | ペースト（任意のテキスト） |
| `.apk`をドロップ | インストール |

Wi-Fiで接続するには、デバイスをUSBで接続し、Macと同じネットワークにある状態で、デバイスの**⋯**メニューから「Wi-Fiで接続」を選択します。

PlugMirrorがadbを見つけられない場合は、「PlugMirror」→「adbの場所を指定…」を選択してください。

## ライセンス

PlugMirrorは[Apache License 2.0](LICENSE)のもとで公開されています。

## 謝辞

PlugMirrorには[scrcpy](https://github.com/Genymobile/scrcpy) v5.1のデバイス側サーバが同梱されています（Copyright © 2018 Genymobile、© 2018–2026 Romain Vimont、Apache License 2.0）。ライセンスと著作権表示は[`Resources/scrcpy-server-LICENSE.txt`](Resources/scrcpy-server-LICENSE.txt)にあり、アプリケーションにも含まれています。PlugMirrorはscrcpyプロジェクトとは関係ありません。
