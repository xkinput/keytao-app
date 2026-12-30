#!/usr/bin/env bash
# Measure Linux desktop IME daemon startup, memory, idle wake-ups, and X11/Wayland panel latency.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RUNS="${RUNS:-3}"
SKIP_BUILD="${SKIP_BUILD:-0}"

WORK_DIR="$(mktemp -d /tmp/keytao-linux-perf.XXXXXX)"
PIDS=()
LAST_DAEMON_LOG=""
dump_logs_on_error() {
  local rc=$?
  if [[ "$rc" -ne 0 ]]; then
    echo "=== perf-linux-ime.sh failed (exit $rc) ===" >&2
    if [[ -n "$LAST_DAEMON_LOG" && -f "$LAST_DAEMON_LOG" ]]; then
      echo "--- daemon log ($LAST_DAEMON_LOG) ---" >&2
      tail -n 120 "$LAST_DAEMON_LOG" >&2 || true
    fi
    if [[ -f "$WORK_DIR/client.stderr" ]]; then
      echo "--- xim_perf_client stderr ---" >&2
      cat "$WORK_DIR/client.stderr" >&2 || true
    fi
  fi
  for pid in "${PIDS[@]:-}"; do
    kill "$pid" 2>/dev/null || true
  done
  rm -rf "$WORK_DIR"
}
trap dump_logs_on_error EXIT

if [[ "$SKIP_BUILD" != "1" ]]; then
  (cd "$REPO_ROOT" && cargo build --release --locked -p keytao-linux-ime)
fi

TARGET_ROOT="${CARGO_TARGET_DIR:-$REPO_ROOT/target}"
BIN="$TARGET_ROOT/release/keytao-ime"
if [[ ! -x "$BIN" ]]; then
  echo "Missing built keytao-ime binary: $BIN" >&2
  exit 1
fi
BIN_SIZE_MB="$(python3 -c "import os; print(f'{os.path.getsize(\"$BIN\") / (1024*1024):.2f}')")"

# Build a minimal X11 XIM client that queries XNQueryInputStyle (matching x11_backend.rs
# PREEDIT_POSITION|STATUS_NOTHING, PREEDIT_NOTHING|STATUS_NOTHING, PREEDIT_NONE|STATUS_NONE),
# supplies XNFontSet when using PREEDIT_POSITION, sends real keys via XFilterEvent, and
# observes the override-redirect X11 candidate window.
XIM_CLIENT="$WORK_DIR/xim_perf_client"
cat > "$WORK_DIR/xim_perf_client.c" <<'EOF'
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/keysym.h>
#include <locale.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

static Window find_panel(Display *dpy, Window self_win) {
    Window root_ret, parent_ret, *children = NULL;
    unsigned int nchildren = 0;
    if (!XQueryTree(dpy, DefaultRootWindow(dpy), &root_ret, &parent_ret, &children, &nchildren)) {
        return None;
    }
    Window found = None;
    for (unsigned int i = 0; i < nchildren; i++) {
        if (children[i] == self_win) continue;
        XWindowAttributes attr;
        if (XGetWindowAttributes(dpy, children[i], &attr) &&
            attr.override_redirect && attr.map_state == IsViewable &&
            attr.width > 10 && attr.height > 10) {
            found = children[i];
            break;
        }
    }
    if (children) XFree(children);
    return found;
}

/* Hash of what the panel shows right now; 0 when it is missing, a single flat colour,
 * or covered by the client window, which was mapped later than the panel was created. */
