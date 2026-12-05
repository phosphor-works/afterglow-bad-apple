#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Phosphor Works Team
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Bad Apple for Afterglow: plays the frames in braille, in place, on the audio clock.
#
# Usage: player.py --video FILE [--cache DIR] [--frame-size WxH] [--mpv PROGRAM] [--ffmpeg PROGRAM]
#                  [--signals all|cuts|none] [--volume V] [--start S] [--length S] [--flip-at S]
#        player.py --video FILE --bench COLSxROWS   (the encode cost of one frame at that size)
#        player.py --video FILE --frames-path       (prints the frames file of the video as JSON)
#
# The frames file holds 1-bit bitmaps at one base size (convert.py). The player
# makes it from the video on the first run, in the cache directory, with a name
# from the video's path, size and time and the frame size. Each frame is
# scaled to the pane (area average, then a majority threshold) and encoded as
# braille cells (2x4 dots) at play time, with numpy and a lookup table. The
# picture keeps 4:3 and sits in the middle with black bars. On SIGWINCH the
# player reads the new size, clears the screen and goes on at that size.
#
# mpv plays the audio (--no-video). The player asks mpv for time-pos four times
# a second and runs on the monotonic clock in between. It shows the frame of the
# audio time and drops the frames that it is late for. Each frame goes out in
# one write: synchronized output (mode 2026), cursor home, the rows, no scroll.
#
# Signals (one control-socket connection for the whole run, one JSON line each):
#   channel 0 = frame number, each frame (--signals all)
#   channel 1 = 1 at each scene cut (all and cuts)
#   channel 2 = the flip (--flip-at S): 0 at the start, 1 at the first scene cut
#               at or after second S (all and cuts)
#   channel 3 = 1 while the player draws: set with the first frame, 0 at the end
#               (every mode, none too). The packs act only while it is 1, so they
#               never show what the pane held before the video.
# At the end it prints the stats and writes them to last-run.json.
#
# The script of the package reads the frames file itself when it plays the
# video on the GPU (a render graph). --frames-path gives it the name of the
# file: {"path": ..., "exists": ...}. The player still makes the file on its
# first run, so the script waits for it to exist.
import argparse, fcntl, glob, json, os, signal, socket, struct, subprocess
import sys, termios, threading, time, zlib
import numpy as np

import hashlib

HERE = os.path.dirname(os.path.abspath(__file__))

# UTF-8 of U+2800 + i, three bytes each. U+2800 (no dot) draws nothing, and it
# keeps every cell three bytes wide.
LUT = np.array([list(chr(0x2800 + i).encode()) for i in range(256)], dtype=np.uint8)
# Bit of dot (row y, column x) in a braille cell.
DOT_BITS = [(0, 0, 0x01), (1, 0, 0x02), (2, 0, 0x04), (0, 1, 0x08),
            (1, 1, 0x10), (2, 1, 0x20), (3, 0, 0x40), (3, 1, 0x80)]


def term_size():
    try:
        r, c, xp, yp = struct.unpack("HHHH", fcntl.ioctl(sys.stdout.fileno(), termios.TIOCGWINSZ, b"\0" * 8))
        if c and r:
            return c, r, xp, yp
    except OSError:
        pass
    return 80, 24, 0, 0


def frames_path(a):
    st = os.stat(a.video)
    key = f"{os.path.realpath(a.video)}|{st.st_size}|{st.st_mtime_ns}|{a.frame_size}".encode()
    return os.path.join(a.cache, f"frames-{hashlib.sha256(key).hexdigest()[:16]}.bin")


def load_frames(a):
    path = frames_path(a)
    if not os.path.exists(path):
        os.makedirs(a.cache, exist_ok=True)
        w, h = (int(v) for v in a.frame_size.lower().split("x"))
        print(f"Converting {a.video} to frames (once, takes a minute)...", flush=True)
        subprocess.run([sys.executable, os.path.join(HERE, "convert.py"), "--video", a.video, "--out", path,
                        "--width", str(w), "--height", str(h), "--ffmpeg", a.ffmpeg], check=True)
    with open(path, "rb") as f:
        header = json.loads(f.readline())
        data = f.read()
    blobs, at = [], 0
    for _ in range(header["frames"]):
        (n,) = struct.unpack_from("<I", data, at)
        blobs.append(data[at + 4:at + 4 + n])
        at += 4 + n
    return header, blobs


