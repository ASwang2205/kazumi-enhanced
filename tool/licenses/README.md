# 可重复的许可证核查

从项目根目录运行。生成清单只读取已解析的本地依赖，无外部请求；执行前需使用当前 Flutter SDK 正常完成 `flutter pub get`。

```sh
dart tool/licenses/inventory.dart build/licenses/dart-inventory.json
dart tool/licenses/inventory.dart --strict build/licenses/dart-inventory.json
```

省略路径会输出 JSON 到标准输出；`--strict` 在写出清单后，对根目录中没有已识别的许可证或通知文件、版本不符或缺少依赖的记录返回 2（读写本身失败返回 1）。Flutter SDK 子包常共享 SDK 根许可，收到该标记不表示无许可；需附上 SDK 的许可证原文与二进制通知并审查实际构件。清单提供包名、锁版本、包类型、开发/运行声明、Git 锁定提交及本地根通知文件名，不含绝对路径、远端 URL 或凭据。根 NOTICE 的存在不是许可鉴定；清单包括开发包，不推定实际打入发行构件。

## 核查 Android JNI

采用官方 Maven Central、JDK `jar` 及已安装 NDK 的 `llvm-readelf`、`llvm-strings`。以下示例适用于 POSIX shell；Windows 可用 `Get-FileHash -Algorithm SHA256` 替代 `sha256sum`，用 PowerShell `Select-String` 替代 `grep`，命令参数相同。二进制只放在忽略的 `build/` 目录。

```sh
work=build/licenses/jni
base=https://repo.maven.apache.org/maven2/org/libtorrent4j
version=2.1.0-39
mkdir -p "$work"
for artifact in libtorrent4j libtorrent4j-android-arm64 libtorrent4j-android-x86_64; do
  jarfile="$artifact-$version.jar"
  curl -fLsS "$base/$artifact/$version/$jarfile" -o "$work/$jarfile" || exit 1
  sha256sum "$work/$jarfile"
  jar tf "$work/$jarfile"
done
(
  cd "$work" || exit 1
  jar xf "libtorrent4j-android-arm64-$version.jar" lib/arm64-v8a/libtorrent4j.so
  jar xf "libtorrent4j-android-x86_64-$version.jar" lib/x86_64/libtorrent4j.so
  for so in lib/*/libtorrent4j.so; do
    llvm-readelf -h -d -n "$so"
    llvm-strings "$so" | grep -E 'OpenSSL 3[.]5[.]5|^libdatachannel$|^juice_create$|^usrsctp_init$|plog' | head -n 20
  done
)
```

对照 [版本、摘要和版权声明](../../docs/enhanced/THIRD_PARTY.md)。符号和字符串只用于印证，不足以排除静态依赖；对最终应用仍要核对对应源、构建映射、完整归属通知以及 APK 实际交付组件。
