#!/usr/bin/env python3
"""Put a camera clip, an iPhone screen recording and the app's flight log on one clock.

    python3 -I tools/align/align.py --log flight-....csv --screen RPReplay_....mov --camera A002_....mp4
    python3 -I tools/align/align.py --log flight-....csv --screen RPReplay_....mov          # log <-> screen only
    python3 -I tools/align/align.py --screen RPReplay_....mov --camera A002_....mp4         # screen <-> camera only

How (the method used by hand for Test 03 on 1 Dec 2026, now repeatable):
1. Screen recording -> log. The app shows the commanded focus ("focus 0.812") at the top of the screen, and the
   log's `commanded` column holds the same number. The script finds that readout on screen by itself (tesseract
   word boxes), reads it several times a second, and slides the screen series along the log until they agree.
   Only moments when focus is changing pin the offset down; the report says how many there were.
2. Camera clip -> screen recording. Both record sound. The script cross-correlates their loudness envelopes.
Times are seconds from each file's first video frame (what an editor shows). Log times are the log's t_s, the
phone camera's frame clock, so "camera time = log time - X" pairs each camera frame with the phone reading of the
same moment. Needs ffmpeg/ffprobe, tesseract and numpy.
"""
import argparse, csv, json, math, os, re, shutil, subprocess, sys, tempfile

NUMBER = re.compile(r"([01])[.,](\d{3})")


def need(tool):
    if shutil.which(tool) is None:
        sys.exit(f"align: '{tool}' not found; install it first")


def video_start(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=start_time",
                          "-of", "csv=p=0", path], capture_output=True, text=True).stdout.strip()
    try:
        return float(out)
    except ValueError:
        return 0.0


def audio_start(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "a:0", "-show_entries", "stream=start_time",
                          "-of", "csv=p=0", path], capture_output=True, text=True).stdout.strip()
    try:
        return float(out)
    except ValueError:
        return None


# ---------- 1. screen recording -> log ----------

def frame_at(path, t, out):
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-ss", f"{t:.3f}", "-i", path, "-frames:v", "1", out], check=True)


def tesseract_words(png, psm="11"):
    tsv = subprocess.run(["tesseract", png, "-", "--psm", psm, "tsv"], capture_output=True, text=True).stdout
    words = []
    for line in tsv.splitlines()[1:]:
        c = line.split("\t")
        if len(c) >= 12 and c[11].strip():
            words.append((c[11].strip(), int(c[6]), int(c[7]), int(c[8]), int(c[9]), int(c[4]), int(c[2])))
    return words   # text, left, top, width, height, line, block


def find_readout(screen, duration, tmp):
    """Box (x, y, w, h) around the 'focus 0.xxx' readout, found by OCR on frames spread over the recording.

    The readout moves sideways when the text beside it changes length, and OCR often catches the word "focus"
    but not the number, so every sighting of the word counts: the box spans all of them, with room for the
    number to the right."""
    boxes = []
    for k in range(12):
        png = os.path.join(tmp, "probe.png")
        frame_at(screen, duration * (k + 0.5) / 12, png)
        for text, x, y, w, h, line, block in tesseract_words(png):
            if text.lower().startswith("focus"):
                boxes.append((x, y, x + w, y + h))
    if not boxes:
        return None
    hgt = max(b[3] - b[1] for b in boxes)
    wid = max(b[2] - b[0] for b in boxes)
    x0, y0 = min(b[0] for b in boxes) - hgt // 2, min(b[1] for b in boxes) - hgt // 2
    x1, y1 = max(b[2] for b in boxes) + int(1.6 * wid), max(b[3] for b in boxes) + hgt // 2
    return max(0, x0), max(0, y0), x1 - max(0, x0), y1 - max(0, y0)


