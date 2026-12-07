"""Расшифровка записи звонка (стерео MP3: левый канал — собеседник, правый — вы) на GPU сервера.

usage: transcribe_call.py <call.mp3> <out.txt> [model=large-v3]
Печатает в stdout JSON: {"answer": секунда начала разговора или null, "lang": ..., "segments": N}
В out.txt — диалог по времени: «[00:12] Собеседник: …» / «[00:15] Вы: …».
Каждый канал распознаётся отдельно, поэтому видно, кто что сказал.
"""
import ctypes, glob, json, subprocess, sys, tempfile, time
from pathlib import Path

# CUDA-библиотеки из pip-колёс (nvidia-cublas-cu12 / nvidia-cudnn-cu12)
_site = Path(sys.prefix) / "lib" / f"python{sys.version_info.major}.{sys.version_info.minor}" / "site-packages" / "nvidia"
for pat in ("cublas/lib/libcublasLt.so*", "cublas/lib/libcublas.so*", "cudnn/lib/libcudnn*.so*"):
    for lib in sorted(glob.glob(str(_site / pat))):
        try:
            ctypes.CDLL(lib, mode=ctypes.RTLD_GLOBAL)
        except OSError:
            pass

import numpy as np
from faster_whisper import WhisperModel

src, out = sys.argv[1], Path(sys.argv[2])
model_name = sys.argv[3] if len(sys.argv) > 3 else "large-v3"


def channel(idx):
    """Один канал → 16 кГц моно float32."""
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", src, "-af", f"pan=mono|c0=c{idx}", "-ar", "16000",
                          "-f", "s16le", "-"], check=True, capture_output=True).stdout
    return np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0


try:
    model = WhisperModel(model_name, device="cuda", compute_type="int8_float16")
except Exception as e:  # нет GPU — медленнее, но работает
    print(f"GPU недоступен ({e}), считаю на процессоре", file=sys.stderr)
    model = WhisperModel(model_name, device="cpu", compute_type="int8")

kw = dict(vad_filter=True, vad_parameters=dict(min_silence_duration_ms=500), beam_size=5,
          condition_on_previous_text=False, no_speech_threshold=0.6)
LANGS = ("ru", "uz")   # звонки бывают только на русском или узбекском (иначе Whisper путает узбекский с турецким)


def pick_language(audio):
    """Из вероятностей языков берём лучший из LANGS."""
    try:
        _, _, probs = model.detect_language(audio, language_detection_segments=1)
        p = dict(probs)
        return max(LANGS, key=lambda l: p.get(l, 0.0))
    except Exception as e:
        print(f"detect_language: {e}", file=sys.stderr)
        return "ru"

# Частые «галлюцинации» Whisper на тишине и гудках — выбрасываем
JUNK = ("продолжение следует", "субтитры", "спасибо за просмотр", "редактор субтитров", "ставьте лайк",
        "подписывайтесь", "dimatorzok", "amara.org")

from faster_whisper.vad import VadOptions, get_speech_timestamps

SR = 16000


def chunks(audio):
    """Куски речи (по VAD), склеенные в фразы до ~25 с: [(start, end) в отсчётах]."""
    ts = get_speech_timestamps(audio, VadOptions(min_silence_duration_ms=500, speech_pad_ms=200))
    out = []
    for t in ts:
        if out and t["start"] - out[-1][1] < 0.8 * SR and t["end"] - out[-1][0] < 25 * SR:
            out[-1][1] = t["end"]
        else:
            out.append([t["start"], t["end"]])
    return out


t0 = time.time()
rows, langs = [], []
for idx, who in ((0, "Собеседник"), (1, "Вы")):
    audio = channel(idx)
    if len(audio) < SR:
        continue
    # Язык выбираем для каждой фразы: в разговоре русский и узбекский часто чередуются
    for st, en in chunks(audio):
        piece = audio[st:en]
        if len(piece) < 0.4 * SR:
            continue
        # Распознаём фразу на обоих языках и берём вариант, в котором модель увереннее
        best = None
        for lang in LANGS:
            segs = list(model.transcribe(piece, language=lang, **kw)[0])
            if not segs:
                continue
            score = sum(s.avg_logprob * (s.end - s.start) for s in segs) / max(0.1, sum(s.end - s.start for s in segs))
            if best is None or score > best[0]:
                best = (score, lang, segs)
        if not best:
            continue
        langs.append(best[1])
        for s in best[2]:
            text = s.text.strip()
            if not text or s.no_speech_prob > 0.8 or any(j in text.lower() for j in JUNK):
                continue
            rows.append((st / SR + s.start, st / SR + s.end, who, text))

rows.sort()
# Начало разговора: первая реплика, после которой в течение 20 с есть ещё реплика (гудки — не речь)
answer = None
for i, (st, en, who, text) in enumerate(rows):
    if any(r[0] - en < 20 for r in rows[i + 1:i + 3]) or len(rows) == 1:
        answer = st
        break

lines = []
for st, en, who, text in rows:
    m, sec = divmod(int(st), 60)
    lines.append(f"[{m:02d}:{sec:02d}] {who}: {text}")
if not lines:
    lines.append("(речь не распознана)")
lines.append("")
lines.append(f"# Whisper {model_name}, язык: {', '.join(dict.fromkeys(langs)) or '?'}, распознано за {time.time() - t0:.0f} с")
out.write_text("\n".join(lines), encoding="utf-8")
print(json.dumps({"answer": answer, "lang": langs, "segments": len(rows)}, ensure_ascii=False))
