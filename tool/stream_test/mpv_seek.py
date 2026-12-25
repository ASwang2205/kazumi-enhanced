"""Run the upstream Windows libmpv using an opt-in DLL, no UI or audio output."""

import ctypes as c
import os
from pathlib import Path
import sys
import time


dll, url = sys.argv[1:]
dll_dir = os.add_dll_directory(str(Path(dll).resolve().parent))
mpv = c.CDLL(dll)
mpv.mpv_create.restype = c.c_void_p
mpv.mpv_initialize.argtypes = (c.c_void_p,)
mpv.mpv_set_option_string.argtypes = (c.c_void_p, c.c_char_p, c.c_char_p)
mpv.mpv_command.argtypes = (c.c_void_p, c.POINTER(c.c_char_p))
mpv.mpv_get_property.argtypes = (c.c_void_p, c.c_char_p, c.c_int, c.c_void_p)
mpv.mpv_wait_event.argtypes = (c.c_void_p, c.c_double)
mpv.mpv_wait_event.restype = c.POINTER(c.c_int)
mpv.mpv_terminate_destroy.argtypes = (c.c_void_p,)
mpv.mpv_terminate_destroy.restype = None


def require(code, stage):
    if code < 0:
        raise RuntimeError(f"libmpv failed during {stage} ({code})")


def command(*parts):
    values = (c.c_char_p * (len(parts) + 1))(*(p.encode("utf-8") for p in parts), None)
    require(mpv.mpv_command(handle, values), parts[0])


def read_property(name, number_format, output):
    status = mpv.mpv_get_property(handle, name, number_format, c.byref(output))
    return output.value if status == 0 else None


def wait_for(predicate, stage, timeout=16):
    until = time.monotonic() + timeout
    while time.monotonic() < until:
        if predicate():
            return
        event = mpv.mpv_wait_event(handle, 0.03)[0]
        if event in (1, 7):  # MPV_EVENT_SHUTDOWN or MPV_EVENT_END_FILE.
            raise RuntimeError(f"libmpv ended during {stage}")
    raise RuntimeError(f"libmpv did not reach {stage}")


def at(target):
    pos = read_property(b"time-pos", 5, c.c_double())
    seeking = read_property(b"seeking", 3, c.c_int())
    width = read_property(b"width", 4, c.c_int64())
    return width == 640 and seeking == 0 and pos is not None and abs(pos - target) < 0.25


handle = mpv.mpv_create()
if not handle:
    raise RuntimeError("libmpv could not allocate a player")
try:
    for key, value in {
        "config": "no", "idle": "yes", "vo": "null", "ao": "null",
        "terminal": "no", "pause": "yes", "load-scripts": "no",
        "hwdec": "no", "cache": "no",
    }.items():
        require(mpv.mpv_set_option_string(handle, key.encode(), value.encode()), key)
    require(mpv.mpv_initialize(handle), "initialize")
    command("loadfile", url)
    wait_for(lambda: at(0.0), "initial decoded video frame")
    # Rapidly replace seek destinations while the stream remains open.
    for target in (13.5, 4.5, 20.0):
        command("seek", str(target), "absolute+exact")
    wait_for(lambda: at(20.0), "final target after rapid seek")
    for target in (2.5, 22.0, 7.0):
        command("seek", str(target), "absolute+exact")
        wait_for(lambda: at(target), f"seek to {target}s")
    print("libmpv decoded and reached all seek targets")
finally:
    mpv.mpv_terminate_destroy(handle)
    dll_dir.close()
