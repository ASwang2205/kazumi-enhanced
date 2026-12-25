# Kazumi Enhanced 第三方许可证与发布前核查

此台账区分本次源代码发布与历史构建验证。源码基于上游 `2378aa61`，保留上游许可、贡献者归属和第三方声明。本版本仅公开 Android、Windows 的源代码及构建所需资源，不包含预编译应用。

## 上游与随包资源

- **Kazumi 源代码**：沿用 [GPL-3.0](../../LICENSE)，原始项目与贡献者归属见 [上游固定提交](https://github.com/Predidit/Kazumi/tree/2378aa6104338b9a68ff518732d08178467eb6ca)。分发编译产物时按 GPL 第 5、6 节提供对应源码及必要的构建说明，不附加额外使用限制。
- **图标**：上游 [美术说明](https://github.com/Predidit/Kazumi/blob/2378aa61/README.md#美术资源) 限制原图的再分发。当前分叉新图由 [独立绘制脚本](../../tool/brand_icons.py) 生成，不输入任何原图像素；不提供原版图标、截图或商店物料。
- **字体**：本版使用平台字体，不随应用或源码分发上游 MiSans 字体。
- **Anime4K 着色器**：仓库内 [MIT 声明](../../assets/shaders/LICENSE)（bloc97）。随发行物附声明，并区分上游与本分叉修改。其他图片、动图、第三方标志、字体和历史商店素材不是因存于 GPL 仓库就当然受 GPL 许可；需要按发行构件审查来源。

## 本分叉 Dart 增量

| 包 | 锁定版本 | 已核对的文本 |
|---|---|---|
| `sqflite` | `2.4.2+1` | [BSD-2-Clause](licenses/sqflite-LICENSE.txt)；原锁已有，从传递变为直接依赖。 |
| `sqflite_common` | `2.5.8` | [BSD-2-Clause](licenses/sqflite_common-LICENSE.txt)；原锁已有，从传递变为直接依赖。 |
| `sqflite_common_ffi` | `2.3.6` | [BSD-2-Clause](licenses/sqflite_common_ffi-LICENSE.txt)；新增，Windows/Linux 的 FFI 路径。 |
| `sqlite3` | `2.9.4` | Dart 绑定 [MIT](licenses/sqlite3-LICENSE.txt)；新增，不能和 [SQLite 核心](https://sqlite.org/copyright.html) 的公有领域声明混同。实际打包的 SQLite DLL、系统库或插件需按平台确认。 |

`sqflite_android 2.4.2+3`、`sqflite_darwin 2.4.2`、`sqflite_platform_interface 2.4.0` 在锁中作为传递包。Flutter 层许可证不能覆盖 Gradle、Flutter 引擎、`ech_http`、`libmpv` / FFmpeg 或其他原生预编译件。现有 [ech_http 原生说明](../../licenses/ech_http/THIRD_PARTY_NOTICES.md) 独立保留，并按最终选择的构件重核版本与通知；不能把宿主测试用 Windows `libmpv` 等同于 Android 的实际制品。需要针对最终二进制追踪原生组件来源、配置、许可证和对应源代码。

## Android libtorrent / JNI `2.1.0-39`

共同版本锁定于 [Gradle](../../android/app/build.gradle)。Maven [Java POM](https://repo.maven.apache.org/maven2/org/libtorrent4j/libtorrent4j/2.1.0-39/libtorrent4j-2.1.0-39.pom)、[ARM64 POM](https://repo.maven.apache.org/maven2/org/libtorrent4j/libtorrent4j-android-arm64/2.1.0-39/libtorrent4j-android-arm64-2.1.0-39.pom)、[x86_64 POM](https://repo.maven.apache.org/maven2/org/libtorrent4j/libtorrent4j-android-x86_64/2.1.0-39/libtorrent4j-android-x86_64-2.1.0-39.pom) 均列 MIT；此标签只描述 Maven 项目，不足以覆盖 `.so` 内静态代码。对应 [发行标签](https://github.com/aldenml/libtorrent4j/releases/tag/v2.1.0-39) 解引用得到 `da7d2403f06a0939bc2c51a88e67a6c4a85512ef`，其 `swig/deps/libtorrent` 锁为 `24a3adf35d3e689bde700371337aad61b160bafa`（版本字符串 `2.1.0.0`）。对应标签的 Android 工作流和发行说明均列 Boost 1.90.0、OpenSSL 3.5.5、NDK r29、SWIG 4.4.1；仓库中更旧的本地构建脚本不能作为这些发行 JAR 的版本证明。

已按 [取证命令](../../tool/licenses/README.md#核查-android-jni) 打开两个正式 JNI JAR：只包含相应 `lib/<abi>/libtorrent4j.so`，无附带 notice；ELF 架构分别是 AArch64、x86-64，两者 `NEEDED` 仅为 `libdl.so`、`libm.so`、`libc.so`，两者均检出 `OpenSSL 3.5.5 27 Jan 2026`、`libdatachannel`、`juice_create`、`usrsctp_init`、`plog` 和 NDK libc++ 字符串。只依赖系统 `.so` 不代表没有其他第三方组件，静态链接的内容也有许可义务。

| Maven JAR | SHA-256 |
|---|---|
| `libtorrent4j-2.1.0-39.jar` | `f3cc58c318c7bcb680c9e20fd69695dd149602f33ccd953f932790dc771a4e35` |
| `libtorrent4j-android-arm64-2.1.0-39.jar` | `59aa4c32c0dc62c95e24c2e3fdf805624625a1f8214e2442fae492e381ecbbdc` |
| `libtorrent4j-android-x86_64-2.1.0-39.jar` | `07ed97a0cbffbd8573a838e42549aa139b04d00ae2769eeef1a6a5402aba0cf3` |

| 原生组件 | 许可与来源 |
|---|---|
| libtorrent4j `v2.1.0-39` | [MIT：Alden Torres / FrostWire](licenses/libtorrent4j-MIT.txt)；[版本标签原文](https://github.com/aldenml/libtorrent4j/blob/v2.1.0-39/LICENSE.md)。 |
| libtorrent `24a3adf35d3e689bde700371337aad61b160bafa` | [BSD-3-Clause](licenses/libtorrent-BSD-3-Clause.txt)；[精确源版本](https://github.com/arvidn/libtorrent/tree/24a3adf35d3e689bde700371337aad61b160bafa)。 |
| Boost `1.90.0`；OpenSSL `3.5.5` | [BSL-1.0](licenses/Boost-BSL-1.0.txt)；[Apache-2.0](licenses/OpenSSL-Apache-2.0.txt)。 |
| libdatachannel `a4d3211da33bc1114ae50d2dd12f4186b67aaba4`；libjuice `5948a4162d37bc213d6051b67ee2876ccc5a99a6` | [libdatachannel MPL-2.0](licenses/libdatachannel-MPL-2.0.txt)、[libjuice MPL-2.0](licenses/libjuice-MPL-2.0.txt)；按 MPL §3.2 告知获取对应源代码的合理方法、保留文件级声明和改动，不把两者的许可证误记成 MIT。 |
| usrsctp `fec583d54493f879d2ae44a743423bf8a04371ab`；plog `94899e0b926ac1b0f4750bfbd495167b4a6ae9ef` | 分别 [BSD-3-Clause](licenses/usrsctp-BSD-3-Clause.txt)、[MIT](licenses/plog-MIT.txt)，见 [libdatachannel 锁定树](https://github.com/paullouisageneau/libdatachannel/tree/a4d3211da33bc1114ae50d2dd12f4186b67aaba4/deps)。 |
| libSRTP `ee1a77c9f9dc02c42bda9901038c500c5efe4cfa`；nlohmann/json `55f93686c01528224f448c19128836e7df245f72` | 上游锁定树组件，[BSD-3-Clause](licenses/libSRTP-BSD-3-Clause.txt)、[MIT](licenses/nlohmann-json-MIT.txt)（按实际编入的文件另查单文件声明）；本次未确认二者是否编入 Maven `.so`。 |
| Android NDK r29 libc++ / 编译器运行时 | 随构件核对发行版本的 NDK/LLVM notice（Apache-2.0 with LLVM Exceptions 等）；不能把本项目用于读取 ELF 的 NDK 28.2 误当作上游编译器。 |

## 发布门槛

1. 分发二进制前须另外核验签名、ABI、ELF、DEX、依赖声明、平台素材和原生运行时的完整许可，不以 Maven 元数据代替。
2. 保留本目录通知以及各制品新增的原样版权说明，并把适用的通知和对应源代码获取方式随发布包或发行页送达；应用 Flutter 的 Dart 许可证页面不会自动覆盖 Gradle/JNI 和独立资产。MPL 文件及 GPL 对应源码、工具链版本/构建脚本和下载入口按实际发布物落实，不能仅链接项目首页。
3. 原图、字体和上游商店图必须取得可证明的发行权或在相应发布物替换/排除。发版前重新核对素材、包版本、Git 解析 ref 和关于页链接指向。
4. [清单工具](../../tool/licenses/README.md) 已在 Flutter 3.50.4 的本地解析上运行：[246 个锁定包](DART_INVENTORY.json)；3 项没有独立包根 NOTICE（`flutter_localizations`、`flutter_test`、`flutter_web_plugins` 均属 SDK，`flutter_test` 为直接开发依赖）。已附 [Flutter SDK 根许可](licenses/flutter-BSD-3-Clause.txt)；公开发行前仍应复核 SDK 二进制通知。清单不会自动判定最终 tree-shaking、原生依赖或未知许可类型。