static unsigned long panel_picture(Display *dpy, Window self_win) {
    Window panel = find_panel(dpy, self_win);
    XWindowAttributes attr;
    if (panel == None || !XGetWindowAttributes(dpy, panel, &attr)) return 0;
    XImage *img = XGetImage(dpy, panel, 0, 0, attr.width, attr.height, AllPlanes, ZPixmap);
    if (!img) return 0;
    unsigned long first = XGetPixel(img, 0, 0), hash = 5381;
    int differs = 0;
    for (int y = 0; y < img->height; y++) {
        for (int x = 0; x < img->width; x++) {
            unsigned long px = XGetPixel(img, x, y);
            differs |= px != first;
            hash = hash * 33 + px;
        }
    }
    XDestroyImage(img);
    fprintf(stderr, "panel %dx%d+%d+%d depth %d first %lx picture %lx %s\n", attr.width,
        attr.height, attr.x, attr.y, attr.depth, first, hash, differs ? "drawn" : "FLAT");
    return differs ? hash : 0;
}

static void pump_events(Display *dpy, int ms) {
    double end = now_ms() + ms;
    while (now_ms() < end) {
        while (XPending(dpy) > 0) {
            XEvent ev;
            XNextEvent(dpy, &ev);
            XFilterEvent(&ev, None);
        }
        usleep(1000);
    }
}

static void send_keysym(Display *dpy, Window win, KeySym sym) {
    KeyCode kc = XKeysymToKeycode(dpy, sym);
    XEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.xkey.type = KeyPress;
    ev.xkey.display = dpy;
    ev.xkey.window = win;
    ev.xkey.root = DefaultRootWindow(dpy);
    ev.xkey.keycode = kc;
    ev.xkey.same_screen = True;
    ev.xkey.time = CurrentTime;
    XFilterEvent(&ev, win);
    XFlush(dpy);

    ev.xkey.type = KeyRelease;
    XFilterEvent(&ev, win);
    XFlush(dpy);
}

static double wait_panel(Display *dpy, Window win, int want_visible, int timeout_ms) {
    double start = now_ms();
    while (now_ms() - start < timeout_ms) {
        while (XPending(dpy) > 0) {
            XEvent ev;
            XNextEvent(dpy, &ev);
            XFilterEvent(&ev, None);
        }
        if ((find_panel(dpy, win) != None) == want_visible) {
            return now_ms() - start;
        }
        usleep(1000);
    }
    return -1.0;
}

static int cmp_double(const void *a, const void *b) {
    double da = *(const double *)a, db = *(const double *)b;
    return (da > db) - (da < db);
}

static int style_supported(const XIMStyles *styles, XIMStyle want) {
    if (!styles) return 0;
    for (unsigned short i = 0; i < styles->count_styles; i++) {
        if (styles->supported_styles[i] == want) return 1;
    }
    return 0;
}

static XFontSet create_any_fontset(Display *dpy) {
    const char *patterns[] = {
        "-misc-fixed-medium-r-normal--13-*-*-*-c-*-iso8859-1,fixed,*",
        "fixed,*",
        "*",
    };
    for (size_t i = 0; i < sizeof(patterns) / sizeof(patterns[0]); i++) {
        char **missing = NULL;
        int nmissing = 0;
        char *def_str = NULL;
        XFontSet fs = XCreateFontSet(dpy, patterns[i], &missing, &nmissing, &def_str);
        if (missing) XFreeStringList(missing);
        if (fs) return fs;
    }
    return NULL;
}

