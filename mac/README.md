# Osmium for macOS

独立的 Flutter 桌面工程，与 `mobile/` 同级。界面沿用 Windows 版的侧边栏和页面组织，控件使用 [macos_ui](https://pub.dev/packages/macos_ui)。Mac 是控制端，被控端仍使用 Windows 版。

## 本地构建

目标系统为 macOS 12 或更新版本。构建需要 Mac、Xcode、Flutter 3.47.9 / Dart 3.13.7 和 CMake 3.22+（可用 `brew install cmake` 安装）。从仓库根目录运行：

```sh
git submodule update --init --recursive
cd mac
flutter pub get
flutter run -d macos
# 或构建 Release
flutter build macos --release
```

Release 应用位于 `mac/build/macos/Build/Products/Release/Osmium.app`。Xcode 自动构建并嵌入 `libosmium_mac_engine.dylib`，无需手动复制。C++ 传输、加密、重组和 Opus 音频处理与 Android 共用；macOS 的解码、纹理和音频 I/O 使用 VideoToolbox、Flutter Texture 和 Core Audio。麦克风直通只在会话内开启时申请权限。

## GitHub Actions

`Build Mac` 将 Release 应用打包为同时支持 Apple Silicon 和 Intel 的 `.dmg`。在运行详情的 Artifacts 中下载磁盘映像和 SHA-256 校验文件。产物使用临时签名，供测试使用。

## 验证

```sh
cd mac
flutter analyze
flutter test
```

在 Mac 上构建后，先用 H.264、1080p/60 FPS 分别联调局域网直连与「仅使用云端中继」，然后检查 HEVC、声音、鼠标锁定（Esc 退出）、手柄、剪贴板、文件传输和第三方登录。支持 AV1 硬件解码的 Mac 会显示对应的编码选项。

与 Windows 版的功能差异包括 Mac 被控端、HDR 输出、系统快捷键截获、手柄自定义映射、本地代理开关、GPU 选择和 Windows 服务、驱动与托盘。