class Renderer:
    """Scales a base bitmap to cols x rows cells and encodes it as braille."""

    def __init__(self, base_w, base_h, cols, rows, aspect):
        self.bw, self.bh, self.cols, self.rows = base_w, base_h, cols, rows
        gw, gh = cols * 2, rows * 4
        # aspect = the width of one dot over its height. 4:3 on the screen.
        ph = gh
        pw = int(round(ph * 4 / 3 / aspect))
        if pw > gw:
            pw = gw
            ph = int(round(pw * aspect * 3 / 4))
        pw, ph = max(pw, 1), max(ph, 1)
        self.ox, self.oy, self.pw, self.ph = (gw - pw) // 2, (gh - ph) // 2, pw, ph
        ys = (np.arange(ph + 1) * base_h) // ph
        xs = (np.arange(pw + 1) * base_w) // pw
        self.y0 = np.minimum(ys[:-1], base_h - 1)
        self.x0 = np.minimum(xs[:-1], base_w - 1)
        cy = np.maximum(np.diff(ys), 1)
        cx = np.maximum(np.diff(xs), 1)
        self.area = (cy[:, None] * cx[None, :]).astype(np.uint32)  # source dots of each output dot
        self.grid = np.zeros((gh, gw), dtype=np.uint8)
        self.buf = np.empty((rows, cols * 3 + 2), dtype=np.uint8)
        self.buf[:, -2] = 13
        self.buf[:, -1] = 10

    def encode(self, blob):
        img = np.unpackbits(np.frombuffer(zlib.decompress(blob), dtype=np.uint8),
                            count=self.bw * self.bh).reshape(self.bh, self.bw)
        a = np.add.reduceat(img, self.y0, axis=0, dtype=np.uint32)
        a = np.add.reduceat(a, self.x0, axis=1)
        self.grid[self.oy:self.oy + self.ph, self.ox:self.ox + self.pw] = (a * 2 >= self.area)
        g = self.grid.reshape(self.rows, 4, self.cols, 2)
        codes = np.zeros((self.rows, self.cols), dtype=np.uint8)
        for y, x, bit in DOT_BITS:
            codes |= g[:, y, :, x] * np.uint8(bit)
        self.buf[:, :-2] = LUT[codes].reshape(self.rows, self.cols * 3)
        return b"\x1b[?2026h\x1b[H" + self.buf.tobytes()[:-2] + b"\x1b[?2026l"


def bench(a):
    cols, rows = (int(v) for v in a.bench.lower().split("x"))
    header, blobs = load_frames(a)
    r = Renderer(header["width"], header["height"], cols, rows, 1.0)
    for i in range(30):
        r.encode(blobs[2000 + i])
    n, t = 300, time.perf_counter()
    for i in range(n):
        r.encode(blobs[1500 + i])
    ms = (time.perf_counter() - t) / n * 1000
    print(f"{cols}x{rows} cells: {ms:.2f} ms per frame (decompress, scale, braille encode), "
          f"{len(r.encode(blobs[1500])) // 1024} KiB per frame")


class Signals:
    """One connection to the Afterglow control socket. Calls are not awaited:
    a thread reads the replies so that they never pile up."""

    def __init__(self):
        self.sock = None
        self.sent = 0
        self.errors = 0
        self.last_error = None
        self.cost = 0.0
        path = os.environ.get("AFTERGLOW_SOCKET")
        pane = os.environ.get("BAD_APPLE_PANE") or os.environ.get("AFTERGLOW_PANE_ID")
        if os.environ.get("BAD_APPLE_SOCKET"):
            path = os.environ["BAD_APPLE_SOCKET"]
        elif os.environ.get("AFTERGLOW_SESSION") or (path and "aglow-mux" in path):
            # In a mux session, AFTERGLOW_SOCKET is the daemon. Signals go to the
            # window's socket, with the window's pane ID (BAD_APPLE_PANE, from the script).
            run = os.environ.get("XDG_RUNTIME_DIR", "")
            disp = os.path.basename(os.environ.get("WAYLAND_DISPLAY", "wayland-0"))
            path = os.path.join(run, f"afterglow-{disp}.sock")
            if not os.path.exists(path):
                found = sorted(glob.glob(os.path.join(run, "afterglow-wayland-*.sock")))
                path = found[0] if found else None
        if not path or not pane:
            return
        try:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.connect(path)
        except OSError as e:
            self.last_error = str(e)
            return
        self.sock, self.pane, self.id = s, int(pane), 0
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        buf = b""
        while True:
            try:
                data = self.sock.recv(65536)
            except OSError:
                return
            if not data:
                return
            buf += data
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                try:
                    msg = json.loads(line)
                except ValueError:
                    continue
                if msg.get("type") == "error":
                    self.errors += 1
                    self.last_error = msg.get("message")

    def set(self, channel, value):
        if not self.sock:
            return
        t = time.perf_counter()
        self.id += 1
        line = json.dumps({"type": "call", "id": self.id, "target": "control", "fn": "signal",
                           "args": [self.pane, channel, value]}) + "\n"
        try:
            self.sock.sendall(line.encode())
            self.sent += 1
        except OSError as e:
            self.last_error = str(e)
            self.sock = None
        self.cost += time.perf_counter() - t