int main(int argc, char **argv) {
    int total_cycles = argc > 1 ? atoi(argv[1]) : 125;
    if (!setlocale(LC_ALL, "C.UTF-8")) {
        setlocale(LC_ALL, "");
    }
    if (!XSupportsLocale()) {
        fprintf(stderr, "XSupportsLocale() returned false\n");
    }
    XSetLocaleModifiers("@im=keytao");
    Display *dpy = XOpenDisplay(NULL);
    if (!dpy) { fprintf(stderr, "XOpenDisplay failed\n"); return 1; }

    Window win = XCreateSimpleWindow(dpy, DefaultRootWindow(dpy), 40, 40, 400, 200, 1, 0, 0xffffff);
    XSelectInput(dpy, win, KeyPressMask | KeyReleaseMask | FocusChangeMask | ExposureMask);
    XMapWindow(dpy, win);
    XSync(dpy, False);

    XIM im = NULL;
    for (int i = 0; i < 60 && !im; i++) {
        im = XOpenIM(dpy, NULL, NULL, NULL);
        if (!im) usleep(50000);
    }
    if (!im) { fprintf(stderr, "XOpenIM failed\n"); return 2; }

    XIMStyles *styles = NULL;
    XGetIMValues(im, XNQueryInputStyle, &styles, NULL);
    if (styles) {
        fprintf(stderr, "XIM server styles (%u):", styles->count_styles);
        for (unsigned short i = 0; i < styles->count_styles; i++) {
            fprintf(stderr, " 0x%lx", (unsigned long)styles->supported_styles[i]);
        }
        fprintf(stderr, "\n");
    } else {
        fprintf(stderr, "XGetIMValues(XNQueryInputStyle) returned NULL\n");
    }

    XFontSet fontset = create_any_fontset(dpy);
    XIC ic = NULL;
    XIMStyle pos_style = XIMPreeditPosition | XIMStatusNothing;
    XIMStyle nothing_style = XIMPreeditNothing | XIMStatusNothing;
    XIMStyle none_style = XIMPreeditNone | XIMStatusNone;

    if (fontset && (!styles || style_supported(styles, pos_style))) {
        XPoint spot = { 120, 120 };
        XVaNestedList preedit_attr = XVaCreateNestedList(
            0, XNFontSet, fontset, XNSpotLocation, &spot, NULL);
        ic = XCreateIC(im,
            XNInputStyle, pos_style,
            XNClientWindow, win,
            XNFocusWindow, win,
            XNPreeditAttributes, preedit_attr,
            NULL);
        XFree(preedit_attr);
        if (ic) fprintf(stderr, "XCreateIC succeeded with XIMPreeditPosition|XIMStatusNothing\n");
    }
    if (!ic && (!styles || style_supported(styles, nothing_style))) {
        ic = XCreateIC(im,
            XNInputStyle, nothing_style,
            XNClientWindow, win,
            XNFocusWindow, win,
            NULL);
        if (ic) fprintf(stderr, "XCreateIC succeeded with XIMPreeditNothing|XIMStatusNothing\n");
    }
    if (!ic && (!styles || style_supported(styles, none_style))) {
        ic = XCreateIC(im,
            XNInputStyle, none_style,
            XNClientWindow, win,
            XNFocusWindow, win,
            NULL);
        if (ic) fprintf(stderr, "XCreateIC succeeded with XIMPreeditNone|XIMStatusNone\n");
    }
    if (styles) XFree(styles);
    if (!ic) {
        fprintf(stderr, "XCreateIC failed (fontset=%p)\n", (void *)fontset);
        return 3;
    }

    XSetICFocus(ic);
    pump_events(dpy, 150);

    double t0 = now_ms();
    send_keysym(dpy, win, XK_f);
    double cold_ms = wait_panel(dpy, win, 1, 3000);
    if (cold_ms < 0) { fprintf(stderr, "Cold panel did not appear\n"); return 4; }
    double total_cold_ms = now_ms() - t0;

    pump_events(dpy, 100);
    unsigned long shown = panel_picture(dpy, win);
    send_keysym(dpy, win, XK_Down);
    pump_events(dpy, 100);
    unsigned long moved = panel_picture(dpy, win);
    send_keysym(dpy, win, XK_j);
    pump_events(dpy, 100);
    unsigned long typed = panel_picture(dpy, win);
    if (!shown || !moved || !typed || shown == typed) {
        fprintf(stderr, "Panel is empty, covered or keeps its old picture\n");
        return 6;
    }
    if (shown == moved) fprintf(stderr, "note: Down did not change the picture\n");
    send_keysym(dpy, win, XK_space);
    wait_panel(dpy, win, 0, 2000);

    KeySym wa[] = { XK_f, XK_c, XK_x, XK_s, XK_z };
    KeySym wb[] = { XK_j, XK_e, XK_n, XK_r, XK_g };
    double warm[20];
    for (int i = 0; i < 20; i++) {
        double ts = now_ms();
        send_keysym(dpy, win, wa[i % 5]);
        double w = wait_panel(dpy, win, 1, 2000);
        if (w < 0) { fprintf(stderr, "Warm panel did not appear at %d\n", i); return 5; }
        warm[i] = now_ms() - ts;
        send_keysym(dpy, win, wb[i % 5]);
        pump_events(dpy, 5);
        send_keysym(dpy, win, XK_Down);
        pump_events(dpy, 5);
        send_keysym(dpy, win, XK_space);
        wait_panel(dpy, win, 0, 2000);
    }

    for (int i = 0; i < total_cycles; i++) {
        send_keysym(dpy, win, wa[i % 5]);
        pump_events(dpy, 3);
        send_keysym(dpy, win, wb[i % 5]);
        pump_events(dpy, 3);
        send_keysym(dpy, win, XK_Down);
        pump_events(dpy, 3);
        send_keysym(dpy, win, XK_space);
        pump_events(dpy, 4);
    }
    send_keysym(dpy, win, XK_Escape);
    wait_panel(dpy, win, 0, 2000);

    qsort(warm, 20, sizeof(double), cmp_double);
    printf("METRIC x11_cold_first_panel_ms=%.3f\n", total_cold_ms);
    printf("METRIC x11_warm_next_panel_med_ms=%.3f\n", warm[10]);
    printf("METRIC x11_warm_next_panel_max_ms=%.3f\n", warm[19]);
    fflush(stdout);

    XUnsetICFocus(ic);
    XDestroyIC(ic);
    if (fontset) XFreeFontSet(dpy, fontset);
    XCloseIM(im);
    XDestroyWindow(dpy, win);
    XCloseDisplay(dpy);
    return 0;
}
EOF
gcc -O2 "$WORK_DIR/xim_perf_client.c" -o "$XIM_CLIENT" -lX11

