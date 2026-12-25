# APK 与 Android 真机自检

从项目根目录运行。要求 Python 3.9+、Android SDK（默认 Build Tools 36.0.0，以及可选的 Platform Tools）和 Java；SDK 来自 `ANDROID_HOME`／`ANDROID_SDK_ROOT`，也可加 `--sdk SDK目录`。如需指定 Java，设置当前 shell 的 `JAVA_HOME`。脚本不上传文件，不下载依赖，不接受许可证。

## 1. 离线检查

```shell
python tool/device/check.py apk
python tool/device/check.py apk --apk build/app/outputs/flutter-apk/app-release.apk
python tool/device/check.py apk --apk build/app/outputs/flutter-apk/app-arm64-v8a-release.apk --abi arm64-v8a
```

Windows 的 `aapt` 需要 APK **文件名**使用 ASCII；上级目录可以包含 Unicode。无 APK 时只运行 `aapt` 和 `apksigner`，报告 `not_tested`；显式传入不存在的 APK 时失败。有 APK 时，校验 APK 签名、包名、版本和 min/target SDK，并输出 APK 的 SHA-256 和证书 SHA-256。默认要求精确 ABI 集合 `arm64-v8a`、`x86_64`；拆分 APK 可重复使用 `--abi` 指定精确集合。每个 ABI 必须有 `libflutter.so` 和 `libtorrent4j.so`；脚本检查所有 `.so` 的 ELF 位数及架构与 ZIP 目录一致。可用 `--require-lib` 加验其他库；若要确认发布签名而非仅确认存在有效签名，传入从独立可信渠道取得的 `--signer-sha256`。未指定时 `signer_pinned=false`，**不证明是官方发布签名**。

## 2. 显式指定测试设备（可选）

请先自行准备测试设备、授权调试并安装待测 APK。保证脚本指向授权的本地 ADB 服务。将下例中的 `TEST_DEVICE_SERIAL` 替换为该设备的 serial；脚本不枚举设备，也不隐式选择任何设备。

```shell
python tool/device/check.py device --serial TEST_DEVICE_SERIAL
python tool/device/check.py device --serial TEST_DEVICE_SERIAL --duration 120 --interval 30 --output build/device-endurance.jsonl
```

预检仅读取系统 API/ABI 和指定包的版本。采样使用只读 `get-state`、`getprop`、`dumpsys`；不会安装、卸载、启动应用、发输入、清空状态或抓取 logcat。输出仅包含白名单字段，不保留原始 ADB 文本、序列号、设备名、用户路径或媒体数据。自选输出必须是不存在的新文件，并建议放在忽略的 `build/` 目录。

两小时试验请人工维持连续使用并进行随机拖动，另记提交、测试设备型号、网络、复现步骤、测试媒体与结果。脚本记录应用 PSS/RSS、全机电量与电池温度（十分之一摄氏度）、电荷计数（µAh）、电压（mV）、热状态、Android UI 累积渲染帧/卡顿帧计数。全机电池指标不是应用独立功耗，UI 帧不是视频解码掉帧；应另外用播放器内部统计或人工记录。多进程统计歧义、厂商不提供、应用没运行或格式不匹配时记为 `null`，不伪造数值。累积计数可能随进程重启归零。`collected` 只表示采到了观测值，`endurance_acceptance=not_evaluated` 仍需人工判断。

## 3. 本地测试状态

```shell
python -B -m unittest discover -s tool/device -v
```

本机已通过 3 个 ZIP/ELF、清单及采样解析测试。2026-12-25 已分别对项目的 ARM64、x86_64 发布模式 APK 运行离线检查并固定证书指纹；未测试实际设备、未完成两小时耐久试验。本次发布范围见[版本记录](../../RELEASE_NOTES.md)。

从仓库根目录运行 `python -B tool/device/payload.py <apk>`，还可核对生成的 DEX 标记、17 份随包许可（只允许 LF/CRLF 差异）和每个原生库 PT_LOAD 的对齐值及 SHA-256。`all_loads_ge_16k` 表示 ELF 加载段满足 16 KiB 对齐，不是对系统兼容性的判断；ZIP 对齐单独使用 `zipalign -c -P 16 4 <apk>`。