def read_screen(screen, box, fps, tmp):
    """[(t, value)]: the readout OCR'd `fps` times a second, t from the first video frame."""
    x, y, w, h = box
    x, y = max(0, x), max(0, y)
    pattern = os.path.join(tmp, "r%06d.png")
    proc = subprocess.run(["ffmpeg", "-v", "info", "-y", "-i", screen, "-vf",
                           f"fps={fps},crop={w}:{h}:{x}:{y},scale=iw*3:ih*3,format=gray,showinfo",
                           "-start_number", "0", pattern], capture_output=True, text=True)
    times = [float(m.group(1)) for m in re.finditer(r"pts_time:\s*([-\d.]+)", proc.stderr)]
    t0 = video_start(screen)
    series = []
    for i, t in enumerate(times):
        png = pattern % i
        if not os.path.exists(png):
            continue
        text = subprocess.run(["tesseract", png, "-", "--psm", "7"], capture_output=True, text=True).stdout
        m = NUMBER.search(text.replace(" ", ""))
        if m:
            v = float(f"{m.group(1)}.{m.group(2)}")
            if 0 <= v <= 1:
                series.append((t - t0, v))
        os.remove(png)
    return series


def log_commands(path):
    """[(issue time on the log clock, commanded)]: the value appears on screen when the app issues it, which is
    the frame time plus detection and hand-off."""
    with open(path, newline="", encoding="utf-8") as f:
        body = [l for l in f.read().splitlines() if not l.startswith("#")]
    out = []
    for r in csv.DictReader(body):
        if r.get("kind") != "reading" or not r.get("commanded"):
            continue
        try:
            t = float(r["t_s"]) + (float(r["detect_ms"] or 0) + float(r["handoff_ms"] or 0)) / 1000
            out.append((t, float(r["commanded"])))
        except (TypeError, ValueError):
            continue
    out.sort()
    return out


