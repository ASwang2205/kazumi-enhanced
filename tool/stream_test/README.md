# BT / HTTP Range Windows 验证

在仓库根目录运行。脚本只在 `build/range/` 内保存依赖和测试产物，不需要 Flutter、Gradle 或 Android SDK。PowerShell 5.1+ 和 JDK 17+ 均可运行协议测试；完整测试使用 Windows x64 的 libtorrent4j 2.1.0-39、FFmpeg（需有 `lavfi` 和 `libx264`）以及可选的 Windows x64 libmpv / Python 3.8+。脚本不下载媒体。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tool/stream_test/run.ps1 -ProtocolOnly
powershell -NoProfile -ExecutionPolicy Bypass -File tool/stream_test/run.ps1 -Ffmpeg ffmpeg.exe
powershell -NoProfile -ExecutionPolicy Bypass -File tool/stream_test/run.ps1 -Ffmpeg ffmpeg.exe -MpvDll <libmpv-2.dll> -Python python.exe
```

`-Java`、`-Ffmpeg`、`-MpvDll`、`-Python` 可传绝对路径。完整测试通过 Maven Central 获取固定版本的 Kotlin 和 libtorrent4j 依赖，并从 Windows 分类包提取 JNI DLL。所有 BitTorrent 流量只在 `127.0.0.1` 上：本地生成私有无 Tracker 种子，两个本地节点之间手动连接，禁用服务发现，不连接公共 Tracker 或公共节点。FFmpeg 只生成没有音轨的测试图案。

## 验证边界

- `RangeServerTest`：通过真实 HTTP Socket 验证 GET、HEAD、单范围、开放/后缀范围、206/416、错误或重复请求头、回环与令牌隔离、令牌关闭/过期、客户端断开、显式取消、并发读取、连续 seek、上游超时/截断，以及通过稀疏文件读取超过 2 GiB 的绝对偏移。Windows fixture 使用 NTFS sparse flag。
- `NativePlaybackTest`：FFmpeg 即时生成视频，真实种子经本地 seed/leecher 传输并校验，再经生产 `PieceSource` 与 `RangeServer` 读取。验证尾置 `moov` 的 MP4 和 MKV、首尾范围字节、不完整下载时的帧哈希、多个非顺序 seek 帧哈希和最终落盘完整性。
- 可选 `mpv_seek.py`：用指定 libmpv DLL 创建无窗口播放器，以同一 BT Range URL 打开视频，验证初始解码、快速连续 seek 的最终落点和后续随机 seek。
- Windows JVM 或 libmpv 测试不是 Android ARM64 真机、Flutter MediaKit UI、移动网络、耗电或长期稳定性认证。

## 本次实测结果

Windows 10 x64（19045）、Corretto JDK 21、Kotlin 2.4.20、libtorrent4j 2.1.0-39、FFmpeg 9.1 和上游 MediaKit 锁定的 Windows libmpv，完整测试退出码为 0。

| 测试 | 首次 FFmpeg 解码时已下载 / 文件大小（字节） | 结果 |
| --- | ---: | --- |
| 尾置 `moov` 的 MP4 | 8,293,390 / 11,635,726 | 首尾 Range、首帧与五次非顺序 seek 的帧哈希、最终文件完全一致；libmpv 解码和连续/随机 seek 通过 |
| MKV | 6,592,106 / 11,638,378 | 首尾 Range、首帧与五次非顺序 seek 的帧哈希、最终文件完全一致；libmpv 解码和连续/随机 seek 通过 |
| NTFS 稀疏文件 | 不适用 | 从偏移 2,147,483,736 读取尾部 `TAIL`，绝对范围和后缀范围均通过 |

部分下载字节数是首次 FFmpeg 解码结束后采样的，不代表 libmpv 首帧时的下载量或平台性能保证。
