"""Stands in for Audacity 3 with mod-script-pipe, as observed on the real 3.7.9. Test tooling only.

Two FIFOs, or on Windows two named pipes, one command per line, the answer ends with "BatchCommand finished: OK" and an empty line. While the file given by
--window exists it behaves like Audacity with an open window: it takes commands and answers none.
"""
import argparse, json, os, re, struct, sys, time, wave

a = argparse.ArgumentParser()
a.add_argument("--base", default="/tmp/audacity_script_pipe", help="not used on Windows, where the pipes have fixed names")
a.add_argument("--room", help="24-bit WAV file this Audacity 'hears', from the moment it starts")
a.add_argument("--window", default="")
a.add_argument("--dead-after", type=float, default=0, help="the first recording stops growing after this many seconds")
args = a.parse_args()

born, clips, recording, prefs, selection, died = time.monotonic(), [], None, {}, None, False
rate, width, channels, sound = 44100, 3, 2, b""
if args.room:
    with wave.open(args.room) as w:
        rate, width, channels, sound = w.getframerate(), w.getsampwidth(), w.getnchannels(), w.readframes(w.getnframes())


def refresh():
    global recording, died
    if recording is None:
        return
    length = time.monotonic() - recording["began"]
    if args.dead_after and not died and length > args.dead_after:
        length, died, recording["clip"]["end"], recording = args.dead_after, True, recording["clip"]["start"] + args.dead_after, None
        return
    recording["clip"]["end"] = recording["clip"]["start"] + length


def heard(clip, start, end):
    frame, first = width * channels, int((clip["began"] - born + start - clip["start"]) * rate)
    data = sound[first * frame:first * frame + int((end - start) * rate) * frame]
    return data + b"\0" * (int((end - start) * rate) * frame - len(data))


def write_aiff(path, data, bits):
    """Like the real one on a Mac, which writes AIFF even when the name ends in .wav, and then with 16 bits."""
    n = len(data) // width
    out = bytearray(n * bits // 8)
    for i in range(min(width, bits // 8)):
        out[i::bits // 8] = data[width - 1 - i::width]
    e = rate.bit_length() - 1
    comm = struct.pack(">hIhHQ", channels, n // channels, bits, 16383 + e, rate << (63 - e))
    with open(path, "wb") as f:
        f.write(b"FORM" + struct.pack(">I", 4 + 8 + len(comm) + 16 + len(out)) + b"AIFFCOMM" + struct.pack(">I", len(comm)) + comm)
        f.write(b"SSND" + struct.pack(">III", len(out) + 8, 0, 0) + out)


def run(line):
    """Returns (text, ok)."""
    global recording, selection
    name, _, rest = line.partition(":")
    p = {k: v.strip('"') for k, v in re.findall(r'(\w+)=("[^"]*"|\S+)', rest)}
    refresh()
    if name.startswith("dencam-"):
        return f"Your batch command of {name} was not recognized.", False
    if name not in ("SelectNone", "Record1stChoice"):
        recording = None  # the real one ends a recording on nearly every command, even a question
    if name == "GetInfo" and p.get("Type") == "Clips":
        return "[ \n" + ",\n".join(json.dumps({k: c[k] for k in ("track", "start", "end", "name")}) for c in clips) + " ]", True
    if name == "GetInfo" and p.get("Type") == "Tracks":
        return json.dumps([{"name": "Audio 1", "kind": "wave", "channels": channels}] if clips else []), True
    if name == "SelectNone":
        selection = None
        return "", True
    if name == "Record1stChoice":
        if recording is None:
            c = {"track": 0, "start": clips[-1]["end"] if clips else 0.0, "name": f"Audio 1.{len(clips) + 1}", "began": time.monotonic()}
            c["end"] = c["start"]
            clips.append(c)
            recording = {"clip": c, "began": c["began"]}
            time.sleep(0.2)
        return "", True
    if name == "Stop":
        recording = None
        return "", True
    if name == "GetPreference":
        return prefs.get(p["Name"], ""), p["Name"] in prefs
    if name == "SetPreference":
        prefs[p["Name"]] = p["Value"]
        return "", True
    if name == "Select":
        selection = (float(p["Start"]), float(p["End"]))
        return "", True
    if name == "Export2":
        c = next((c for c in clips if selection and c["start"] - 0.01 <= selection[0] < c["end"]), None)
        data = b"" if recording or c is None else heard(c, *selection)
        if sys.platform == "darwin":
            write_aiff(p["Filename"], data, 24 if p["Filename"].endswith(".aiff") and prefs.get("/FileFormats/ExportFormat_SF1_Type/AIFF_20000") == "3" else 16)
            return "Exported to AIFF format: " + p["Filename"], True
        with wave.open(p["Filename"], "wb") as w:
            w.setparams((channels, width, rate, 0, "NONE", ""))
            w.writeframes(data)
        return "Exported to WAV format: " + p["Filename"], True
    return "", False


def answer(line):
    while args.window and os.path.exists(args.window):
        time.sleep(0.05)
    text, ok = run(line)
    return f"\n{text}\nBatchCommand finished: {'OK' if ok else 'Failed!'}\n\n"


def serve_windows():
    import _winapi as win
    while True:
        # One instance each, like the real one: duplex, blocking, 1024 bytes.
        to, back = (win.CreateNamedPipe("\\\\.\\pipe\\" + n, win.PIPE_ACCESS_DUPLEX, win.PIPE_WAIT, 1, 1024, 1024, 0, 0) for n in ("ToSrvPipe", "FromSrvPipe"))
        print("ready", flush=True)
        try:
            for p in (to, back):
                try:
                    win.ConnectNamedPipe(p, False)
                except OSError as e:
                    if e.winerror != win.ERROR_PIPE_CONNECTED:
                        raise
            rest = b""
            while True:
                rest += win.ReadFile(to, 1024)[0]
                while b"\n" in rest:
                    line, rest = rest.split(b"\n", 1)
                    win.WriteFile(back, answer(line.decode().rstrip("\r")).encode())
        except OSError:
            pass
        for p in (to, back):
            win.CloseHandle(p)


if os.name == "nt":
    serve_windows()
to, back = f"{args.base}.to.{os.getuid()}", f"{args.base}.from.{os.getuid()}"
for f in (to, back):
    if os.path.exists(f):
        os.unlink(f)
    os.mkfifo(f, 0o600)
print("ready", flush=True)
while True:
    with open(to) as r, open(back, "w") as w:
        try:
            for line in r:
                w.write(answer(line.rstrip("\n")))
                w.flush()
        except BrokenPipeError:
            pass
