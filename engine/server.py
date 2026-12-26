"""Earshot speech engine: a resident Kokoro (MLX) process driven over stdio.

Protocol (one JSON object per line on stdin):
  {"op": "synth", "id": 7, "text": "...", "voice": "af_heart", "speed": 1.0, "stretch": 2.0, "also": [3.0, 1.5]}
      also = extra speeds made from the same voice pass (for instant speed switches)
      a stretch can also be [from, to]: glides from one speed to the other, then stays (GLIDE)
      speed = Kokoro's own pace; stretch = WSOLA time-compression on top. Measured with
      Whisper, natural pace + WSOLA is far clearer at 2-3x than asking Kokoro to rush.
  {"op": "cancel_before", "id": 7}   drop queued requests with a smaller id
  {"op": "warm", "voice": "af_heart"}   a reading is about to start: page the voice in now
  {"op": "voices"}   Kokoro ids, then "phonon:<Name>" if the Phonon runtime (ptts) is installed
  {"op": "ping"}

Every reply on stdout is a JSON header line, optionally followed by exactly
`bytes` bytes of mono float32 little-endian PCM at `sr` Hz:
  {"type": "audio", "id": 7, "sr": 24000, "bytes": 123456, "words": [[0, 5, 0.11, 0.24], ...]}
      words = [UTF-16 offset, UTF-16 length, start s, end s] of each spoken word
      parts = one entry per speed, {"stretch", "bytes", "words"}; the body is their audio in order
  {"type": "error", "id": 7, "message": "..."}
  {"type": "voices", "voices": ["af_heart", ...]}
  {"type": "ready"} / {"type": "pong"}

Libraries print to stdout, so the protocol uses a private dup of fd 1 and
everything else (print, warnings, logging) goes to stderr.
"""

import json
import os
import sys
import threading
import traceback
from collections import deque

# Phonon's helper threads: its default is one per core, and on a loaded Mac each
# sentence then waits for the slowest of them. Measured at load 85: 1.5 s for a
# short phrase with 4 threads, 3 s with one per core.
os.environ.setdefault("RAYON_NUM_THREADS", "4")

PROTO = os.fdopen(os.dup(1), "wb", buffering=0)
os.dup2(2, 1)
sys.stdout = sys.stderr

MODEL_ID = os.environ.get("EARSHOT_MODEL", "prince-canuma/Kokoro-82M")
SAMPLE_RATE = 24000
write_lock = threading.Lock()


def send(header, payload=b""):
    with write_lock:
        PROTO.write(json.dumps(header).encode() + b"\n")
        if payload:
            PROTO.write(payload)


GLIDE = 0.5  # how much the speed changes per second of listening (Pace.glidePerSecond in the app)


def time_stretch(audio, start, end):
    """WSOLA time-scale modification: faster speech, same pitch, no phasiness.
    Begins at speed `start` and glides to `end`."""
    if audio.size == 0 or max(abs(start - 1.0), abs(end - 1.0)) < 0.01:
        return audio
    from audiotsm import wsola
    from audiotsm.io.array import ArrayReader, ArrayWriter
    reader, writer = ArrayReader(audio.reshape(1, -1)), ArrayWriter(1)
    tsm = wsola(1, speed=start, frame_length=512, synthesis_hop=128)
    glide = int(abs(end - start) / GLIDE * SAMPLE_RATE)
    made, finished = 0, False
    while made < glide and not (finished and reader.empty):
        tsm.set_speed(start + (end - start) * made / glide)
        tsm.read_from(reader)
        n, finished = tsm.write_to(writer)
        made += n
    tsm.set_speed(end)
    tsm.run(reader, writer)
    return writer.data[0].astype("float32")


def stretched_time(t, start, end):
    """When something said at `t` s in the natural audio is heard after time_stretch."""
    glide = abs(end - start) / GLIDE
    covered = glide * (start + end) / 2  # natural seconds the glide gets through
    if t >= covered:
        return glide + (t - covered) / end
    a = (end - start) / glide  # start * x + a * x^2 / 2 = t
    return 2 * t / (start + (start * start + 2 * a * t) ** 0.5)