# Isolated user data directory and minimal deployed scheme
export LC_ALL=C.UTF-8
export XMODIFIERS="@im=keytao"
export HOME="$WORK_DIR/home"
export XDG_DATA_HOME="$WORK_DIR/xdg-data"
export XDG_CONFIG_HOME="$WORK_DIR/xdg-config"
export XDG_RUNTIME_DIR="$WORK_DIR/xdg-runtime"
export KEYTAO_RIME_SHARED_DATA_DIR="$WORK_DIR/shared-rime-data"
mkdir -p "$HOME" "$XDG_DATA_HOME/keytao/runtime/builtin/keytao" "$XDG_CONFIG_HOME" "$XDG_RUNTIME_DIR" "$KEYTAO_RIME_SHARED_DATA_DIR"
chmod 700 "$XDG_RUNTIME_DIR"

cat > "$KEYTAO_RIME_SHARED_DATA_DIR/default.yaml" <<'EOF'
config_version: '0.40'
schema_list:
  - schema: keytao
menu:
  page_size: 6
switcher:
  hotkeys: []
EOF

PKG_DIR="$XDG_DATA_HOME/keytao/runtime/builtin/keytao"
printf '{"version":1,"runtime_package":"builtin/keytao"}' > "$XDG_DATA_HOME/keytao/runtime/.keytao-migration.json"
cat > "$PKG_DIR/default.custom.yaml" <<'EOF'
patch:
  schema_list:
    - schema: keytao
EOF
cat > "$PKG_DIR/keytao.schema.yaml" <<'EOF'
schema:
  schema_id: keytao
  name: KeyTaoPerf
  version: '1'
switches:
  - name: ascii_mode
    reset: 0
    states: [Chinese, English]
engine:
  processors:
    - ascii_composer
    - recognizer
    - key_binder
    - speller
    - punctuator
    - selector
    - navigator
    - express_editor
  segmentors:
    - ascii_segmentor
    - matcher
    - abc_segmentor
    - punct_segmentor
    - fallback_segmentor
  translators:
    - table_translator
ascii_composer:
  good_old_caps_lock: false
  switch_key:
    Shift_L: commit_code