class AudioClock:
    """mpv with an IPC socket. now() is the audio time in seconds, or None
    before playback starts."""

    def __init__(self, video, mpv, volume, start):
        self.path = os.path.join(os.environ.get("XDG_RUNTIME_DIR", "/tmp"), f"bad-apple-mpv-{os.getpid()}.sock")
        self.proc = subprocess.Popen(
            [mpv, "--no-video", "--no-terminal", "--really-quiet", f"--volume={volume}",
             f"--start={start}", f"--input-ipc-server={self.path}", video],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.sock = None
        self.pos = None
        self.at = None
        self.samples = []
        self.lock = threading.Lock()
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            try:
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                s.connect(self.path)
                self.sock = s
                break
            except OSError:
                time.sleep(0.02)
        if not self.sock:
            raise SystemExit("mpv did not start")
        threading.Thread(target=self._read, daemon=True).start()
        self.ask()

    def _read(self):
        buf = b""
        while True:
            try:
                data = self.sock.recv(65536)
            except OSError:
                return
            if not data:
                return
            buf += data
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                try:
                    msg = json.loads(line)
                except ValueError:
                    continue
                if msg.get("request_id") == 1 and isinstance(msg.get("data"), (int, float)):
                    now = time.monotonic()
                    with self.lock:
                        self.pos, self.at = float(msg["data"]), now
                        self.samples.append((now, self.pos))

    def ask(self):
        try:
            self.sock.sendall(b'{"command":["get_property","time-pos"],"request_id":1}\n')
        except OSError:
            pass

    def now(self):
        with self.lock:
            if self.pos is None:
                return None
            return self.pos + (time.monotonic() - self.at)

    def running(self):
        return self.proc.poll() is None

    def stop(self):
        if self.running():
            self.proc.terminate()
            try:
                self.proc.wait(2)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        try:
            os.unlink(self.path)
        except OSError:
            pass


def main():
    cache = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "afterglow-bad-apple")
    ap = argparse.ArgumentParser()
    ap.add_argument("--video", required=True, help="the video file")
    ap.add_argument("--cache", default=cache, help="where the frames file and last-run.json go")
    ap.add_argument("--frame-size", default="480x360", metavar="WxH", help="the dots of the frames file")
    ap.add_argument("--mpv", default="mpv")
    ap.add_argument("--ffmpeg", default="ffmpeg")
    ap.add_argument("--signals", choices=["all", "cuts", "none"], default="all")
    ap.add_argument("--volume", type=int, default=100)
    ap.add_argument("--start", type=float, default=0.0, help="start at this second")
    ap.add_argument("--length", type=float, default=0.0, help="stop after this many seconds")
    ap.add_argument("--flip-at", type=float, default=None, metavar="S",
                    help="set signal 2 to 1 at the first scene cut at or after this second")
    ap.add_argument("--bench", metavar="COLSxROWS")
    ap.add_argument("--frames-path", action="store_true", help="print the frames file of the video as JSON, then stop")
    a = ap.parse_args()
    a.video = os.path.expanduser(a.video)
    a.cache = os.path.expanduser(a.cache)
    if not os.path.isfile(a.video):
        sys.exit(f"bad-apple: no video at {a.video}. Set the video option (Scripts.config.bad-apple.video).")
    if a.bench:
        return bench(a)
    if a.frames_path:
        path = frames_path(a)
        print(json.dumps({"path": path, "exists": os.path.isfile(path)}))
        return

    # Blank the screen first: loading the frames and starting mpv take a moment.
    out = sys.stdout.buffer
    out.write(b"\x1b[?1049h\x1b[?25l\x1b[2J")
    out.flush()

    header, blobs = load_frames(a)
    fps, total, cuts = header["fps"], header["frames"], set(header["cuts"])
    bw, bh = header["width"], header["height"]

    def make_renderer():
        c, r, xp, yp = term_size()
        # The width of one dot over its height, from the cell size in pixels.
        aspect = ((xp / c) / 2) / ((yp / r) / 4) if xp and yp else 1.0
        return Renderer(bw, bh, c, r, aspect)

    rend = make_renderer()
    sizes = [(rend.cols, rend.rows)]
    resized = {"flag": False}
    stop = {"now": False}
    signal.signal(signal.SIGWINCH, lambda *_: resized.update(flag=True))
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, lambda *_: stop.update(now=True))

    sig = Signals()
    flip_frame = None
    if a.flip_at is not None:
        later = [c for c in sorted(cuts) if c >= a.flip_at * fps]
        flip_frame = later[0] if later else None
        if a.signals != "none":
            sig.set(2, 0)
    clock = AudioClock(a.video, a.mpv, a.volume, a.start)
    end_at = a.start + a.length if a.length > 0 else None
    first, shown, drops, end_pos = None, -1, 0, None
    lags, seen_samples, next_ask = [], 0, 0.0
    encode_s, encodes = 0.0, 0
    try:
        while not stop["now"]:
            mono = time.monotonic()
            if mono >= next_ask:
                clock.ask()
                next_ask = mono + 0.25
            t = clock.now()
            if t is None:
                if not clock.running():
                    break
                time.sleep(0.005)
                continue
            # The lag at each fresh answer of mpv: the shown frame against the
            # audio, in frames (0..1 is in step). The first second is left out.
            with clock.lock:
                fresh = clock.samples[seen_samples:]
                seen_samples = len(clock.samples)
            for _, pos in fresh:
                if shown >= 0 and first is not None and pos * fps - first >= fps:
                    lags.append(pos * fps - shown)
            if end_at is not None and t >= end_at:
                break
            target = int(t * fps)
            if target >= total or not clock.running():
                break
            redraw = False
            if resized["flag"]:
                resized["flag"] = False
                rend = make_renderer()
                sizes.append((rend.cols, rend.rows))
                out.write(b"\x1b[2J")
                redraw = True
            if target > shown or (redraw and shown >= 0):
                if first is None:
                    first = target
                if shown >= 0 and target > shown + 1:
                    drops += target - shown - 1
                e0 = time.perf_counter()
                frame = rend.encode(blobs[max(target, shown)])
                encode_s += time.perf_counter() - e0
                encodes += 1
                out.write(frame)
                out.flush()
                if shown < 0:
                    sig.set(3, 1)
                if a.signals != "none" and target > shown:
                    if a.signals == "all":
                        sig.set(0, target)
                    # The cuts since the last frame. The first frame reports none:
                    # the cuts before the start point are not news.
                    if shown >= 0 and any(f in cuts for f in range(shown + 1, target + 1)):
                        sig.set(1, 1)
                    if flip_frame is not None and shown < flip_frame <= target:
                        sig.set(2, 1)
                shown = max(target, shown)
            wait = (shown + 1) / fps - t
            if wait > 0:
                time.sleep(min(wait, 0.25))
        end_pos = clock.now()
    finally:
        sig.set(3, 0)
        clock.stop()
        out.write(b"\x1b[?25h\x1b[?1049l")
        out.flush()

    stats = {
        "sizes": [f"{c}x{r}" for c, r in sizes], "frames": total, "first": first,
        "last": shown, "dropped": drops, "cuts": len(cuts),
        "audio_end_s": round(end_pos, 3) if end_pos is not None else None,
        "lag_samples": len(lags),
        "lag_min_frames": round(min(lags), 2) if lags else None,
        "lag_max_frames": round(max(lags), 2) if lags else None,
        "lag_end_frames": round(lags[-1], 2) if lags else None,
        "encode_ms_avg": round(encode_s / encodes * 1000, 2) if encodes else None,
        "signals_sent": sig.sent,
        "signal_errors": sig.errors,
        "signal_last_error": sig.last_error,
        "signal_cost_ms_total": round(sig.cost * 1000, 1),
        "flip_frame": flip_frame,
        "flip_s": round(flip_frame / fps, 3) if flip_frame is not None else None,
        "stopped_early": stop["now"],
    }
    with open(os.path.join(a.cache, "last-run.json"), "w") as f:
        json.dump(stats, f, indent=2)
    shown_n = (shown - first + 1 - drops) if first is not None else 0
    print(f"Bad Apple: {shown_n} frames shown ({first}..{shown}), {drops} dropped. "
          f"Lag {stats['lag_min_frames']}..{stats['lag_max_frames']} frames. "
          f"Signals {stats['signals_sent']} ({stats['signal_errors']} errors).")


if __name__ == "__main__":
    main()