def match_log(series, log, lo=-30.0, hi=30.0):
    """Offset so that log time = screen time + offset. Scores how many readout values equal the log's value at the
    shifted time (to the 3 decimals shown), using only moments when focus was changing."""
    import bisect
    lt = [t for t, _ in log]
    lv = [v for _, v in log]

    def value(t):
        i = bisect.bisect_right(lt, t) - 1
        return lv[i] if i >= 0 else None

    moving = [(t, v) for (t, v), (_, prev) in zip(series[1:], series) if abs(v - prev) >= 0.0015]
    if len(moving) < 5:
        return None

    def score(off):
        hits, diffs = 0, []
        for t, v in moving:
            w = value(t + off)
            if w is None:
                continue
            diffs.append(abs(w - v))
            hits += abs(w - v) <= 0.0006
        return hits, (sorted(diffs)[len(diffs) // 2] if diffs else 1.0)

    coarse = [lo + 0.05 * i for i in range(int((hi - lo) / 0.05) + 1)]
    def rank(o):
        hits, med = score(o)
        return hits, -med

    best = max(coarse, key=rank)
    fine = [best - 0.25 + 0.01 * i for i in range(51)]
    scored = [(o, score(o)) for o in fine]
    top = max(s[0] for _, s in scored)
    plateau = [o for o, s in scored if s[0] >= top - max(1, int(0.03 * top))]
    off = (min(plateau) + max(plateau)) / 2
    second = max((score(o)[0] for o in coarse if abs(o - off) > 1.0), default=0)
    hits, med = score(off)
    return {"offset": round(off, 3), "matched": hits, "changes": len(moving), "median_diff": med,
            "plateau_s": round(max(plateau) - min(plateau), 3), "runner_up_matched": second}


# ---------- 2. camera clip -> screen recording ----------

def envelope(path, rate=8000, hop=80):
    """Loudness envelope at rate/hop per second (100/s), log-compressed and with slow changes removed; t = 0 is
    the file's first video frame."""
    import numpy as np
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", path, "-vn", "-ac", "1", "-ar", str(rate), "-f", "s16le", "-"],
                         capture_output=True, check=True).stdout
    x = np.frombuffer(raw, dtype=np.int16).astype(np.float64)
    n = len(x) // hop
    if n < 200:
        return None, 0.0
    e = np.log(1e-3 + np.sqrt((x[:n * hop].reshape(n, hop) ** 2).mean(axis=1)))
    k = 100
    smooth = np.convolve(e, np.ones(k) / k, mode="same")
    e = e - smooth
    e = (e - e.mean()) / (e.std() + 1e-12)
    a0 = audio_start(path)
    shift = (a0 - video_start(path)) if a0 is not None else 0.0
    return e, shift


def match_audio(screen, camera, max_lag=60.0):
    """Offset so that camera time = screen time + offset, from the sound both recorded."""
    import numpy as np
    a, sa = envelope(screen)
    b, sb = envelope(camera)
    if a is None or b is None:
        return None
    n = 1
    while n < len(a) + len(b):
        n *= 2
    c = np.fft.irfft(np.conj(np.fft.rfft(a, n)) * np.fft.rfft(b, n), n)   # c[k] = sum a[i] b[i + k]
    lags = np.concatenate([np.arange(0, len(b)), np.arange(-len(a) + 1, 0)])
    vals = np.concatenate([c[:len(b)], c[n - len(a) + 1:]])
    keep = np.abs(lags) <= int(max_lag * 100)
    lags, vals = lags[keep], vals[keep]
    i = int(np.argmax(vals))
    k = lags[i]
    frac = 0.0
    if 0 < i < len(vals) - 1:
        y0, y1, y2 = vals[i - 1], vals[i], vals[i + 1]
        den = y0 - 2 * y1 + y2
        frac = 0.5 * (y0 - y2) / den if den else 0.0
    ov = min(len(a), len(b) - k) - max(0, -k)
    corr = float(vals[i] / max(ov, 1))
    far = np.abs(lags - k) > 100
    runner = float(vals[far].max() / max(ov, 1)) if far.any() else 0.0
    # b[i + k] ~ a[i]: an event at screen sample i is at camera sample i + k.
    offset = (k + frac) / 100.0 + sb - sa
    return {"offset": round(offset, 3), "correlation": round(corr, 3), "runner_up": round(runner, 3)}


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--log"), ap.add_argument("--screen"), ap.add_argument("--camera")
    ap.add_argument("--box", help="readout box on the screen recording as x,y,w,h (found automatically if omitted)")
    ap.add_argument("--fps", type=float, default=8, help="readout samples per second (default 8)")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    if not a.screen or not (a.log or a.camera):
        ap.error("give --screen and at least one of --log / --camera")
    need("ffmpeg"), need("ffprobe")
    result = {}
    if a.log:
        need("tesseract")
        tmp = tempfile.mkdtemp(prefix="align-")
        try:
            dur = float(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0",
                                        a.screen], capture_output=True, text=True).stdout.strip() or 0)
            box = tuple(int(v) for v in a.box.split(",")) if a.box else find_readout(a.screen, dur, tmp)
            if not box:
                sys.exit("align: could not find the 'focus 0.xxx' readout on the screen recording; pass --box x,y,w,h")
            series = read_screen(a.screen, box, a.fps, tmp)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
        m = match_log(series, log_commands(a.log))
        result["screen_to_log"] = dict(m or {}, box=box, readouts=len(series))
    if a.camera:
        result["camera_to_screen"] = match_audio(a.screen, a.camera)
    s2l, c2s = result.get("screen_to_log"), result.get("camera_to_screen")
    if s2l and "offset" in s2l and c2s:
        result["camera_minus_log"] = round(c2s["offset"] - s2l["offset"], 3)
    if a.json:
        print(json.dumps(result, indent=2))
        return 0
    if s2l is not None:
        if "offset" not in s2l:
            print(f"screen -> log: not enough focus changes on screen to line up ({s2l.get('readouts', 0)} readouts)")
        else:
            ok = s2l["matched"] >= 0.6 * s2l["changes"] and s2l["runner_up_matched"] < 0.5 * s2l["matched"]
            print(f"screen -> log:    log time = screen time {s2l['offset']:+.2f} s   ({s2l['matched']} of {s2l['changes']} "
                  f"focus changes match, median difference {s2l['median_diff']:.4f}, next best offset matches "
                  f"{s2l['runner_up_matched']}, plateau {s2l['plateau_s']:.2f} s){'' if ok else '   WEAK: check by eye'}")
    if a.camera:
        if not c2s:
            print("camera -> screen: no usable sound")
        else:
            ok = c2s["correlation"] >= 0.3 and c2s["runner_up"] < 0.7 * c2s["correlation"]
            print(f"camera -> screen: camera time = screen time {c2s['offset']:+.2f} s   (correlation {c2s['correlation']:.2f}, "
                  f"next best {c2s['runner_up']:.2f}){'' if ok else '   WEAK: check by eye'}")
    if "camera_minus_log" in result:
        x = result["camera_minus_log"]
        print(f"=> camera time = log time {x:+.2f} s   (log time = camera time {-x:+.2f} s)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
