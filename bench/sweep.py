#!/usr/bin/env python3
"""离线试验聚类算法：读 subtitle-bench 导出的每句声纹（*.oracle.emb.tsv），
用 Python 复刻 App 的在线聚类并扫参数，另外试录音结束后的整体重聚类（AHC），输出 DER 排名。

声纹只算一次（Swift 端），这里只换聚类，几秒钟就能扫几百组参数。
选出的方案要移植回 Swift，再用 run_bench.py 跑真实代码确认。

用法：python3 bench/sweep.py --data bench/data --out bench/out
"""

import argparse
import itertools
import json
import os
from pathlib import Path

import numpy as np
from pyannote.core import Annotation, Segment
from pyannote.metrics.diarization import DiarizationErrorRate

from run_bench import load_rttm


def load_emb(path):
    rows = []
    for line in Path(path).read_text().splitlines():
        f = line.split("\t")
        start, end = float(f[0]), float(f[1])
        vec = np.array([float(x) for x in f[2].split(",")], dtype=np.float32) if len(f) > 2 and f[2] else None
        rows.append((start, end, vec))
    return rows


def norm(v):
    return v / max(np.linalg.norm(v), 1e-9)


# ---------- App 的在线聚类（与 SpeakerDiarizer.swift 一致） ----------

def online(rows, same=0.7, new=0.5, merge=0.75, min_new=3, max_speakers=8, middle_rate=0.25):
    clusters = []  # dict(id, vec, seconds, weight)
    labels = [None] * len(rows)
    next_id, last = 0, None

    def update(c, emb, seconds, rate):
        added = seconds * rate
        total = max(c["weight"] + added, 1e-9)
        c["vec"] = norm(c["vec"] * (c["weight"] / total) + emb * (added / total))
        c["seconds"] += seconds
        c["weight"] = min(c["weight"] + added, 120)

    for i, (s, e, emb) in enumerate(rows):
        seconds = e - s + 0.3
        if emb is None:
            labels[i] = last
            continue
        w = min(seconds, 10)
        scores = [(k, float(c["vec"] @ emb)) for k, c in enumerate(clusters)]
        best = max(scores, key=lambda x: x[1]) if scores else None
        if best and best[1] >= same:
            k = best[0]
            update(clusters[k], emb, w, 1)
        elif best is None or (best[1] < new and seconds >= min_new and len(clusters) < max_speakers):
            clusters.append({"id": next_id, "vec": emb.copy(), "seconds": w, "weight": w})
            next_id += 1
            k = len(clusters) - 1
        else:
            k = best[0]
            update(clusters[k], emb, w, middle_rate)
        speaker = clusters[k]["id"]
        # 合并相近的说话人
        mapping = {}
        a = 0
        while a < len(clusters):
            b = a + 1
            while b < len(clusters):
                if float(clusters[a]["vec"] @ clusters[b]["vec"]) >= merge:
                    absorbed = clusters.pop(b)
                    update(clusters[a], absorbed["vec"], absorbed["seconds"], absorbed["weight"] / max(absorbed["seconds"], 1e-9))
                    mapping[absorbed["id"]] = clusters[a]["id"]
                    for f_, t_ in list(mapping.items()):
                        if t_ == absorbed["id"]:
                            mapping[f_] = clusters[a]["id"]
                else:
                    b += 1
            a += 1
        if mapping:
            labels = [mapping.get(x, x) if x is not None else None for x in labels]
            speaker = mapping.get(speaker, speaker)
        labels[i] = speaker
        last = speaker
    return labels


# ---------- 录音结束后整体重聚类 ----------

