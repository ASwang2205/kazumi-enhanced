"""Cold-boot a disposable, headless, offline AOSP guest on Windows. Never starts ADB."""
import argparse
import ctypes as c
from ctypes import wintypes as w
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import time

GUEST_MIB = 1536
MIN_FREE_BYTES = int(3.3 * 1024 ** 3)
BOOT = re.compile(rb"boot completed in|processing action [(]sys[.]boot_completed=1[)]", re.I)

def emit(state, pct, message):
    directory = os.environ.get("DSH_PROGRESS_DIR")
    if directory:
        event = dict(v=1, task="tcg_boot.py", state=state, pct=pct, msg=message)
        with (Path(directory) / "tcg_boot.py.jsonl").open("a", encoding="utf-8") as f:
            print(json.dumps(event), file=f)
    print(message, flush=True)

class Memory(c.Structure):
    _fields_ = [("size", w.DWORD), ("load", w.DWORD)] + [
        (n, c.c_uint64) for n in ("total", "available", "page_total", "page_available",
                                 "virtual_total", "virtual_available", "virtual_extended")]

class BasicLimit(c.Structure):
    _fields_ = [("process_time", c.c_int64), ("job_time", c.c_int64), ("flags", w.DWORD),
                ("minimum_ws", c.c_size_t), ("maximum_ws", c.c_size_t), ("active", w.DWORD),
                ("affinity", c.c_size_t), ("priority", w.DWORD), ("scheduling", w.DWORD)]

class ExtendedLimit(c.Structure):
    _fields_ = [("basic", BasicLimit), ("io", c.c_uint64 * 6), ("process_memory", c.c_size_t),
                ("job_memory", c.c_size_t), ("peak_process", c.c_size_t), ("peak_job", c.c_size_t)]

def win(api, name, args, result):
    fn = getattr(api, name)
    fn.argtypes = args
    fn.restype = result
    return fn

def api():
    return c.WinDLL("kernel32", use_last_error=True)

def free_memory():
    info = Memory()
    info.size = c.sizeof(info)
    if not win(api(), "GlobalMemoryStatusEx", [c.POINTER(Memory)], w.BOOL)(c.byref(info)):
        raise c.WinError(c.get_last_error())
    return info.available

class GuestJob:
    def __enter__(self):
        k = api()
        self.close = win(k, "CloseHandle", [w.HANDLE], w.BOOL)
        self.assign = win(k, "AssignProcessToJobObject", [w.HANDLE, w.HANDLE], w.BOOL)
        create = win(k, "CreateJobObjectW", [c.c_void_p, w.LPCWSTR], w.HANDLE)
        configure = win(k, "SetInformationJobObject", [w.HANDLE, c.c_int, c.c_void_p, w.DWORD], w.BOOL)
        self.handle = create(None, None)
        if not self.handle:
            raise c.WinError(c.get_last_error())
        limits = ExtendedLimit()
        limits.basic.flags = 0x2000  # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if not configure(self.handle, 9, c.byref(limits), c.sizeof(limits)):
            error = c.get_last_error()
            self.close(self.handle)
            raise c.WinError(error)
        return self

    def start(self, command, env, log):
        proc = subprocess.Popen(command, env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                creationflags=subprocess.CREATE_NO_WINDOW | 0x4)  # CREATE_SUSPENDED
        try:
            if not self.assign(self.handle, int(proc._handle)):
                raise c.WinError(c.get_last_error())
            resume = win(c.WinDLL("ntdll"), "NtResumeProcess", [w.HANDLE], c.c_long)
            if resume(int(proc._handle)) != 0:
                raise RuntimeError("Could not resume the job-confined emulator")
        except BaseException:
            proc.kill()
            proc.wait(timeout=10)
            raise
        self.proc = proc
        return proc

    def __exit__(self, *_):
        self.close(self.handle)
        if hasattr(self, "proc"):
            self.proc.wait(timeout=10)

def reserve_tcp():
    port = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    port.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
    port.bind(("127.0.0.1", 0))
    return port

def prepare(work):
    name = "kazumi_tcg"
    avd_root = work / "avds"
    profile = avd_root / (name + ".avd")
    profile.mkdir(parents=True)
    user = work / "android-home"
    user.mkdir()
    ini = avd_root / (name + ".ini")
    ini.write_text(chr(10).join(["avd.ini.encoding=UTF-8", f"path={profile}", "target=android-31", ""]),
                   encoding="utf-8")
    (profile / "config.ini").write_text(chr(10).join([
        f"AvdId={name}", f"avd.ini.displayname={name}", "avd.ini.encoding=UTF-8",
        "abi.type=x86_64", "hw.cpu.arch=x86_64", "hw.cpu.ncore=2", f"hw.ramSize={GUEST_MIB}",
        "hw.lcd.width=360", "hw.lcd.height=640", "hw.lcd.density=160",
        "hw.gpu.enabled=yes", "hw.gpu.mode=swiftshader", "hw.audioInput=no",
        "hw.camera.back=none", "hw.camera.front=none", "hw.sdCard=no", "hw.bluetooth=no",
        "disk.dataPartition.size=2048M", "image.sysdir.1=system-images/android-31/default/x86_64/",
        "tag.id=default", "tag.display=Default", "PlayStore.enabled=false", "",
    ]), encoding="utf-8")
    return name, avd_root, user