class EvenPace:
    """The voice says some sentences slower than others, and at 3x that sounds
    like the speed jumping. Each sentence is brought half-way to the voice's
    usual pace; the rest is natural (other voices slow down there too).
    Measured on 34 sentences: the change from one to the next went from 15% to 9%."""

    USUAL = 5.3  # syllables a second, until the voice's own is known
    LIMIT = 0.10

    def __init__(self):
        self.usual = {}  # voice: [mean of log pace, sentences heard]

    def factor(self, text, audio, voice):
        """What to multiply the speed by."""
        import math
        words = [w for w in text.split() if any(c.isalnum() for c in w)]
        if voice[:1] == "h" and not voice.startswith(PHONON_PREFIX) or not text.isascii() and sum(c > "\u024f" and c.isalpha() for c in text) > 3:
            return 1.0  # syllables are only counted for Latin letters
        syllables = sum(_syllables(w) for w in words)
        spoken = audio.size / SAMPLE_RATE - sum(b - a for a, b in _silences(audio))
        if syllables < 4 or spoken < 0.3:
            return 1.0
        pace = math.log(syllables / spoken)
        mean, n = self.usual.setdefault(voice, [math.log(self.USUAL), 5])
        weight = 0.5 * min(1.0, syllables / 12)  # the count is rough for a few words
        factor = min(max(math.exp((mean - pace) * weight), 1 - self.LIMIT), 1 + self.LIMIT)
        if syllables >= 12 and abs(pace - mean) < 0.5:
            self.usual[voice] = [mean + (pace - mean) / (n + 1), min(n + 1, 100)]
        return factor


EVEN = EvenPace()


def word_times(tokens, offset):
    """(text, start s, end s) per spoken word of one Kokoro segment."""
    out = []
    for t in tokens or []:
        if t.start_ts is None or t.end_ts is None or not any(ch.isalnum() for ch in t.text):
            continue
        out.append((t.text, offset + t.start_ts, offset + t.end_ts))
    return out


def align_words(text, words, start, end):
    """[[utf16 start, utf16 length, start s, end s], ...] in the input text, with
    times as heard after time_stretch. Words not found nearby are left out."""
    spans, cursor = [], 0
    for w, t0, t1 in words:
        i = text.find(w, cursor, cursor + 80 + len(w))
        if i < 0:
            continue
        start16 = len(text[:i].encode("utf-16-le")) // 2
        len16 = len(w.encode("utf-16-le")) // 2
        spans.append([start16, len16, round(stretched_time(t0, start, end), 3), round(stretched_time(t1, start, end), 3)])
        cursor = i + len(w)
    return spans


def lang_for(voice):
    # Kokoro voice ids start with a language letter: a = US English, b = UK English, ...
    return voice[0] if voice else "a"


def list_voices(model_path):
    folder = os.path.join(model_path, "voices")
    if not os.path.isdir(folder):
        return []
    names = [f.rsplit(".", 1)[0] for f in os.listdir(folder) if f.endswith((".safetensors", ".pt", ".npy"))]
    # English voices for the picker; Hindi (hf_/hm_) is chosen per paragraph by the app.
    kokoro = sorted(n for n in set(names) if n[:1] in ("a", "b"))
    return kokoro + ([PHONON_PREFIX + v for v in PHONON_VOICES] if PHONON.available() else [])


PHONON_MODEL = "hf://gradium/phonon-31m-en"
PHONON_PREFIX = "phonon:"
# Phonon voices offered in the picker: the clearest at 2.55x in a Whisper
# test (Dec 2026), clearest first. The catalog has 42 English voices.
PHONON_VOICES = ["Pippa", "Sterling", "Toby", "Reuben", "Imogen", "Elodie-Rose", "Everly", "Edwin", "Maeve", "Hadley", "Miles", "Master Aldric"]