def ahc(rows, threshold=0.5, min_cluster_seconds=0.0, min_cluster_ratio=None):
    """平均链接层次聚类（余弦相似度），相似度低于阈值停止合并。
    短于 min_cluster_seconds 的小簇并入最像的大簇。"""
    idx = [i for i, r in enumerate(rows) if r[2] is not None]
    if not idx:
        return [None] * len(rows)
    X = np.stack([rows[i][2] for i in idx])
    dur = np.array([rows[i][1] - rows[i][0] for i in idx])
    clusters = [[j] for j in range(len(idx))]
    sim = X @ X.T
    np.fill_diagonal(sim, -np.inf)
    # 簇间平均相似度矩阵
    C = sim.copy()
    size = np.ones(len(clusters))
    alive = np.ones(len(clusters), bool)
    while alive.sum() > 1:
        M = np.where(alive[:, None] & alive[None, :], C, -np.inf)
        a, b = np.unravel_index(np.argmax(M), M.shape)
        if M[a, b] < threshold:
            break
        # 合并 b 进 a（加权平均更新）
        C[a, :] = (C[a, :] * size[a] + C[b, :] * size[b]) / (size[a] + size[b])
        C[:, a] = C[a, :]
        C[a, a] = -np.inf
        size[a] += size[b]
        clusters[a] += clusters[b]
        alive[b] = False
        C[b, :] = -np.inf
        C[:, b] = -np.inf
    groups = [clusters[k] for k in np.flatnonzero(alive)]
    if min_cluster_ratio is not None:
        # 小簇门槛随录音长短缩放：短录音里说话少的人也能保留
        min_cluster_seconds = min(min_cluster_seconds, min_cluster_ratio * dur.sum())
    if min_cluster_seconds > 0 and len(groups) > 1:
        big = [g for g in groups if dur[g].sum() >= min_cluster_seconds] or [max(groups, key=lambda g: dur[g].sum())]
        small = [g for g in groups if not any(g is b for b in big)]
        cents = [norm(X[g].T @ dur[g]) for g in big]
        for g in small:
            for j in g:
                k = int(np.argmax([c @ X[j] for c in cents]))
                big[k].append(j)
        groups = big
    lab = {}
    for k, g in enumerate(groups):
        for j in g:
            lab[idx[j]] = k
    labels, last = [], None
    for i in range(len(rows)):
        if i in lab:
            last = lab[i]
        labels.append(lab.get(i, last))
    return labels


# ---------- 打分 ----------

def to_annotation(rows, labels):
    ann = Annotation()
    for i, ((s, e, _), l) in enumerate(zip(rows, labels)):
        ann[Segment(s, e), i] = f"spk{l}" if l is not None else "unknown"
    return ann