def boot(sdk, work, seconds):
    if free_memory() < MIN_FREE_BYTES:
        emit("cancelled", 0, "Not started: less than 3.3 GiB physical memory available.")
        return 3
    name, avds, user = prepare(work)
    temp = work / "temp"
    temp.mkdir()
    em = sdk / "emulator/emulator.exe"
    if not em.is_file() or not (sdk / "system-images/android-31/default/x86_64/system.img").is_file():
        raise RuntimeError("Emulator and AOSP API 31 x86_64 system image are required")
    env = {key: value for key, value in os.environ.items()
           if not key.upper().startswith(("ANDROID_", "ADB_", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NETSIM_"))}
    with reserve_tcp() as no_adb:
        env.update(ANDROID_HOME=str(sdk), ANDROID_SDK_ROOT=str(sdk), ANDROID_AVD_HOME=str(avds),
                   ANDROID_USER_HOME=str(user), ANDROID_SDK_HOME=str(user), HOME=str(user),
                   USERPROFILE=str(user), ANDROID_I_WANT_MY_TCG="yes",
                   TEMP=str(temp), TMP=str(temp), TMPDIR=str(temp), LOCALAPPDATA=str(user), APPDATA=str(user),
                   ADB_SERVER_SOCKET=f"tcp:127.0.0.1:{no_adb.getsockname()[1]}",
                   ANDROID_ADB_SERVER_PORT=str(no_adb.getsockname()[1]))
        # Use distinct off-default ports; no ADB server is launched and no real device can be selected.
        with reserve_tcp() as console, reserve_tcp() as transport, reserve_tcp() as ethernet:
            ports = f"{console.getsockname()[1]},{transport.getsockname()[1]}"
            ethernet_port = ethernet.getsockname()[1]
        # QEMU listens only on loopback; no peer connects and no packet is forwarded.
        command = [str(em), "-avd", name, "-ports", ports,
                   "-net-socket", f"listen=127.0.0.1:{ethernet_port}", "-dns-server", "127.0.0.1",
                   "-network-user-mode-options", "restrict=on,ipv6=off",
                   "-wifi-user-mode-options", "restrict=on,ipv6=off",
                   "-feature", "-Wifi", "-feature", "-VirtioWifi", "-feature", "-WiFiPacketStream",
                   "-feature", "-ModemSimulator", "-feature", "-Uwb", "-feature", "-Nfc",
                   "-feature", "-NetsimWebUi", "-feature", "-NetsimCliUi", "-feature", "-Vulkan",
                   "-no-sim", "-no-metrics",
                   "-no-window", "-no-boot-anim", "-no-audio", "-no-snapshot",
                   "-accel", "off", "-memory", str(GUEST_MIB), "-cores", "2",
                   "-gpu", "swiftshader", "-lowram", "-show-kernel"]
        path = work / "emulator.log"
        start = time.monotonic()
        emit("running", 1, "Starting a disposable AOSP API 31 TCG guest (5-minute maximum).")
        with GuestJob() as job, path.open("wb", buffering=0) as log:
            child = job.start(command, env, log)
            offset, tail, prior = 0, b"", -1
            while (elapsed := time.monotonic() - start) < seconds:
                with path.open("rb") as read:
                    read.seek(offset)
                    data = read.read()
                    offset = read.tell()
                if BOOT.search(tail + data):
                    emit("done", 100, "AOSP guest reported boot completion; stopping disposable guest.")
                    return 0
                tail = (tail + data)[-256:]
                if child.poll() is not None:
                    emit("failed", 0, f"Emulator exited ({child.returncode}) before proven boot.")
                    return 1
                tick = int(elapsed) // 15
                if tick != prior:
                    emit("running", min(99, int(100 * elapsed / seconds)), "Waiting for guest boot evidence.")
                    prior = tick
                time.sleep(min(1, max(0, seconds - elapsed)))
        emit("failed", 0, "Deadline reached without verified Android boot; process tree stopped.")
        return 2

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sdk", type=Path, default=os.environ.get("ANDROID_HOME"))
    parser.add_argument("--seconds", type=int, default=300, choices=range(1, 301), metavar="1..300")
    parser.add_argument("--run", action="store_true", help="Explicitly start the disposable guest")
    args = parser.parse_args()
    if os.name != "nt" or not args.sdk:
        parser.error("Windows and --sdk/ANDROID_HOME are required")
    if not args.run:
        print(f"Available physical memory: {free_memory()/1024**3:.2f} GiB; no emulator or ADB started.")
        return 0
    directory = Path(__file__).resolve().parents[2] / "build/android-sdk"
    directory.mkdir(parents=True, exist_ok=True)
    location = Path(tempfile.mkdtemp(prefix="tcg-", dir=directory))
    try:
        return boot(args.sdk.absolute(), location, args.seconds)
    except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
        emit("failed", 0, f"TCG setup did not complete ({type(exc).__name__}).")
        return 1
    except KeyboardInterrupt:
        emit("cancelled", 0, "TCG check cancelled; process tree stopped.")
        return 130

if __name__ == "__main__":
    sys.exit(main())
