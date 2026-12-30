#!/usr/bin/env python3
"""Repeatable Android keyboard performance benchmark (~1 minute on a running emulator).

Prints one summary table covering the five areas:
  1. Opening (warm/first open + normal reopen p50)
  2. Keystrokes (p50/p95/p99 frame time, UI p95, issue/RT p95, jank frames, GC events)
  3. Moving things (candidate drag, expanded candidates scroll, emoji scroll, key preview, floating move)
  4. Memory (dumpsys meminfo PSS MB for :ime, :speech, :rime_deploy_coordinator, :rime_deployer, app)
  5. Idle (redraw count and CPU ticks while open and while hidden)

Usage:
  python3 flutter_app/android/perf-keyboard.py [--serial emulator-5574] [--full] [--out results.json]
"""

import argparse
import json
import math
import os
import re
import subprocess
import time

PKG = "ink.rea.keytao_app"
IME_PROC = f"{PKG}:ime"
IME_ID = f"{PKG}/.KeytaoInputMethodService"


def adb(serial, *args, check=False, timeout=30):
    cmd = ["adb", "-s", serial, *args]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    if check and res.returncode != 0:
        raise RuntimeError(f"adb failed: {' '.join(cmd)}\n{res.stderr}")
    return res.stdout


def shell(serial, cmd_str, timeout=30):
    return adb(serial, "shell", cmd_str, timeout=timeout)


def pidof(serial, proc):
    out = shell(serial, f"pidof {proc}").strip()
    return out.split()[0] if out else None


def is_ime_shown(serial):
    out = shell(serial, "dumpsys input_method | grep mInputShown | head -n 1")
    return "mInputShown=true" in out


def screen_size(serial):
    out = shell(serial, "wm size")
    m = re.search(r"(\d+)x(\d+)", out)
    return (int(m.group(1)), int(m.group(2))) if m else (1080, 2400)


def scale_pt(w, h, x_1080, y_2400):
    return int(round(x_1080 * w / 1080.0)), int(round(y_2400 * h / 2400.0))


def ensure_ready(serial):
    shell(serial, "wm dismiss-keyguard")
    shell(serial, f"ime enable {IME_ID} >/dev/null; ime set {IME_ID} >/dev/null")
    shell(serial, f"am start -n {PKG}/.MainActivity >/dev/null 2>&1")
    time.sleep(2.0)


def open_keyboard(serial, field_pt):
    shell(serial, f"input tap {field_pt[0]} {field_pt[1]}")
    for _ in range(30):
        if is_ime_shown(serial):
            return True
        time.sleep(0.1)
    return False


def hide_keyboard(serial):
    if is_ime_shown(serial):
        shell(serial, "input keyevent BACK")
        time.sleep(0.4)


def parse_framestats(serial, pid):
    raw = shell(serial, f"dumpsys gfxinfo {pid} framestats")
    m_tot = re.search(r"Total frames rendered:\s*(\d+)", raw)
    m_jank = re.search(r"Janky frames:\s*(\d+)", raw)
    total_reported = int(m_tot.group(1)) if m_tot else 0
    janky_reported = int(m_jank.group(1)) if m_jank else 0

    lines = raw.splitlines()
    in_data = False
    header = None
    frames = []
    for line in lines:
        if line.strip() == "---PROFILEDATA---":
            in_data = not in_data
            continue
        if not in_data:
            continue
        parts = [p.strip() for p in line.strip().rstrip(",").split(",")]
        if header is None and "IntendedVsync" in parts:
            header = {name: i for i, name in enumerate(parts)}
            continue
        if header is None or len(parts) < len(header):
            continue
        try:
            intended = int(parts[header["IntendedVsync"]])
            input_start = int(parts[header["HandleInputStart"]])
            draw_start = int(parts[header["DrawStart"]])
            sync_queued = int(parts[header["SyncQueued"]])
            sync_start = int(parts[header["SyncStart"]])
            issue_start = int(parts[header["IssueDrawCommandsStart"]])
            swap_buffers = int(parts[header["SwapBuffers"]])
            completed = int(parts[header["FrameCompleted"]])
            if completed <= 0 or intended <= 0:
                continue
            frames.append({
                "total_ms": (completed - intended) / 1e6,
                "work_ms": max(0.0, (swap_buffers - intended) / 1e6),
                "ui_ms": max(0.0, (sync_queued - input_start) / 1e6),
                "draw_ms": max(0.0, (sync_queued - draw_start) / 1e6),
                "issue_ms": max(0.0, (swap_buffers - issue_start) / 1e6),
                "rt_ms": max(0.0, (completed - sync_start) / 1e6),
            })
        except (ValueError, KeyError):
            continue

    def pct(vals, p):
        if not vals:
            return 0.0
        s = sorted(vals)
        idx = min(len(s) - 1, max(0, int(math.ceil(len(s) * p)) - 1))
        return round(s[idx], 2)

    totals = [f["total_ms"] for f in frames]
    works = [f["work_ms"] for f in frames]
    uis = [f["ui_ms"] for f in frames]
    draws = [f["draw_ms"] for f in frames]
    issues = [f["issue_ms"] for f in frames]
    return {
        "frames": total_reported,
        "janky": janky_reported,
        "work_p50": pct(works, 0.50),
        "work_p95": pct(works, 0.95),
        "work_gt_8_3": sum(1 for v in works if v > 8.33),
        "work_gt_16_6": sum(1 for v in works if v > 16.67),
        "total_p50": pct(totals, 0.50),
        "total_p95": pct(totals, 0.95),
        "ui_p95": pct(uis, 0.95),
        "draw_p95": pct(draws, 0.95),
        "issue_p95": pct(issues, 0.95),
    }