speller:
  alphabet: 'abcdefghijklmnopqrstuvwxyz'
  initials: 'abcdefghijklmnopqrstuvwxyz'
translator:
  dictionary: keytao.extended
  enable_user_dict: false
EOF
cat > "$PKG_DIR/keytao.extended.dict.yaml" <<'EOF'
---
name: keytao.extended
version: '1'
sort: original
use_preset_vocabulary: false
...
甲	fj
乙	fj
丙	fj
测试	ce
性能	xn
输入	sr
方法	ff
候选	hx
面板	mb
中国	zg
EOF

"$BIN" --deploy >/dev/null

# Start Xvfb
Xvfb :99 -screen 0 1280x720x24 -nolisten tcp >/dev/null 2>&1 &
XVFB_PID=$!
PIDS+=("$XVFB_PID")
export DISPLAY=:99
sleep 0.5

# Start a private session D-Bus
eval "$(dbus-launch --sh-syntax)"
PIDS+=("$DBUS_SESSION_BUS_PID")

read_proc_mem() {
  python3 - "$1" <<'PY'
import glob, sys
pid = sys.argv[1]
rss = anon = threads = 0
with open(f"/proc/{pid}/status") as f:
    for line in f:
        if line.startswith("VmRSS:"): rss = int(line.split()[1]) / 1024.0
        elif line.startswith("RssAnon:"): anon = int(line.split()[1]) / 1024.0
        elif line.startswith("Threads:"): threads = int(line.split()[1])
switches = 0
for p in glob.glob(f"/proc/{pid}/task/*/status"):
    try:
        with open(p) as f:
            for line in f:
                if line.startswith("voluntary_ctxt_switches:") or line.startswith("nonvoluntary_ctxt_switches:"):
                    switches += int(line.split()[1])
    except FileNotFoundError:
        pass
print(f"{rss:.3f} {anon:.3f} {threads} {switches}")
PY
}

read_proc_threads() {
  python3 - "$1" <<'PY'
import glob, sys
pid = sys.argv[1]
out = {}
for p in glob.glob(f"/proc/{pid}/task/*/status"):
    tid = p.split("/")[-2]
    name = "?"
    sw = 0
    try:
        with open(p) as f:
            for line in f:
                if line.startswith("Name:"): name = line.split(":", 1)[1].strip()
                elif line.startswith("voluntary_ctxt_switches:") or line.startswith("nonvoluntary_ctxt_switches:"):
                    sw += int(line.split()[1])
        out[tid] = (name, sw)
    except FileNotFoundError:
        pass
for tid, (name, sw) in sorted(out.items()):
    print(f"{tid}\t{name}\t{sw}")
PY
}

METRICS_FILE="$WORK_DIR/metrics.tsv"
: > "$METRICS_FILE"
THREAD_NOTE=""

for run in $(seq 1 "$RUNS"); do
  rm -f "$XDG_RUNTIME_DIR/keytao-ime.ready"
  LAST_DAEMON_LOG="$WORK_DIR/daemon-$run.log"
  T0="$(python3 -c 'import time; print(time.monotonic())')"
  "$BIN" --backend=xim >"$LAST_DAEMON_LOG" 2>&1 &
  DPID=$!
  PIDS+=("$DPID")

  READY_MS="$(python3 - "$XDG_RUNTIME_DIR/keytao-ime.ready" "$T0" "$DPID" <<'PY'
import os, sys, time
path, t0, pid = sys.argv[1], float(sys.argv[2]), int(sys.argv[3])
deadline = time.monotonic() + 15.0
while time.monotonic() < deadline:
    if os.path.exists(path):
        print(f"{(time.monotonic() - t0) * 1000.0:.3f}")
        sys.exit(0)
    try:
        os.kill(pid, 0)
    except OSError:
        sys.exit(2)
    time.sleep(0.005)
