#!/usr/bin/env python3
"""实时字幕评测：在 AliMeeting 中文会议评测集上给转写和说话人区分打分。

步骤：
  1. prepare：下载 AliMeeting Eval（3.4 GB，CC BY-SA 4.0），只取远场麦克风阵列第 0 通道，
     每场会议截取前 N 分钟，转成 16 kHz 单声道 wav，并从 TextGrid 生成参考 RTTM 和参考文字。
     结果只有约 150 MB，CI 会缓存，之后不再下载。
  2. run：调用 subtitle-bench（App 同一份 Swift 代码）跑两种模式：
       oracle：用参考句子边界，只考声纹 + 聚类（与 ASR 无关的说话人区分能力）
       asr：用 SpeechTranscriber 自己切的句子，即 App 真实管线（同时得到字错率 CER）
  3. 汇总 DER / CER / 说话人数 / 耗时 / 峰值内存，写 results.json 和 Markdown 表格。

用法：
  python3 bench/run_bench.py prepare --data bench/data --minutes 10 [--set test]
  python3 bench/run_bench.py run --data bench/data --bin build/subtitle-bench --out bench/out
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path

DATA_URLS = {
    # Eval：8 场，调参用；Test：20 场，只做留出验证，不拿来调参
    "eval": "https://speech-lab-share-data.oss-cn-shanghai.aliyuncs.com/AliMeeting/openlr/Eval_Ali.tar.gz",
    "test": "https://speech-lab-share-data.oss-cn-shanghai.aliyuncs.com/AliMeeting/openlr/Test_Ali.tar.gz",
}


# ---------- 准备数据 ----------

def parse_textgrid(path):
    """解析 Praat 长格式 TextGrid，返回 [(start, end, speaker, text)]。"""
    raw = Path(path).read_bytes()
    for enc in ("utf-8", "utf-16", "gb18030"):
        try:
            content = raw.decode(enc)
            break
        except UnicodeDecodeError:
            continue
    rows = []
    for item in re.split(r"\n\s*item \[\d+\]:", content)[1:]:
        name = re.search(r'name = "(.*?)"', item)
        speaker = name.group(1) if name else "unknown"
        for m in re.finditer(r'xmin = ([\d.]+)\s*\n\s*xmax = ([\d.]+)\s*\n\s*text = "(.*?)"', item, re.S):
            start, end, text = float(m.group(1)), float(m.group(2)), m.group(3).strip()
            if text and end > start:
                rows.append((start, end, speaker, text))
    return rows


def session_id(name):
    # 音频 R8001_M8004_MS801.wav ↔ TextGrid R8001_M8004.TextGrid
    return "_".join(Path(name).stem.split("_")[:2])


def prepare(data, minutes, subset="eval"):
    import numpy as np
    import soundfile as sf

    data = Path(data)
    if (data / "sessions.json").exists():
        print("数据已准备好，跳过")
        return
    data.mkdir(parents=True, exist_ok=True)
    limit = minutes * 60.0
    grids, sessions = {}, []
    tmp = Path(tempfile.mkdtemp())
    print(f"下载并流式解压 AliMeeting {subset}（只取远场）…", flush=True)
    with urllib.request.urlopen(DATA_URLS[subset]) as resp, tarfile.open(fileobj=resp, mode="r|gz") as tar:
        for member in tar:
            if "_far/" not in member.name or not member.isfile():
                continue
            if member.name.endswith(".TextGrid"):
                grids[session_id(member.name)] = tar.extractfile(member).read()
            elif member.name.endswith(".wav"):
                sid = session_id(member.name)
                part = tmp / "far.wav"
                with open(part, "wb") as f:
                    shutil.copyfileobj(tar.extractfile(member), f)
                info = sf.info(part)
                frames = min(info.frames, int(limit * info.samplerate))
                audio, sr = sf.read(part, frames=frames, dtype="float32", always_2d=True)
                assert sr == 16000, f"{member.name} 采样率 {sr}"
                sf.write(data / f"{sid}.wav", np.ascontiguousarray(audio[:, 0]), sr, subtype="PCM_16")
                part.unlink()
                sessions.append(sid)
                print(f"  {sid}: {frames / sr / 60:.1f} 分钟", flush=True)
    shutil.rmtree(tmp, ignore_errors=True)

    for sid in sessions:
        rows = [r for r in parse_textgrid_bytes(grids[sid]) if r[0] < limit]
        rows = [(s, min(e, limit), spk, t) for s, e, spk, t in rows]
        with open(data / f"{sid}.ref.rttm", "w") as f:
            for s, e, spk, _ in rows:
                f.write(f"SPEAKER {sid} 1 {s:.3f} {e - s:.3f} <NA> <NA> {spk} <NA> <NA>\n")
        with open(data / f"{sid}.ref.tsv", "w") as f:
            for s, e, spk, t in sorted(rows):
                f.write(f"{s:.3f}\t{e:.3f}\t{spk}\t{t}\n")
        # oracle 句子：按结束时间排序，模拟 ASR 逐句确定的顺序
        with open(data / f"{sid}.oracle.tsv", "w") as f:
            for s, e, _, t in sorted(rows, key=lambda r: r[1]):
                f.write(f"{s:.3f}\t{e:.3f}\t{t}\n")
    (data / "sessions.json").write_text(json.dumps({"set": subset, "minutes": minutes, "sessions": sorted(sessions)}))


def parse_textgrid_bytes(raw):
    with tempfile.NamedTemporaryFile(suffix=".TextGrid", delete=False) as f:
        f.write(raw)
    try:
        return parse_textgrid(f.name)
    finally:
        os.unlink(f.name)


# ---------- 打分 ----------

def load_rttm(path):
    from pyannote.core import Annotation, Segment

    ann = Annotation()
    for i, line in enumerate(Path(path).read_text().splitlines()):
        f = line.split()
        if len(f) >= 8 and f[0] == "SPEAKER":
            start, dur = float(f[3]), float(f[4])
            if dur > 0:
                ann[Segment(start, start + dur), i] = f[7]
    return ann


def normalize(text):
    """去掉标点、空格和标注符号，英文转大写，只比较汉字、字母、数字。"""
    text = re.sub(r"<[^>]*>", "", text).upper()
    return "".join(ch for ch in text if ch.isalnum())


def joined_text(tsv, text_col):
    rows = []
    for line in Path(tsv).read_text().splitlines():
        f = line.split("\t")
        if len(f) > text_col:
            rows.append((float(f[0]), f[text_col]))
    return normalize("".join(t for _, t in sorted(rows)))


def run(data, binary, out, locale, oracle_only=False):
    from pyannote.metrics.diarization import DiarizationErrorRate
    from rapidfuzz.distance import Levenshtein

    data, out = Path(data), Path(out)
    out.mkdir(parents=True, exist_ok=True)
    meta = json.loads((data / "sessions.json").read_text())
    der = {mode: {c: DiarizationErrorRate(collar=c, skip_overlap=False) for c in (0.25, 0.0)}
           for mode in ("oracle", "oracle_final", "asr", "asr_final")}
    cer_edits = cer_total = 0
    per_session, perf = [], {"oracle": [], "asr": [], "transcribe": []}
    asr_ok = not oracle_only

    for sid in meta["sessions"]:
        wav = data / f"{sid}.wav"
        ref = load_rttm(data / f"{sid}.ref.rttm")
        ref_speakers = len(ref.labels())
        row = {"session": sid, "ref_speakers": ref_speakers}

        # 1) oracle 句子边界：只考声纹 + 聚类
        prefix = out / f"{sid}.oracle"
        subprocess.run([binary, "diarize", wav, data / f"{sid}.oracle.tsv", prefix, sid], check=True)
        hyp = load_rttm(f"{prefix}.rttm")
        for c, metric in der["oracle"].items():
            metric(ref, hyp)
        stats = json.loads(Path(f"{prefix}.json").read_text())
        perf["oracle"].append(stats)
        row["oracle_der"] = DiarizationErrorRate(collar=0.25, skip_overlap=False)(ref, hyp)
        row["oracle_speakers"] = stats["speakers"]
        final = load_rttm(f"{prefix}.final.rttm")
        for c, metric in der["oracle_final"].items():
            metric(ref, final)
        row["oracle_final_der"] = DiarizationErrorRate(collar=0.25, skip_overlap=False)(ref, final)
        row["oracle_final_speakers"] = stats.get("final_speakers")

        # 2) SpeechTranscriber 真实管线：CER + DER
        if asr_ok:
            asr_tsv = out / f"{sid}.asr.tsv"
            proc = subprocess.run([binary, "transcribe", wav, locale, asr_tsv], capture_output=True, text=True)
            if proc.returncode != 0:
                print(f"::warning::SpeechTranscriber 在这台机器上不可用，跳过 ASR 部分：{proc.stderr.strip()[-300:]}")
                asr_ok = False
            else:
                perf["transcribe"].append(json.loads(proc.stderr.strip().splitlines()[-1]))
                ref_text = joined_text(data / f"{sid}.ref.tsv", 3)
                hyp_text = joined_text(asr_tsv, 2)
                edits = Levenshtein.distance(ref_text, hyp_text)
                cer_edits += edits
                cer_total += len(ref_text)
                row["cer"] = edits / max(len(ref_text), 1)

                prefix = out / f"{sid}.asr"
                subprocess.run([binary, "diarize", wav, asr_tsv, prefix, sid], check=True)
                hyp = load_rttm(f"{prefix}.rttm")
                for c, metric in der["asr"].items():
                    metric(ref, hyp)
                stats = json.loads(Path(f"{prefix}.json").read_text())
                perf["asr"].append(stats)
                row["asr_der"] = DiarizationErrorRate(collar=0.25, skip_overlap=False)(ref, hyp)
                final = load_rttm(f"{prefix}.final.rttm")
                for c, metric in der["asr_final"].items():
                    metric(ref, final)
                row["asr_final_der"] = DiarizationErrorRate(collar=0.25, skip_overlap=False)(ref, final)
                row["asr_speakers"] = stats["speakers"]
        per_session.append(row)
        print(json.dumps(row, ensure_ascii=False), flush=True)

    def total(mode, collar):
        m = der[mode][collar]
        return abs(m) if m.results_ else None

    def perf_summary(items):
        if not items:
            return None
        audio = sum(i["audio_seconds"] for i in items)
        busy = sum(i.get("embed_seconds", i.get("elapsed_seconds", 0)) for i in items)
        res = {"audio_minutes": audio / 60, "rtf": busy / audio if audio else None,
               "peak_rss_mb": max(i["peak_rss_mb"] for i in items)}
        if "windows" in items[0]:
            res["windows_per_minute"] = sum(i["windows"] for i in items) / (audio / 60)
            res["slowest_segment_ms"] = max(i["slowest_segment_ms"] for i in items)
            res["recluster_ms_max"] = max(i.get("recluster_ms", 0) for i in items)
        return res

    results = {
        "compute_units": perf["oracle"][0].get("compute_units", "cpu") if perf["oracle"] else "cpu",
        "dataset": f"AliMeeting {meta.get('set', 'eval').capitalize()} 远场第 0 通道，{len(meta['sessions'])} 场 × 前 {meta['minutes']} 分钟",
        "der_oracle": {"collar_0.25": total("oracle", 0.25), "collar_0": total("oracle", 0.0)},
        "der_oracle_final": {"collar_0.25": total("oracle_final", 0.25), "collar_0": total("oracle_final", 0.0)},
        "der_asr": {"collar_0.25": total("asr", 0.25), "collar_0": total("asr", 0.0)},
        "der_asr_final": {"collar_0.25": total("asr_final", 0.25), "collar_0": total("asr_final", 0.0)},
        "cer_asr": cer_edits / cer_total if cer_total else None,
        "perf": {k: perf_summary(v) for k, v in perf.items()},
        "sessions": per_session,
    }
    (out / "results.json").write_text(json.dumps(results, ensure_ascii=False, indent=2))
    markdown = summary_markdown(results)
    (out / "summary.md").write_text(markdown)
    print(markdown)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
            f.write(markdown)


def pct(x):
    return "—" if x is None else f"{x * 100:.2f}%"


def num(x, fmt="{:.1f}"):
    return "—" if x is None else fmt.format(x)


def summary_markdown(r):
    p = r["perf"]
    lines = [
        "## 实时字幕评测",
        "",
        f"数据：{r['dataset']}。声纹模型计算设备：{'CPU + 神经引擎' if r.get('compute_units') == 'ane' else 'CPU'}。DER 含重叠部分。",
        "",
        "| 指标 | 数值 |",
        "| --- | --- |",
        f"| DER 录音中，参考句子边界（collar 0.25 s / 0 s） | {pct(r['der_oracle']['collar_0.25'])} / {pct(r['der_oracle']['collar_0'])} |",
        f"| DER 停止后重聚类，参考句子边界（collar 0.25 s / 0 s） | {pct(r['der_oracle_final']['collar_0.25'])} / {pct(r['der_oracle_final']['collar_0'])} |",
        f"| DER，SpeechTranscriber 切句（collar 0.25 s / 0 s） | {pct(r['der_asr']['collar_0.25'])} / {pct(r['der_asr']['collar_0'])} |",
        f"| DER 停止后重聚类，SpeechTranscriber 切句 | {pct(r['der_asr_final']['collar_0.25'])} / {pct(r['der_asr_final']['collar_0'])} |",
        f"| CER，SpeechTranscriber | {pct(r['cer_asr'])} |",
    ]
    if p.get("oracle"):
        o = p["oracle"]
        lines += [
            f"| 声纹 + 聚类 RTF（CPU） | {num(o['rtf'], '{:.4f}')} |",
            f"| 声纹推理窗口数 / 分钟音频 | {num(o['windows_per_minute'])} |",
            f"| 单句最慢耗时 | {num(o['slowest_segment_ms'])} ms |",
            f"| 停止后重聚类最慢耗时（Mac） | {num(o.get('recluster_ms_max'))} ms |",
            f"| 说话人区分进程峰值内存 | {num(o['peak_rss_mb'])} MB |",
        ]
    if p.get("transcribe"):
        t = p["transcribe"]
        lines += [
            f"| 转写 RTF | {num(t['rtf'], '{:.3f}')} |",
            f"| 转写进程峰值内存 | {num(t['peak_rss_mb'])} MB |",
        ]
    lines += ["", "| 会议 | 实际人数 | 录音中人数 | 录音中 DER | 重聚类后人数 | 重聚类后 DER | CER |",
              "| --- | --- | --- | --- | --- | --- | --- |"]
    for s in r["sessions"]:
        lines.append(f"| {s['session']} | {s['ref_speakers']} | {s.get('oracle_speakers', '—')} | {pct(s.get('oracle_der'))} | "
                     f"{s.get('oracle_final_speakers', '—')} | {pct(s.get('oracle_final_der'))} | {pct(s.get('cer'))} |")
    lines.append("")
    lines.append("峰值内存是 Mac 上命令行进程的数字，含模型加载，仅用于前后对比；iPhone 上的实际内存以真机为准。")
    return "\n".join(lines) + "\n"


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("prepare")
    p.add_argument("--data", default="bench/data")
    p.add_argument("--minutes", type=float, default=10)
    p.add_argument("--set", choices=sorted(DATA_URLS), default="eval")
    r = sub.add_parser("run")
    r.add_argument("--data", default="bench/data")
    r.add_argument("--bin", default="build/subtitle-bench")
    r.add_argument("--out", default="bench/out")
    r.add_argument("--locale", default="zh-CN")
    r.add_argument("--oracle-only", action="store_true", help="只跑参考切句的说话人区分，不跑转写")
    a = ap.parse_args()
    if a.cmd == "prepare":
        prepare(a.data, a.minutes, a.set)
    else:
        run(a.data, a.bin, a.out, a.locale, a.oracle_only)


if __name__ == "__main__":
    sys.exit(main())
