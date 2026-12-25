# Windows headless Android preflight

This diagnostic checks an installed emulator and the AOSP `default;x86_64` image (API 31 by default). It does not boot a guest, start ADB, change Windows features, install drivers, or accept SDK licenses.

```powershell
pwsh -NoProfile -File ./tool/emulator/check.ps1 -AndroidSdk $env:ANDROID_HOME -Api 31
```

The exit code comes from `emulator -accel-check`. Zero means an accelerator was reported; it does not prove Android or the APK can boot. A nonzero code means do not assume a headless test is possible. On a suitable host, use a new AVD in a workspace-local `ANDROID_AVD_HOME` and test only that emulator. Do not use an attached device by accident.

## Observed on the Windows 10 test host

- Emulator 37.3.10.0 (build 16970787) and the AOSP API 31 x86_64 image (revision 5; no Play Store) were downloaded from the Google repositories listed below, and checked against the published package sizes and SHA-1 values. No SDK license acceptance was performed.
- `-accel-check` exited 6: `Android Emulator hypervisor driver is not installed on this machine`. Windows reported `HypervisorPresent=False` although processor firmware virtualization and SLAT were enabled.
- Without the experimental TCG override, the fresh guest detected the image, logged `Increasing RAM size to 2048MB`, and then rejected `-accel off`: `Software CPU emulation (-accel off) is not supported.`

| Official Google package index | ZIP | Bytes | Published SHA-1 |
| --- | --- | ---: | --- |
| [Emulator repository](https://dl.google.com/android/repository/repository2-3.xml) | `emulator-windows_x64-16970787.zip` | 456613348 | `7599293267e61ce67423f87848ff8219da09258b` |
| [AOSP image repository](https://dl.google.com/android/repository/sys-img/android/sys-img2-3.xml) | `x86_64-31_r05.zip` | 657246510 | `58bff3cb182c79bbfe3980fe77b87b51b9f7ad71` |

## Explicit software-only boot diagnostic

Run the preflight without `--run`; it reports available physical memory without starting the emulator or ADB. Use `--run` only when a disposable guest and up to five minutes of emulator load are acceptable.

```powershell
python -B ./tool/emulator/tcg_boot.py --sdk $env:ANDROID_HOME
python -B ./tool/emulator/tcg_boot.py --sdk $env:ANDROID_HOME --run
```

The diagnostic requires Python 3.10+ on Windows and at least 3.3 GiB of free physical memory. It creates a separate 360×640 AVD under `build/android-sdk`, sets `ANDROID_I_WANT_MY_TCG=yes` for the emulator child only, requests two cores and 1536 MiB RAM (the emulator may raise this to 2048 MiB), and disables snapshots and audio. The guest Ethernet socket listens only on loopback without a forwarding peer. Wi-Fi/radio user-mode networking is restricted, Wi-Fi packet streaming is disabled, and no external ADB server or device is contacted. A Windows Job Object stops the emulator and its descendants on success, early exit, cancellation, or timeout. Raw emulator logs and temporary files are local diagnostics; do not publish them.

Two authorized attempts did not boot Android on this host: the first reached software graphics initialization then failed at the inert Ethernet peer with `can’t connect socket: Resource temporarily unavailable`. The second used an unconnected loopback listener and reached SwiftShader, generated userspace boot properties, and initialized Netsim, then exited with Windows status `0xC0000005` before any guest-kernel or Android boot-completion evidence. No emulator or Netsim processes remained; no ADB server was started by the diagnostic. This does not establish whether the APK runs on Android.