def score(sessions, method, **kw):
    metric = DiarizationErrorRate(collar=0.25, skip_overlap=False)
    per = {}
    for sid, (rows, ref) in sessions.items():
        labels = method(rows, **kw)
        hyp = to_annotation(rows, labels)
        per[sid] = (metric(ref, hyp), len({l for l in labels if l is not None}), len(ref.labels()))
    return abs(metric), per


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", default="bench/data")
    ap.add_argument("--out", default="bench/out")
    a = ap.parse_args()
    meta = json.loads((Path(a.data) / "sessions.json").read_text())
    sessions = {sid: (load_emb(Path(a.out) / f"{sid}.oracle.emb.tsv"), load_rttm(Path(a.data) / f"{sid}.ref.rttm"))
                for sid in meta["sessions"]}

    results = []
    base, base_per = score(sessions, online)
    results.append(("online 现行参数", base, base_per))
    for same, new, merge, min_new in itertools.product([0.5, 0.6, 0.65, 0.7], [0.32, 0.4, 0.5, 0.6], [0.7, 0.75, 0.8, 0.85], [1.2, 3, 5]):
        if new > same or merge < same:
            continue
        d, per = score(sessions, online, same=same, new=new, merge=merge, min_new=min_new)
        results.append((f"online same={same} new={new} merge={merge} min_new={min_new}s", d, per))
    for t, m in itertools.product([0.2, 0.3, 0.35, 0.4, 0.45, 0.5, 0.55, 0.6, 0.7], [0, 10, 20, 40]):
        d, per = score(sessions, ahc, threshold=t, min_cluster_seconds=m)
        results.append((f"ahc threshold={t} min_cluster={m}s", d, per))
    for t, m, r in itertools.product([0.45, 0.5, 0.55], [30, 40, 60], [0.05, 0.07, 0.1]):
        d, per = score(sessions, ahc, threshold=t, min_cluster_seconds=m, min_cluster_ratio=r)
        results.append((f"ahc threshold={t} min_cluster=min({m}s, {r:.0%} 语音)", d, per))

    def count_error(per):
        return sum(abs(v[1] - v[2]) for v in per.values()) / len(per)

    results.sort(key=lambda r: r[1])
    by_count = sorted([r for r in results if r[0].startswith("online")], key=lambda r: (count_error(r[2]), r[1]))[:8]
    lines = ["## 聚类扫参（参考切句，collar 0.25 s，含重叠）", "",
             f"现行在线聚类：DER {base * 100:.2f}%（应与 run_bench 的 oracle 结果一致，用来验证 Python 复刻）", "",
             "| 排名 | 方案 | DER | 人数误差 | 各场 DER（识别/实际人数） |", "| --- | --- | --- | --- | --- |"]
    for rank, (name, d, per) in enumerate(results[:25], 1):
        cells = " ".join(f"{v[0] * 100:.0f}%({v[1]}/{v[2]})" for v in per.values())
        lines.append(f"| {rank} | {name} | {d * 100:.2f}% | {count_error(per):.2f} | {cells} |")
    lines += ["", "### 在线聚类：人数最准的参数（录音中实时显示用）", "",
              "| 方案 | DER | 人数误差 | 各场 DER（识别/实际人数） |", "| --- | --- | --- | --- |"]
    for name, d, per in by_count:
        cells = " ".join(f"{v[0] * 100:.0f}%({v[1]}/{v[2]})" for v in per.values())
        lines.append(f"| {name} | {d * 100:.2f}% | {count_error(per):.2f} | {cells} |")
    # 短录音：只取前 3 分钟（模拟日常短会/聊天），看小簇门槛会不会把说话少的人吞掉
    short = {}
    for sid, (rows, ref) in sessions.items():
        cut = [r for r in rows if r[1] <= 180]
        if cut:
            short[sid] = (cut, ref.crop(Segment(0, 180)))
    candidates = [
        ("旧 0.4 / 20s", dict(threshold=0.4, min_cluster_seconds=20)),
        ("0.5 / 40s", dict(threshold=0.5, min_cluster_seconds=40)),
        ("0.5 / min(40s, 5%)", dict(threshold=0.5, min_cluster_seconds=40, min_cluster_ratio=0.05)),
        ("0.5 / min(40s, 7%)", dict(threshold=0.5, min_cluster_seconds=40, min_cluster_ratio=0.07)),
        ("现行 0.5 / min(40s, 10%)", dict(threshold=0.5, min_cluster_seconds=40, min_cluster_ratio=0.1)),
        ("0.5 / min(60s, 7%)", dict(threshold=0.5, min_cluster_seconds=60, min_cluster_ratio=0.07)),
    ]
    lines += ["", "### 短录音（每场前 3 分钟）", "",
              "| 方案 | DER | 人数误差 | 各场 DER（识别/实际人数） |", "| --- | --- | --- | --- |"]
    for name, kw in candidates:
        d, per = score(short, ahc, **kw)
        cells = " ".join(f"{v[0] * 100:.0f}%({v[1]}/{v[2]})" for v in per.values())
        lines.append(f"| {name} | {d * 100:.2f}% | {count_error(per):.2f} | {cells} |")
    best_online = next(r for r in results if r[0].startswith("online"))
    best_ahc = next(r for r in results if r[0].startswith("ahc"))
    lines += ["", f"最佳在线：{best_online[0]} → {best_online[1] * 100:.2f}%",
              f"最佳整体重聚类：{best_ahc[0]} → {best_ahc[1] * 100:.2f}%", ""]
    md = "\n".join(lines) + "\n"
    print(md)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
            f.write(md)


if __name__ == "__main__":
    main()