class Phonon:
    """Gradium's Phonon 31m (Apache-2.0): loaded the first time one of its
    voices is used, so Kokoro-only use costs no extra memory."""

    def __init__(self):
        self.tts = None

    def available(self):
        try:
            import ptts  # noqa: F401
            return True
        except Exception:
            return False

    def load(self):
        if self.tts is None:
            import ptts
            self.tts = ptts.TTS(PHONON_MODEL, lang="en", quant="q8")
            self.tts.synth("Ready.", voice="Hadley")
            raise_threads()  # they exist from the first sentence on
        return self.tts

    def synth(self, text, voice):
        import numpy as np
        tts = self.load()
        audio = np.asarray(tts.synth(text, voice=voice), dtype=np.float32).reshape(-1)
        if tts.sample_rate != SAMPLE_RATE:  # Phonon speaks at 24 kHz like Kokoro; resample just in case
            n = int(round(audio.size * SAMPLE_RATE / tts.sample_rate))
            audio = np.interp(np.linspace(0, audio.size - 1, n), np.arange(audio.size), audio).astype(np.float32)
        return audio, estimated_words(text, audio)


PHONON = Phonon()


def _syllables(word):
    """About how long a word takes to say, in syllables."""
    import re
    w = word.lower().strip(".'’-")
    if re.fullmatch(r"[\d.,]+", w):  # numbers: about 1.5 syllables a digit
        return max(1.0, 1.5 * len(re.sub(r"\D", "", w)))
    if word.isupper() and len(word) <= 5:  # initialisms are said letter by letter
        return 1.2 * len(word)
    groups = re.findall(r"[aeiouy]+", w)
    n = len(groups) - (1 if w.endswith("e") and len(groups) > 1 and not w.endswith(("le", "ee")) else 0)
    return max(1, n) + 0.15 * len(w) / 4


def _silences(audio, floor_db=-38, min_s=0.045):
    """Quiet stretches (start s, end s) in the audio: where the voice pauses."""
    import numpy as np
    hop = int(SAMPLE_RATE * 0.01)
    n = audio.size // hop
    if n == 0:
        return []
    rms = np.sqrt(np.mean(audio[:n * hop].reshape(n, hop) ** 2, axis=1) + 1e-12)
    quiet = 20 * np.log10(rms / (rms.max() + 1e-9)) < floor_db
    out, i = [], 0
    while i < n:
        if quiet[i]:
            j = i
            while j < n and quiet[j]:
                j += 1
            if (j - i) * 0.01 >= min_s:
                out.append((i * 0.01, j * 0.01))
            i = j
        else:
            i += 1
    return out


def estimated_words(text, audio):
    """Phonon gives no word timings, so they're estimated: the pauses heard
    in the audio are matched to the text's punctuation, and the words between
    two pauses share that stretch by syllables. Checked against Kokoro's exact
    timings: 90% of words within 0.28 s (by length alone: 0.38 s)."""
    import re
    import numpy as np
    words = [(m.group(0), m.start()) for m in re.finditer(r"[\w'’.-]*\w", text)]
    if not words or audio.size == 0:
        return []
    # Leading and trailing silence aren't speech.
    loud = np.flatnonzero(np.abs(audio) > 0.02)
    begin = loud[0] / SAMPLE_RATE if loud.size else 0.0
    end = (loud[-1] + 1) / SAMPLE_RATE if loud.size else audio.size / SAMPLE_RATE
    syl = [_syllables(w) for w, _ in words]
    cum = np.cumsum(syl)
    breaks = [i for i, (w, at) in enumerate(words[:-1])
              if any(c in text[at + len(w):words[i + 1][1]] for c in ".!?;:,—–()")]
    pauses = [g for g in _silences(audio) if g[0] > begin + 0.05 and g[1] < end - 0.05]
    # Each punctuation break takes the nearest unused pause after the last one.
    anchors, used, last = [], set(), begin
    for i in breaks:
        expected = begin + (end - begin) * cum[i] / cum[-1]
        near = [(abs((g[0] + g[1]) / 2 - expected), k) for k, g in enumerate(pauses)
                if k not in used and g[0] > last]
        if near:
            d, k = min(near)
            if d < 0.6:
                used.add(k)
                anchors.append((i, pauses[k][0], pauses[k][1]))
                last = pauses[k][1]
    out, first, t0 = [], 0, begin
    for i, g0, g1 in anchors + [(len(words) - 1, end, end)]:
        share = sum(syl[first:i + 1])
        t = t0
        for j in range(first, i + 1):
            d = (g0 - t0) * syl[j] / share
            out.append((words[j][0], t, t + d))
            t += d
        first, t0 = i + 1, g1
    return out