sys.exit(1)
PY
)"
  echo -e "x11_start_ready_ms\t$READY_MS" >> "$METRICS_FILE"

  sleep 0.8
  read -r RSS0 ANON0 THR0 CS0 <<< "$(read_proc_mem "$DPID")"
  if [[ "$run" -eq 1 ]]; then
    read_proc_threads "$DPID" > "$WORK_DIR/threads-before.tsv"
  fi
  echo -e "daemon_rss_start_mb\t$RSS0" >> "$METRICS_FILE"
  echo -e "daemon_anon_start_mb\t$ANON0" >> "$METRICS_FILE"
  echo -e "daemon_threads_start\t$THR0" >> "$METRICS_FILE"

  # Idle wake-ups per second over 5s before typing
  sleep 5
  read -r _ _ _ CS1 <<< "$(read_proc_mem "$DPID")"
  if [[ "$run" -eq 1 ]]; then
    read_proc_threads "$DPID" > "$WORK_DIR/threads-after.tsv"
    THREAD_NOTE="$(python3 - "$WORK_DIR/threads-before.tsv" "$WORK_DIR/threads-after.tsv" <<'PY'
import sys
def load(p):
    d = {}
    with open(p) as f:
        for line in f:
            tid, name, sw = line.rstrip("\n").split("\t")
            d[tid] = (name, int(sw))
    return d
a, b = load(sys.argv[1]), load(sys.argv[2])
parts = []
for tid, (name, sw1) in sorted(b.items()):
    sw0 = a.get(tid, (name, sw1))[1]
    d = sw1 - sw0
    if d > 0:
        parts.append(f"{name}:{d}")
names = sorted(name for name, _ in b.values())
print("threads=[" + ",".join(names) + "] active_idle_5s=[" + ",".join(parts) + "]")
PY
)"
  fi
  WAKE_IDLE="$(python3 -c "print(f'{($CS1 - $CS0) / 5.0:.3f}')")"
  echo -e "idle_wakeups_per_sec_start\t$WAKE_IDLE" >> "$METRICS_FILE"

  # Drive 500 keys through real X11/XIM and X11Panel
  CLIENT_OUT="$("$XIM_CLIENT" 125 2>"$WORK_DIR/client.stderr")"
  while IFS= read -r line; do
    if [[ "$line" == METRIC\ * ]]; then
      kv="${line#METRIC }"
      echo -e "${kv%%=*}\t${kv#*=}" >> "$METRICS_FILE"
    fi
  done <<< "$CLIENT_OUT"

  read -r RSS500 ANON500 _ _ <<< "$(read_proc_mem "$DPID")"
  echo -e "daemon_rss_after_500keys_mb\t$RSS500" >> "$METRICS_FILE"
  echo -e "daemon_anon_after_500keys_mb\t$ANON500" >> "$METRICS_FILE"

  # Wait 5s hidden, then measure RSS and 5s idle wake-ups
  sleep 5
  read -r RSSH ANONH _ CS2 <<< "$(read_proc_mem "$DPID")"
  echo -e "daemon_rss_hidden_5s_mb\t$RSSH" >> "$METRICS_FILE"
  echo -e "daemon_anon_hidden_5s_mb\t$ANONH" >> "$METRICS_FILE"
  sleep 5
  read -r _ _ _ CS3 <<< "$(read_proc_mem "$DPID")"
  WAKE_HIDDEN="$(python3 -c "print(f'{($CS3 - $CS2) / 5.0:.3f}')")"
  echo -e "idle_wakeups_per_sec_hidden\t$WAKE_HIDDEN" >> "$METRICS_FILE"

  kill "$DPID" 2>/dev/null || true
  wait "$DPID" 2>/dev/null || true
done

