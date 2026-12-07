#!/usr/bin/env python3
"""对比声纹模型在 CPU（FP32）与 CPU + 神经引擎（FP16）上的结果，决定 App 能否把 CAM++ 挪到神经引擎省电。

看三件事：
  1. 声纹一致性：同一句话两种设备算出的声纹余弦相似度（≥0.99 视为一致）
  2. 说话人区分 DER 是否变差（读两次 run_bench.py 的 results.json）
  3. 推理耗时（RTF）和峰值内存

用法：python3 bench/compare_units.py --data bench/data --cpu bench/out --ane bench/out-ane
"""

import argparse
import json
import os
from pathlib import Path

import numpy as np


def load_emb(path):
    rows = []
    for line in Path(path).read_text().splitlines():
        f = line.split("\t")
        rows.append(np.array([float(x) for x in f[2].split(",")], dtype=np.float64) if len(f) > 2 and f[2] else None)
    return rows


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", default="bench/data")
    ap.add_argument("--cpu", default="bench/out")
    ap.add_argument("--ane", default="bench/out-ane")
    a = ap.parse_args()
    sessions = json.loads((Path(a.data) / "sessions.json").read_text())["sessions"]

    sims = []
    for sid in sessions:
        for x, y in zip(load_emb(Path(a.cpu) / f"{sid}.oracle.emb.tsv"), load_emb(Path(a.ane) / f"{sid}.oracle.emb.tsv")):
            if x is not None and y is not None:
                sims.append(float(x @ y / (np.linalg.norm(x) * np.linalg.norm(y) + 1e-12)))
    sims = np.array(sims)
    rc = json.loads((Path(a.cpu) / "results.json").read_text())
    ra = json.loads((Path(a.ane) / "results.json").read_text())

    def pct(v):
        return "—" if v is None else f"{v * 100:.2f}%"

    lines = [
        "## 声纹模型：CPU vs 神经引擎",
        "",
        f"同一句声纹的余弦相似度（{len(sims)} 句）：平均 {sims.mean():.4f}，最低 {sims.min():.4f}，"
        f"1% 分位 {np.percentile(sims, 1):.4f}，低于 0.99 的 {(sims < 0.99).mean() * 100:.1f}%",
        "",
        "| 设备 | DER 录音中 | DER 停止后 | 声纹 RTF | 单句最慢 | 峰值内存 |",
        "| --- | --- | --- | --- | --- | --- |",
    ]
    for name, r in (("CPU（FP32，当前 App）", rc), ("CPU + 神经引擎（FP16）", ra)):
        o = r["perf"]["oracle"]
        lines.append(f"| {name} | {pct(r['der_oracle']['collar_0.25'])} | {pct(r['der_oracle_final']['collar_0.25'])} | "
                     f"{o['rtf']:.4f} | {o['slowest_segment_ms']:.1f} ms | {o['peak_rss_mb']:.1f} MB |")
    lines += ["", "Mac 虚拟机没有神经引擎时 Core ML 会退回 CPU，两行会几乎相同；结论以 bench 日志里的「计算设备」为准。"]
    md = "\n".join(lines) + "\n"
    print(md)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
            f.write(md)


if __name__ == "__main__":
    main()