def top_priority():
    """Ask macOS to treat this thread as live, user-facing work: it then gets
    the fast cores ahead of background jobs, so speech keeps up while the Mac
    is busy. (No special rights needed; it can't go above normal apps.)"""
    if sys.platform != "darwin":
        return
    try:
        import ctypes
        libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
        QOS_CLASS_USER_INTERACTIVE = 0x21
        libc.pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    except Exception:
        traceback.print_exc()


def raise_threads():
    """top_priority covers only the thread that calls it. Phonon does its work in
    threads of its own, which ran as ordinary background work: put them level
    with the apps you're using. (The most any app may ask for is higher still.)"""
    if sys.platform != "darwin":
        return
    try:
        import ctypes
        libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
        task = ctypes.c_uint32.in_dll(libc, "mach_task_self_")
        threads, n = ctypes.POINTER(ctypes.c_uint32)(), ctypes.c_uint32()
        if libc.task_threads(task, ctypes.byref(threads), ctypes.byref(n)) != 0:
            return
        THREAD_PRECEDENCE_POLICY = 3
        importance = ctypes.c_int(16)
        for i in range(n.value):  # threads with a QoS class of their own refuse, which is fine
            libc.thread_policy_set(threads[i], THREAD_PRECEDENCE_POLICY, ctypes.byref(importance), 1)
            libc.mach_port_deallocate(task, threads[i])
        libc.vm_deallocate(task, ctypes.cast(threads, ctypes.c_void_p), ctypes.c_size_t(4 * n.value))
    except Exception:
        traceback.print_exc()


