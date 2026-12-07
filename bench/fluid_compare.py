#!/usr/bin/env python3
"""对照实验：FluidAudio（Apache-2.0）现成的端侧说话人分离，在同一份 AliMeeting 数据上和我们的方案比 DER、耗时、峰值内存。

只用于决定第三阶段要不要引入帧级分离模型，不进 App。
用法：python3 fluid_compare.py --cli <fluidaudiocli 路径> --data data --out out/fluid
"""

import argparse
import json
import os
import re
import subprocess
import time
from pathlib import Path

from pyannote.core import Annotation, Segment
from pyannote.metrics.diarization import DiarizationErrorRate

from run_bench import load_rttm

MODES = {
    "FluidAudio 默认（流式）": [],
    "FluidAudio 离线（pyannote community-1 + VBx）": ["--mode", "offline"],
}


def find_segments(obj, out):
    """在未知结构的 JSON 里找 {speakerId/speaker, start, end} 形状的对象。"""
    if isinstance(obj, dict):
        keys = {k.lower(): k for k in obj}
        spk = next((keys[k] for k in ("speakerid", "speaker_id", "speaker", "label") if k in keys), None)
        st = next((keys[k] for k in ("starttimeseconds", "start_time", "starttime", "start") if k in keys), None)
        en = next((keys[k] for k in ("endtimeseconds", "end_time", "endtime", "end") if k in keys), None)
        if spk and st and en and isinstance(obj[st], (int, float)) and isinstance(obj[en], (int, float)):
            out.append((float(obj[st]), float(obj[en]), str(obj[spk])))
        for v in obj.values():
            find_segments(v, out)
    elif isinstance(obj, list):
        for v in obj:
            find_segments(v, out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cli", required=True)
    ap.add_argument("--data", default="data")
    ap.add_argument("--out", default="out/fluid")
    a = ap.parse_args()
    data, out = Path(a.data), Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    sessions = json.loads((data / "sessions.json").read_text())["sessions"]
    lines = ["## 对照：FluidAudio 端侧说话人分离（同一份 AliMeeting 数据，collar 0.25 s，含重叠）", "",
             "| 方案 | DER | 各场 DER（识别/实际人数） | 处理 80 分钟音频耗时 | 峰值内存 |", "| --- | --- | --- | --- | --- |"]
    for name, extra in MODES.items():
        metric = DiarizationErrorRate(collar=0.25, skip_overlap=False)
        cells, elapsed, peak, failed = [], 0.0, 0.0, None
        for sid in sessions:
            res = out / f"{sid}.{len(extra)}.json"
            t0 = time.time()
            proc = subprocess.run(["/usr/bin/time", "-l", a.cli, "process", str(data / f"{sid}.wav"), "--output", str(res), *extra],
                                  capture_output=True, text=True)
            elapsed += time.time() - t0
            m = re.search(r"(\d+)\s+maximum resident set size", proc.stderr)
            if m:
                peak = max(peak, int(m.group(1)) / 1048576)
            if proc.returncode != 0 or not res.exists():
                failed = (proc.stdout + proc.stderr)[-800:]
                break
            segs = []
            find_segments(json.loads(res.read_text()), segs)
            hyp = Annotation()
            for i, (s, e, spk) in enumerate(segs):
                if e > s:
                    hyp[Segment(s, e), i] = spk
            ref = load_rttm(data / f"{sid}.ref.rttm")
            d = metric(ref, hyp)
            cells.append(f"{d * 100:.0f}%({len(hyp.labels())}/{len(ref.labels())})")
        if failed:
            print(f"::warning::{name} 运行失败：{failed}")
            lines.append(f"| {name} | 失败 | — | — | — |")
        else:
            lines.append(f"| {name} | {abs(metric) * 100:.2f}% | {' '.join(cells)} | {elapsed:.0f} 秒 | {peak:.0f} MB |")
    md = "\n".join(lines) + "\n\n对比：本 App（CAM++ + 在线聚类 + 停止后重聚类）在同一数据上 15.60%，峰值约 101 MB。\n"
    print(md)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
            f.write(md)


if __name__ == "__main__":
    main()
