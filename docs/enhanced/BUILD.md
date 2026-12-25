# 构建与验证 · Android / Windows

本版源码为独立快照；没有上游发行凭据、无关平台和自动发布工作流。使用短 ASCII 路径、Git、Python 3.10+、Flutter stable 3.50.4（Dart 3.14.4）、正确配置的网络和开发工具。首次构建需访问 pub.dev、GitHub、Flutter 存储与平台包仓库。

## 公共准备

```powershell
flutter --version
flutter doctor -v
flutter pub get --enforce-lockfile
dart analyze lib test tool/licenses
```

Windows 需允许 Flutter 创建桌面插件符号链接（开发者模式或已有权限）。也可在有权限的构建机完成依赖还原；本机验证使用锁定插件目录的临时目录联接。不要手改生成的插件注册表。

## Android

JDK 21，SDK 36，Build Tools 36.0.0，NDK 28.2.13676358，CMake 3.22.1；AGP 9.3.1，Kotlin 2.4.20，Gradle 9.5.0-all。最低 API 29，目标 36。插件的 compile SDK 下限对齐 36，不更改插件 min SDK。

```powershell
flutter build apk --release --split-per-abi --target-platform 'android-arm64,android-x64'
python -B tool/device/check.py apk --apk build/app/outputs/flutter-apk/app-arm64-v8a-release.apk --abi arm64-v8a --require-lib libmpv.so --require-lib libapp.so --require-lib libech_http.so
python -B tool/device/payload.py build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
```

另一个目标用 `x86_64` 替代 `arm64-v8a`。开发构建默认调试证书；正式签名从当前进程读取 `KE_KEYSTORE`、`KE_KEY_ALIAS`、`KE_STORE_PASSWORD`、`KE_KEY_PASSWORD`，不在 Git 维护。覆盖安装须证书一致，不能用另一证书覆盖已安装版本。不要在测试后对 APK 使用 `--no-pub`，以免引用开发插件注册表。

## Windows x64 便携目录

Visual Studio 2022（桌面 C++、Windows SDK、MSVC 与 CMake/Ninja）、Python 3.10+、curl、7-Zip。运行端需 WebView2 Runtime 和 Microsoft Visual C++ x64 运行库。

```powershell
flutter build windows --release
```

输出 `build/windows/x64/runner/Release/`。解压或复制到可写目录，保持完整结构并备份 `user-data`。`data` 和各 DLL 缺一不可。Windows runner 隔离了应用名称、路径、快捷方式与单实例标识。`tool/windows_sdk.py` 只为锁定的 WebView 插件从 NuGet 官方地址预取并核验两个固定 SDK，不写全局 NuGet 配置；SQLite DLL 来自 sqflite_common_ffi 2.3.6。

如旧版 tar 不支持 LZMA，或首次原生编译出现 MSVC C2026，待上一命令结束后运行 `python -B tool/windows_test.py --prepare-only`，再重试原命令。它只调整本地构建缓存：检查锁定的 Windows libmpv 归档及每个文件的 SHA-256；分段初始化 ECH CA 数据，不更换证书。可用 `--seven-zip`、`--archive` 指定已经准备好的官方工具和锁定归档。若需重新绘制图标，请使用 Python + Pillow 运行 `python tool/brand_icons.py`。

## 验证

```powershell
python -B tool/windows_test.py -- --reporter expanded
python -B -m unittest discover -s tool/device -v
dart tool/licenses/inventory.dart build/licenses/dart-inventory.json
```

已有完整原生缓存时 `flutter test --no-pub --concurrency=1 --reporter expanded`。不要同时针对同一工作树运行多个 Flutter 命令。可选的 `test/enhanced/adapter/catalog_test.dart` 仅接受用户显式指定的夹具目录 `KE_TEST_CATALOG`（含 index.json、匹配 ID 的包和测试 HTML）与清单 URL `KE_TEST_REMOTE`，默认跳过。`KE_TEST_SITE=1` 另启实际站点冒烟。

[主机 BT 与媒体解码实验](../../tool/stream_test/README.md) · [APK 和 Android 自检](../../tool/device/README.md) · [软件模拟器限制](../../tool/emulator/README.md) · [依赖和许可台账](THIRD_PARTY.md)。原生库的系统通知、字体和授权需按实际分发方式单独复核。