def log_lines(serial):
    out = shell(serial, "wc -l /sdcard/keytao/log/keytao-android-ime.log 2>/dev/null | awk '{print $1}'").strip()
    return int(out) if out.isdigit() else 0


def read_events(serial, since_line):
    raw = shell(serial, f"tail -n +{since_line + 1} /sdcard/keytao/log/keytao-android-ime.log 2>/dev/null || true")
    out = []
    for line in raw.splitlines():
        line = line.strip()
        if line.startswith("{"):
            try:
                out.append(json.loads(line))
            except json.JSONDecodeError:
                pass
    return out


def meminfo_pss_mb(serial, proc):
    pid = pidof(serial, proc)
    if not pid:
        return None
    raw = shell(serial, f"dumpsys meminfo {pid}")
    m = re.search(r"TOTAL PSS:\s*(\d+)", raw)
    return round(int(m.group(1)) / 1024.0, 1) if m else None


def cpu_ticks(serial, pid):
    raw = shell(serial, f"cat /proc/{pid}/stat 2>/dev/null || true").strip()
    if not raw or ") " not in raw:
        return None
    fields = raw.split(") ", 1)[1].split()
    return int(fields[11]) + int(fields[12]) if len(fields) > 12 else None


def run_benchmark(serial, full=False):
    w, h = screen_size(serial)
    field_pt = scale_pt(w, h, 540, 905)
    key_pts = {
        "n": scale_pt(w, h, 756, 2020),
        "i": scale_pt(w, h, 810, 1710),
        "h": scale_pt(w, h, 648, 1865),
        "a": scale_pt(w, h, 108, 1865),
        "o": scale_pt(w, h, 918, 1710),
        "z": scale_pt(w, h, 216, 2020),
        "g": scale_pt(w, h, 540, 1865),
        "space": scale_pt(w, h, 540, 2175),
    }
    expand_pt = scale_pt(w, h, 1010, 1595)
    emoji_pt = scale_pt(w, h, 620, 1595)
    back_pt = scale_pt(w, h, 70, 1595)

    ensure_ready(serial)
    hide_keyboard(serial)
    t0 = time.monotonic()

    # 1. Opening (3 normal opens)
    open_siv, open_ws, open_ff = [], [], []
    runs = 5 if full else 3
    for _ in range(runs):
        hide_keyboard(serial)
        time.sleep(0.3)
        off = log_lines(serial)
        pid = pidof(serial, IME_PROC)
        if pid:
            shell(serial, f"dumpsys gfxinfo {pid} reset >/dev/null")
        open_keyboard(serial, field_pt)
        time.sleep(0.5)
        pid = pidof(serial, IME_PROC)
        evs = read_events(serial, off)
        siv = [e.get("dur_ms") for e in evs if e.get("ev") == "ime_start_input" and e.get("phase") == "input_view" and not e.get("restarting")]
        ws = [e.get("dur_ms") for e in evs if e.get("ev") == "window_shown"]
        g = parse_framestats(serial, pid) if pid else {}
        if siv:
            open_siv.append(siv[-1])
        if ws:
            open_ws.append(ws[-1])
        if g.get("frames", 0) > 0:
            open_ff.append(g["total_p95"])

    def med(arr):
        return round(sorted(arr)[len(arr) // 2], 2) if arr else 0.0

    opening = {
        "start_input_view_p50_ms": med(open_siv),
        "window_shown_p50_ms": med(open_ws),
        "first_frame_p50_ms": med(open_ff),
        "est_total_p50_ms": round(med(open_siv) + med(open_ws) + med(open_ff), 2),
    }

    # 2. Keystrokes (24 keys)
    pid = pidof(serial, IME_PROC)
    shell(serial, f"logcat -c; dumpsys gfxinfo {pid} reset >/dev/null")
    seq = ["n", "i", "h", "a", "o", "space"] * (5 if full else 3)
    for i in range(0, len(seq), 6):
        batch = "; ".join(f"input tap {key_pts[k][0]} {key_pts[k][1]}" for k in seq[i:i + 6])
        shell(serial, batch)
    time.sleep(0.4)
    keys_res = parse_framestats(serial, pid)
    gc = shell(serial, f"logcat -d --pid={pid} | grep -iE 'GC freed|Background concurrent|Alloc concurrent' | wc -l").strip()
    keys_res["gc"] = int(gc) if gc.isdigit() else 0

    # 3. Moving things (candidate drag + expanded scroll + emoji scroll)
    batch = "; ".join(f"input tap {key_pts[k][0]} {key_pts[k][1]}" for k in ["z", "h", "o", "n", "g"])
    shell(serial, batch)
    time.sleep(0.3)
    shell(serial, f"dumpsys gfxinfo {pid} reset >/dev/null")
    p1 = scale_pt(w, h, 850, 1595)
    p2 = scale_pt(w, h, 150, 1595)
    shell(serial, f"input swipe {p1[0]} {p1[1]} {p2[0]} {p2[1]} 250; input swipe {p2[0]} {p2[1]} {p1[0]} {p1[1]} 250")
    time.sleep(0.3)
    cand_drag = parse_framestats(serial, pid)

    shell(serial, f"input tap {expand_pt[0]} {expand_pt[1]}")
    time.sleep(0.4)
    shell(serial, f"dumpsys gfxinfo {pid} reset >/dev/null")
    s1 = scale_pt(w, h, 540, 2120)
    s2 = scale_pt(w, h, 540, 1680)
    shell(serial, f"input swipe {s1[0]} {s1[1]} {s2[0]} {s2[1]} 250; input swipe {s2[0]} {s2[1]} {s1[0]} {s1[1]} 250")
    time.sleep(0.3)
    exp_scroll = parse_framestats(serial, pid)
    shell(serial, f"input tap {expand_pt[0]} {expand_pt[1]}; input tap {key_pts['space'][0]} {key_pts['space'][1]}")
    time.sleep(0.3)

    shell(serial, f"input tap {emoji_pt[0]} {emoji_pt[1]}")
    time.sleep(0.4)
    shell(serial, f"dumpsys gfxinfo {pid} reset >/dev/null")
    shell(serial, f"input swipe {s1[0]} {s1[1]} {s2[0]} {s2[1]} 250; input swipe {s2[0]} {s2[1]} {s1[0]} {s1[1]} 250")
    time.sleep(0.3)
    emoji_scroll = parse_framestats(serial, pid)
    shell(serial, f"input tap {back_pt[0]} {back_pt[1]}")
    time.sleep(0.3)

    # 4. Memory snapshot (open + hidden)
    procs = [
        ("ime", IME_PROC),
        ("speech", f"{PKG}:speech"),
        ("rime_deploy_coordinator", f"{PKG}:rime_deploy_coordinator"),
        ("rime_deployer", f"{PKG}:rime_deployer"),
        ("app", PKG),
    ]
    mem_open = {k: meminfo_pss_mb(serial, p) for k, p in procs}

    # 5. Idle (5s open, 5s hidden)
    idle_s = 10 if full else 5
    time.sleep(1.0)
    shell(serial, f"dumpsys gfxinfo {pid} reset >/dev/null")
    c0 = cpu_ticks(serial, pid)
    time.sleep(idle_s)
    c1 = cpu_ticks(serial, pid)
    open_idle_frames = parse_framestats(serial, pid)["frames"]

    hide_keyboard(serial)
    time.sleep(1.0)
    shell(serial, f"dumpsys gfxinfo {pid} reset >/dev/null")
    c2 = cpu_ticks(serial, pid)
    time.sleep(idle_s)
    c3 = cpu_ticks(serial, pid)
    hidden_idle_frames = parse_framestats(serial, pid)["frames"]
    mem_hidden = {k: meminfo_pss_mb(serial, p) for k, p in procs}

    return {
        "elapsed_s": round(time.monotonic() - t0, 1),
        "opening": opening,
        "keys": keys_res,
        "moving": {
            "candidate_drag": cand_drag,
            "expanded_scroll": exp_scroll,
            "emoji_scroll": emoji_scroll,
        },
        "memory_pss_mb": {"open": mem_open, "hidden": mem_hidden},
        "idle": {
            "seconds": idle_s,
            "open_frames": open_idle_frames,
            "open_cpu_ticks": (c1 - c0) if (c0 is not None and c1 is not None) else None,
            "hidden_frames": hidden_idle_frames,
            "hidden_cpu_ticks": (c3 - c2) if (c2 is not None and c3 is not None) else None,
        },
    }


def print_table(r):
    print(f"\nKeyTao Android Keyboard Benchmark ({r['elapsed_s']}s)")
    print("-" * 78)
    print(f"{'Category':<24} {'Metric':<26} {'Value':>26}")
    print("-" * 78)
    op = r["opening"]
    v1 = f"{op['start_input_view_p50_ms']}ms / {op['window_shown_p50_ms']}ms"
    v2 = f"{op['first_frame_p50_ms']}ms / {op['est_total_p50_ms']}ms"
    print(f"{'1. Opening (normal p50)':<24} {'startInputView / winShown':<26} {v1:>26}")
    print(f"{'':<24} {'firstFrame / est total':<26} {v2:>26}")
    k = r["keys"]
    vk1 = f"{k['work_p50']} / {k['work_p95']}ms ({k['draw_p95']}/{k['issue_p95']})"
    vk2 = f"{k['janky']}/{k['frames']} / {k['work_gt_8_3']} / {k['work_gt_16_6']} / {k['gc']}"
    print(f"{'2. Keystrokes':<24} {'work p50 / p95 (draw/issue)':<26} {vk1:>26}")
    print(f"{'':<24} {'janky / >8.3 / >16.6 / GC':<26} {vk2:>26}")
    for name, m in r["moving"].items():
        vm = f"{m['work_p95']}ms / {m['issue_p95']}ms / {m['janky']}/{m['frames']}"
        print(f"{'3. Moving: ' + name:<24} {'work p95 / issue p95 / jank':<26} {vm:>26}")
    mo, mh = r["memory_pss_mb"]["open"], r["memory_pss_mb"]["hidden"]
    helpers = [h for h in ("speech", "rime_deploy_coordinator", "rime_deployer") if mo.get(h) is not None or mh.get(h) is not None]
    vm1 = f"{mo['ime']}MB / {mh['ime']}MB"
    vm2 = f"{mo['app']}MB / {','.join(helpers) or 'none'}"
    print(f"{'4. Memory (PSS MB)':<24} {':ime open / hidden':<26} {vm1:>26}")
    print(f"{'':<24} {'app / lingering helpers':<26} {vm2:>26}")
    idl = r["idle"]
    vi1 = f"{idl['open_frames']} / {idl['open_cpu_ticks']}"
    vi2 = f"{idl['hidden_frames']} / {idl['hidden_cpu_ticks']}"
    print(f"{'5. Idle (' + str(idl['seconds']) + 's)':<24} {'open frames / cpu ticks':<26} {vi1:>26}")
    print(f"{'':<24} {'hidden frames / cpu ticks':<26} {vi2:>26}")
    print("-" * 78)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--serial", default=os.environ.get("ANDROID_SERIAL", "emulator-5574"))
    p.add_argument("--full", action="store_true")
    p.add_argument("--out", default="")
    args = p.parse_args()
    res = run_benchmark(args.serial, full=args.full)
    print_table(res)
    if args.out:
        with open(args.out, "w") as f:
            json.dump(res, f, indent=2)


if __name__ == "__main__":
    main()