# Optional Wayland headless check via weston if available
WAYLAND_NOTE="weston unavailable"
if command -v weston >/dev/null 2>&1; then
  W_SOCK="wayland-keytao-perf"
  weston --backend=headless-backend.so --socket="$W_SOCK" --width=1280 --height=720 --idle-time=0 >/dev/null 2>&1 &
  WPID=$!
  PIDS+=("$WPID")
  sleep 0.8
  if [[ -S "$XDG_RUNTIME_DIR/$W_SOCK" ]]; then
    WAYLAND_NOTE="weston headless"
    WL_EXITED_REASON=""
    for run in $(seq 1 "$RUNS"); do
      rm -f "$XDG_RUNTIME_DIR/keytao-ime.ready"
      LAST_DAEMON_LOG="$WORK_DIR/wl-$run.log"
      WAYLAND_DISPLAY="$W_SOCK" "$BIN" --backend=wayland >"$LAST_DAEMON_LOG" 2>&1 &
      DPID=$!
      PIDS+=("$DPID")
      sleep 1.0
      if kill -0 "$DPID" 2>/dev/null; then
        read -r WRSS WANON WTHR WCS0 <<< "$(read_proc_mem "$DPID")"
        sleep 3
        read -r _ _ _ WCS1 <<< "$(read_proc_mem "$DPID")"
        WWAKE="$(python3 -c "print(f'{($WCS1 - $WCS0) / 3.0:.3f}')")"
        echo -e "wayland_rss_start_mb\t$WRSS" >> "$METRICS_FILE"
        echo -e "wayland_idle_wakeups_per_sec\t$WWAKE" >> "$METRICS_FILE"
      elif [[ -z "$WL_EXITED_REASON" && -f "$LAST_DAEMON_LOG" ]]; then
        WL_EXITED_REASON="$(grep -E "input_method|Wayland backend stopped|unavailable|exiting" "$LAST_DAEMON_LOG" | tail -n 1 | tr '\r\n' ' ' || true)"
      fi
      kill "$DPID" 2>/dev/null || true
      wait "$DPID" 2>/dev/null || true
    done
    if [[ -n "$WL_EXITED_REASON" ]]; then
      WAYLAND_NOTE="weston headless (daemon exited: $WL_EXITED_REASON)"
    fi
  fi
  kill "$WPID" 2>/dev/null || true
fi

COMMIT="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
LOADAVG="$(cat /proc/loadavg)"

python3 - "$METRICS_FILE" "$COMMIT" "$RUNS" "$LOADAVG" "$BIN_SIZE_MB" "$WAYLAND_NOTE" "$THREAD_NOTE" <<'PY'
import collections, statistics, sys
path, commit, runs, loadavg, bin_mb, wl_note, thread_note = sys.argv[1:8]
data = collections.defaultdict(list)
with open(path) as f:
    for line in f:
        k, v = line.strip().split("\t", 1)
        data[k].append(float(v))

print()
print("================ LINUX DESKTOP IME PERF TABLE ================")
print(f"Commit: {commit} | Runs: {runs} | loadavg: {loadavg} | Wayland: {wl_note}")
if thread_note:
    print(f"Threads: {thread_note}")
print()
print("| Metric | Median | Worst | All Runs |")
print("|---|---:|---:|---|")
print(f"| daemon_size_mb | {bin_mb} | {bin_mb} | keytao-ime (release) |")
order = [
    "x11_start_ready_ms",
    "daemon_rss_start_mb",
    "daemon_anon_start_mb",
    "daemon_threads_start",
    "idle_wakeups_per_sec_start",
    "x11_cold_first_panel_ms",
    "x11_warm_next_panel_med_ms",
    "x11_warm_next_panel_max_ms",
    "daemon_rss_after_500keys_mb",
    "daemon_anon_after_500keys_mb",
    "daemon_rss_hidden_5s_mb",
    "daemon_anon_hidden_5s_mb",
    "idle_wakeups_per_sec_hidden",
    "wayland_rss_start_mb",
    "wayland_idle_wakeups_per_sec",
]
for k in order:
    vals = data.get(k)
    if not vals:
        continue
    med = statistics.median(vals)
    worst = max(vals)
    all_s = ", ".join(f"{v:.2f}" for v in vals)
    print(f"| {k} | {med:.2f} | {worst:.2f} | {all_s} |")
print("==============================================================")
PY