class Memory:
    """Keeps the voice in RAM. When the Mac runs short of memory macOS moved all
    of it to disk between readings (0.6 of 201 MB left), and the next reading
    waited seconds, once half a minute, for it to come back."""

    LIMIT = 320 * 1024 ** 2

    def __init__(self):
        self.held = 0

    def hold(self):
        """Pins what this process uses now. Pages already pinned cost nothing more."""
        if sys.platform != "darwin":
            return
        try:
            self._hold()
        except Exception:
            traceback.print_exc()

    def _hold(self):
        import ctypes

        class Region(ctypes.Structure):  # vm_region_submap_info_64
            _pack_ = 4
            _fields_ = [("protection", ctypes.c_int), ("max_protection", ctypes.c_int), ("inheritance", ctypes.c_uint),
                        ("offset", ctypes.c_uint64), ("user_tag", ctypes.c_uint), ("resident", ctypes.c_uint),
                        ("shared_private", ctypes.c_uint), ("swapped", ctypes.c_uint), ("dirtied", ctypes.c_uint),
                        ("refs", ctypes.c_uint), ("depth", ctypes.c_ushort), ("pager", ctypes.c_ubyte), ("share", ctypes.c_ubyte),
                        ("is_submap", ctypes.c_int), ("behavior", ctypes.c_int), ("object_id", ctypes.c_uint32),
                        ("wired", ctypes.c_ushort), ("pad", ctypes.c_ushort), ("reusable", ctypes.c_uint), ("full_id", ctypes.c_uint64)]

        libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        libc.mlock.argtypes = [ctypes.c_uint64, ctypes.c_uint64]
        libc.mincore.argtypes = [ctypes.c_uint64, ctypes.c_uint64, ctypes.c_char_p]
        task = ctypes.c_uint32.in_dll(libc, "mach_task_self_")
        page = os.sysconf("SC_PAGESIZE")
        code = self._code(ctypes)
        address, depth, total = ctypes.c_uint64(0), ctypes.c_uint32(0), 0
        while total < self.LIMIT:
            size, info = ctypes.c_uint64(0), Region()
            count = ctypes.c_uint32(ctypes.sizeof(Region) // 4)
            if libc.mach_vm_region_recurse(task, ctypes.byref(address), ctypes.byref(size), ctypes.byref(depth),
                                           ctypes.byref(info), ctypes.byref(count)) != 0:
                break
            if info.is_submap:
                depth.value += 1
                continue
            start, end = address.value, address.value + size.value
            # The heap (the model, Python's objects), and the voice library's own code.
            heap = info.protection == 3 and info.user_tag in (0, 1, 2, 3, 4, 6, 7, 8, 9, 11, 12)
            if heap or any(start <= c < end for c in code):
                seen = ctypes.create_string_buffer(size.value // page)
                if libc.mincore(start, size.value, seen) == 0:
                    # Only pages in use (in RAM or on disk): pinning the rest would fill them.
                    used, i, n = seen.raw, 0, len(seen.raw)
                    while i < n and total < self.LIMIT:
                        if used[i] & 0x61 or not heap:  # in RAM, on disk, or written to
                            j = i
                            while j < n and (used[j] & 0x61 or not heap):
                                j += 1
                            if libc.mlock(start + i * page, (j - i) * page) == 0:
                                total += (j - i) * page
                            i = j
                        else:
                            i += 1
            address.value = end
        if abs(total - self.held) > 16 * 1024 ** 2:
            print(f"voice kept in memory: {total // 1024 ** 2} MB", file=sys.stderr)
        self.held = total

    def _code(self, ctypes):
        """An address in the code of the voice library."""
        try:
            import ptts._ptts as lib
            return [ctypes.cast(ctypes.CDLL(lib.__file__).PyInit__ptts, ctypes.c_void_p).value]
        except Exception:
            return []


MEMORY = Memory()


class Kokoro:
    """Kokoro in its own helper process, started only when a Kokoro voice is
    needed. With a Phonon voice as the main one it starts for the odd Hindi
    line and is closed after KOKORO_IDLE seconds unused, which gives all its
    memory (~700 MB) back; Python would keep it if it ran in this process."""

    def __init__(self):
        self.proc = None
        self.used = 0.0

    def loaded(self):
        return self.proc is not None and self.proc.poll() is None

    def idle_for(self):
        import time
        return time.monotonic() - self.used

    def _start(self, voice):
        import subprocess
        self.proc = subprocess.Popen([sys.executable, os.path.abspath(__file__), "--kokoro-worker", voice],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        if json.loads(self.proc.stdout.readline())["type"] != "ready":
            raise RuntimeError("kokoro helper didn't start")
        print("kokoro: started", file=sys.stderr)

    def synth(self, text, voice, speed=1.0, touch=True):
        """(audio at its natural pace, [(word, start s, end s), ...])"""
        import time
        import numpy as np
        if touch:
            self.used = time.monotonic()
        for attempt in (1, 2):  # the helper may have died: start it again once
            try:
                if not self.loaded():
                    self._start(voice)
                self.proc.stdin.write((json.dumps({"text": text, "voice": voice, "speed": speed}) + "\n").encode())
                self.proc.stdin.flush()
                head = json.loads(self.proc.stdout.readline())
                body = self.proc.stdout.read(head["bytes"]) if head["bytes"] else b""
                if head.get("error"):
                    raise RuntimeError(head["error"])
                return np.frombuffer(body, dtype="<f4").copy(), [tuple(w) for w in head["words"]]
            except (BrokenPipeError, ValueError, KeyError):
                self.close()
                if attempt == 2:
                    raise

    def close(self):
        if self.proc is not None:
            try:
                self.proc.kill()
                self.proc.wait(timeout=5)
            except Exception:
                pass
            self.proc = None
            print("kokoro: closed (unused)", file=sys.stderr)


def kokoro_worker():
    """--kokoro-worker: one request per line ({"text", "voice", "speed"}), each
    answered with a JSON line {"bytes", "words"} and the float32 audio."""
    out = PROTO  # the real stdout (the module already sent fd 1 to stderr)
    top_priority()
    import numpy as np
    import mlx.core as mx
    from mlx_audio.tts.utils import load_model
    model = load_model(MODEL_ID)
    try:
        # Keep the voice in RAM while it's in use, and MLX's buffer cache small
        # (it only grows otherwise; it's emptied after each sentence too).
        mx.set_wired_limit(int(1.5 * 1024 ** 3))
        mx.set_cache_limit(256 * 1024 ** 2)
    except Exception:
        traceback.print_exc()
    # Warm only the voice it was started for (other languages warm on first use).
    first = sys.argv[sys.argv.index("--kokoro-worker") + 1] if len(sys.argv) > sys.argv.index("--kokoro-worker") + 1 else "af_heart"
    for _ in model.generate("Ready." if first[:1] != "h" else "तैयार।", voice=first, speed=1.0, lang_code=lang_for(first)):
        pass
    out.write(b'{"type": "ready"}\n')
    for line in sys.stdin:
        try:
            msg = json.loads(line)
            chunks, words, offset = [], [], 0.0
            pipeline = model._get_pipeline(lang_for(msg["voice"]))
            for r in pipeline(msg["text"], voice=msg["voice"], speed=float(msg.get("speed", 1.0)), split_pattern=r"\n+"):
                if r.audio is None:
                    continue
                a = np.asarray(r.audio, dtype=np.float32).reshape(-1)
                words.extend(word_times(r.tokens, offset))
                chunks.append(a)
                offset += a.size / SAMPLE_RATE
            audio = (np.concatenate(chunks) if chunks else np.zeros(0, dtype=np.float32)).astype("<f4").tobytes()
            out.write(json.dumps({"bytes": len(audio), "words": words}).encode() + b"\n" + audio)
            mx.clear_cache()
        except Exception as exc:
            traceback.print_exc()
            out.write(json.dumps({"bytes": 0, "words": [], "error": str(exc)}).encode() + b"\n")


KOKORO_IDLE = float(os.environ.get("EARSHOT_KOKORO_IDLE", 300))  # seconds


def main():
    top_priority()
    import numpy as np
    from huggingface_hub import snapshot_download

    model_path = snapshot_download(MODEL_ID)
    kokoro = Kokoro()
    # The app's main voice: with a Phonon voice, Kokoro stays asleep until a
    # Kokoro voice (Hindi) is asked for.
    start_voice = os.environ.get("EARSHOT_VOICE", "af_heart")
    if start_voice.startswith(PHONON_PREFIX) and PHONON.available():
        tts = PHONON.load()
        send({"type": "ready"})
        try:
            tts.synth("Ready to read.", voice=start_voice[len(PHONON_PREFIX):])  # the voice itself loads here
        except Exception:  # not downloaded yet, no internet: each sentence falls back to Kokoro
            traceback.print_exc()
        MEMORY.hold()
    else:
        kokoro.synth("Ready.", "af_heart")
        send({"type": "ready"})

    queue = deque()
    last_voice = {"v": start_voice}
    cond = threading.Condition()
    floor = {"id": -1}

    def reader():
        for line in sys.stdin:
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            op = msg.get("op")
            with cond:
                if op == "synth":
                    queue.append(msg)
                elif op == "cancel_before":
                    floor["id"] = max(floor["id"], int(msg["id"]))
                    for m in [m for m in queue if m.get("op") == "synth" and m["id"] < floor["id"] and not m.get("keep")]:
                        queue.remove(m)
                elif op == "voices":
                    send({"type": "voices", "voices": list_voices(model_path)})
                elif op == "warm":
                    queue.appendleft(msg)  # a reading is about to start
                elif op == "ping":
                    send({"type": "pong"})
                cond.notify()
        os._exit(0)  # stdin closed: the app quit

    threading.Thread(target=reader, daemon=True).start()

    rounds = 0
    while True:
        with cond:
            idle = False
            while not queue:
                # Idle for 25 s: make a tiny sentence so nothing of the engine
                # (model, pronunciation rules) gets pushed out to disk.
                if not cond.wait(timeout=25):
                    idle = True
                    break
            msg = {"op": "warm"} if idle else queue.popleft()
        if msg.get("op") == "warm":
            try:
                voice = msg.get("voice") or last_voice["v"]
                if voice.startswith(PHONON_PREFIX):
                    tts = PHONON.load()
                    if idle:  # keep it warm; a reading about to start needs no practice line
                        tts.synth("Ready.", voice=voice[len(PHONON_PREFIX):])
                        if (rounds := rounds + 1) % 12 == 1:  # what readings added since (every 5 min)
                            MEMORY.hold()
                    # Kokoro asleep again once nothing has used it for a while.
                    if idle and kokoro.loaded() and kokoro.idle_for() > KOKORO_IDLE:
                        kokoro.close()
                    continue
                if idle and not kokoro.loaded():
                    continue  # don't start Kokoro just to keep it warm
                kokoro.synth("Ready.", voice, touch=not idle)  # keeping warm isn't use
            except Exception:
                traceback.print_exc()
            continue
        with cond:
            if msg["id"] < floor["id"] and not msg.get("keep"):  # keep: asked ahead for a tap
                continue
        try:
            voice = msg.get("voice") or "af_heart"
            if voice[:1] != "h":  # a Hindi line doesn't change the main voice
                last_voice["v"] = voice
            natural = None
            if voice.startswith(PHONON_PREFIX):
                try:
                    # Phonon has one natural pace; the app's speeds come from the stretch.
                    natural, words = PHONON.synth(msg["text"], voice[len(PHONON_PREFIX):])
                except Exception as exc:
                    # Never go silent: this sentence is read by Kokoro instead.
                    print(f"phonon failed, using Kokoro: {exc}", file=sys.stderr)
                    traceback.print_exc()
                    natural, voice = None, "af_heart"
            if natural is None:
                natural, words = kokoro.synth(msg["text"], voice, float(msg.get("speed", 1.0)))
            # The voice is generated once at its natural pace; each speed is only
            # a time-compression of it, so extra speeds cost little.
            parts, blobs = [], []
            even = EVEN.factor(msg["text"], natural, voice)
            for st in [msg.get("stretch", 1.0)] + msg.get("also", []):
                first, last = (float(x) * even for x in (st if isinstance(st, list) else (st, st)))
                data = time_stretch(natural, first, last).astype("<f4").tobytes()
                parts.append({"stretch": st, "bytes": len(data), "words": align_words(msg["text"], words, first, last)})
                blobs.append(data)
            body = b"".join(blobs)
            send({"type": "audio", "id": msg["id"], "sr": SAMPLE_RATE, "bytes": len(body),
                  "words": parts[0]["words"], "parts": parts}, body)
        except Exception as exc:  # keep serving after a bad request
            traceback.print_exc()
            send({"type": "error", "id": msg["id"], "message": str(exc)})


if __name__ == "__main__":
    if "--kokoro-worker" in sys.argv:
        kokoro_worker()
    else:
        main()
