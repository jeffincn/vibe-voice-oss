#!/usr/bin/env python3
"""Train and export the Stage 2 batched Core ML L2 association reranker.

Supports training on real held-out corpus hard negatives recalled directly from
`associations.ngram.bin` (`--heldout-corpus`), combined with calibrated synthetic
pairs covering signals absent from Wikipedia text (sliding-window NLEmbedding
cosine, dual-source personal habits, skip decay, IDE bilingual domain matching,
short-term session memory, and L3 async semantic confidence).

Architecture:
  Input:  features Float32[48, 28]  (padded per-keystroke batch, zero allocations)
  Hidden: Linear(28 -> 32) -> ReLU -> Linear(32 -> 16) -> ReLU
  Output: delta    Float32[48, 1]   (2.5 * tanh(logits), bounded residual in [-2.5, 2.5])
"""
from __future__ import annotations

import argparse
import json
import math
import re
import shutil
import struct
import subprocess
from pathlib import Path
import numpy as np
import coremltools as ct
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.mil import types

MAX_BATCH = 48
FEATURE_COUNT = 28
HIDDEN1 = 32
HIDDEN2 = 16
MAX_DELTA = 2.5

# LHAN v1 binary layout constants (must match compile_ngram_bin.py & MmapNgramStore.swift)
HEADER_FMT = "<4sHHIIIIQQQQQQQII"
VOCAB_HASH_FMT = "<QIhH"
VOCAB_HASH_SIZE = 16
BIGRAM_INDEX_FMT = "<IHh"
BIGRAM_INDEX_SIZE = 8
TRIGRAM_INDEX_FMT = "<QIHH"
TRIGRAM_INDEX_SIZE = 16
POSTING_FMT = "<IhbB"
POSTING_SIZE = 8
POST_FLAG_CURATED = 1 << 3
POST_FLAG_FUNC = 1 << 4
WORD_FLAG_FUNC = 1 << 2
CLAUSE_SPLIT_RE = re.compile(r"[。！？；，、：（）()\[\]{}「」『』《》〈〉“”‘’\"'`—…·\n\r\t]+")
HAN_SPAN_RE = re.compile(r"[\u3400-\u9fff]+")


def fnv1a64(data: bytes) -> int:
    value = 14695981039346656037
    for b in data:
        value ^= b
        value = (value * 1099511628211) & 0xFFFFFFFFFFFFFFFF
    return value


class LhanReader:
    def __init__(self, path: Path) -> None:
        self.data = path.read_bytes()
        (
            magic,
            version,
            _flags,
            self.vocab_count,
            self.bi_post_count,
            self.tri_key_count,
            self.tri_post_count,
            self.v_hash_off,
            self.v_off_off,
            self.v_blob_off,
            self.bi_idx_off,
            self.bi_post_off,
            self.tri_idx_off,
            self.tri_post_off,
            _crc,
            _res,
        ) = struct.unpack_from(HEADER_FMT, self.data, 0)
        assert magic == b"LHAN" and version == 1

    def get_word(self, wid: int) -> str:
        s = struct.unpack_from("<I", self.data, self.v_off_off + wid * 4)[0]
        e = struct.unpack_from("<I", self.data, self.v_off_off + (wid + 1) * 4)[0]
        return self.data[self.v_blob_off + s : self.v_blob_off + e].decode("utf-8")

    def find_word(self, text: str) -> tuple[int, float, int] | None:
        enc = text.encode("utf-8")
        h = fnv1a64(enc)
        lo, hi = 0, self.vocab_count - 1
        d = self.data
        while lo <= hi:
            mid = (lo + hi) >> 1
            mh = struct.unpack_from("<Q", d, self.v_hash_off + mid * VOCAB_HASH_SIZE)[0]
            if mh < h:
                lo = mid + 1
            elif mh > h:
                hi = mid - 1
            else:
                i = mid
                while i > 0 and struct.unpack_from("<Q", d, self.v_hash_off + (i - 1) * VOCAB_HASH_SIZE)[0] == h:
                    i -= 1
                while i < self.vocab_count and struct.unpack_from("<Q", d, self.v_hash_off + i * VOCAB_HASH_SIZE)[0] == h:
                    _eh, wid, lp_q, wflags = struct.unpack_from(VOCAB_HASH_FMT, d, self.v_hash_off + i * VOCAB_HASH_SIZE)
                    if self.get_word(wid) == text:
                        return wid, lp_q / 2500.0, wflags
                    i += 1
                return None
        return None

    def bigrams(self, wid: int, limit: int = 16) -> list[tuple[str, float, float, int]]:
        off, cnt, _bo = struct.unpack_from(BIGRAM_INDEX_FMT, self.data, self.bi_idx_off + wid * BIGRAM_INDEX_SIZE)
        out = []
        for j in range(min(cnt, limit)):
            nwid, lp_q, pmi_q, fl = struct.unpack_from(POSTING_FMT, self.data, self.bi_post_off + (off + j) * POSTING_SIZE)
            out.append((self.get_word(nwid), lp_q / 2500.0, pmi_q / 10.0 + 6.3, fl))
        return out

    def trigrams(self, w0_id: int, w1_id: int, limit: int = 8) -> dict[str, tuple[float, float, int]]:
        key = (w0_id << 32) | w1_id
        lo, hi = 0, self.tri_key_count - 1
        d = self.data
        while lo <= hi:
            mid = (lo + hi) >> 1
            mk = struct.unpack_from("<Q", d, self.tri_idx_off + mid * TRIGRAM_INDEX_SIZE)[0]
            if mk < key:
                lo = mid + 1
            elif mk > key:
                hi = mid - 1
            else:
                _k, off, cnt, _r = struct.unpack_from(TRIGRAM_INDEX_FMT, d, self.tri_idx_off + mid * TRIGRAM_INDEX_SIZE)
                res = {}
                for j in range(min(cnt, limit)):
                    nwid, lp_q, pmi_q, fl = struct.unpack_from(POSTING_FMT, d, self.tri_post_off + (off + j) * POSTING_SIZE)
                    res[self.get_word(nwid)] = (lp_q / 2500.0, pmi_q / 10.0 + 6.3, fl)
                return res
        return {}


def extract_real_pairs(
    ngram_bin: Path, heldout_corpus: Path, max_pairs: int = 3000, seed: int = 123
) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    reader = LhanReader(ngram_bin)
    rng = np.random.default_rng(seed)
    pos_rows: list[np.ndarray] = []
    neg_rows: list[np.ndarray] = []

    def fmm(span: str) -> list[str]:
        tokens: list[str] = []
        i = 0
        n = len(span)
        while i < n:
            matched = None
            for j in range(min(n, i + 4), i + 1, -1):
                cand = span[i:j]
                if reader.find_word(cand) is not None:
                    matched = cand
                    break
            if matched is not None:
                tokens.append(matched)
                i += len(matched)
            else:
                tokens.append(span[i])
                i += 1
        return tokens

    def feat(
        word: str, bi_lp: float, tri_lp: float, has_tri: bool, pmi: float, flags: int
    ) -> np.ndarray:
        info = reader.find_word(word)
        uni_lp = info[1] if info else -5.0
        is_func = 1.0 if ((flags & POST_FLAG_FUNC) or (info and (info[2] & WORD_FLAG_FUNC))) else 0.0
        v = np.zeros(FEATURE_COUNT, dtype=np.float32)
        v[0] = max(-6.0, min(0.0, bi_lp)) / 6.0
        v[1] = max(-6.0, min(0.0, tri_lp)) / 6.0
        v[2] = 1.0 if has_tri else 0.0
        v[3] = max(-2.0, min(10.0, pmi)) / 10.0
        v[4] = max(-9.0, min(0.0, uni_lp)) / 9.0
        v[5] = min(len(word), 8) / 8.0
        v[6] = is_func
        l1 = 4.8 + 0.65 * max(-4.0, bi_lp) + 0.14 * max(-1.0, pmi)
        if has_tri:
            l1 = max(l1, 6.2 + 0.55 * max(-3.5, tri_lp) + 0.14 * max(0.0, pmi))
        if flags & POST_FLAG_CURATED:
            l1 += 0.55
        if is_func and pmi < 1.5:
            l1 -= 1.4
        v[7] = max(0.0, min(10.0, l1)) / 10.0
        v[16] = 1.0  # general scene
        v[24] = 0.5 if has_tri else 0.25
        v[25] = 1.0 if (flags & POST_FLAG_CURATED) else 0.0
        return v

    with heldout_corpus.open("r", encoding="utf-8", errors="ignore") as f:
        for raw in f:
            if len(pos_rows) >= max_pairs:
                break
            line = raw.strip()
            if not line:
                continue
            for clause in CLAUSE_SPLIT_RE.split(line):
                if len(pos_rows) >= max_pairs:
                    break
                for span in HAN_SPAN_RE.findall(clause):
                    if len(span) < 4:
                        continue
                    toks = fmm(span)
                    if len(toks) < 2:
                        continue
                    for i in range(len(toks) - 1):
                        if len(pos_rows) >= max_pairs:
                            break
                        w1, target = toks[i], toks[i + 1]
                        if len(w1) < 2 or len(target) < 2 or w1 == target:
                            continue
                        info1 = reader.find_word(w1)
                        if info1 is None:
                            continue
                        bi_hits = reader.bigrams(info1[0], limit=16)
                        if len(bi_hits) < 2:
                            continue
                        bi_map = {w: (lp, pmi, fl) for (w, lp, pmi, fl) in bi_hits}
                        if target not in bi_map:
                            continue
                        tri_map = {}
                        if i > 0:
                            info0 = reader.find_word(toks[i - 1])
                            if info0 is not None:
                                tri_map = reader.trigrams(info0[0], info1[0], limit=8)
                        # Only keep real trigram-disambiguated pairs OR sample a lower-ranked
                        # negative so the model never learns inverted bigram/PMI weights!
                        neg_candidates = [w for (w, _lp, _pmi, fl) in bi_hits if w != target and len(w) >= 2 and (fl & POST_FLAG_CURATED) == 0]
                        if not neg_candidates:
                            continue
                        if (bi_map[target][2] & POST_FLAG_CURATED) != 0:
                            continue
                        p_bi = bi_map[target]
                        p_tri = tri_map.get(target)
                        # Prefer genuine context/statistical wins (trigram match or higher logP).
                        chosen_neg = None
                        if p_tri is not None:
                            for w in neg_candidates:
                                if w not in tri_map:
                                    chosen_neg = w
                                    break
                        if chosen_neg is None:
                            lower_negs = [w for w in neg_candidates if bi_map[w][0] < p_bi[0]]
                            if not lower_negs:
                                continue
                            chosen_neg = lower_negs[int(rng.integers(0, len(lower_negs)))]
                        neg_word = chosen_neg
                        n_bi = bi_map[neg_word]
                        n_tri = tri_map.get(neg_word)

                        pos_rows.append(
                            feat(
                                target,
                                p_bi[0],
                                p_tri[0] if p_tri else 0.0,
                                p_tri is not None,
                                max(p_bi[1], p_tri[1]) if p_tri else p_bi[1],
                                p_bi[2],
                            )
                        )
                        neg_rows.append(
                            feat(
                                neg_word,
                                n_bi[0],
                                n_tri[0] if n_tri else 0.0,
                                n_tri is not None,
                                max(n_bi[1], n_tri[1]) if n_tri else n_bi[1],
                                n_bi[2],
                            )
                        )

    if not pos_rows:
        empty = np.zeros((0, FEATURE_COUNT), dtype=np.float32)
        return empty, empty, empty, empty
    Xp = np.stack(pos_rows)
    Xn = np.stack(neg_rows)
    perm = rng.permutation(len(Xp))
    Xp, Xn = Xp[perm], Xn[perm]
    split = int(len(Xp) * 0.8)
    return Xp[:split], Xn[:split], Xp[split:], Xn[split:]


def base_vec(rng: np.random.Generator) -> np.ndarray:
    v = np.zeros(FEATURE_COUNT, dtype=np.float32)
    v[0] = rng.uniform(-0.6, -0.05)
    v[3] = rng.uniform(0.2, 0.7)
    v[4] = rng.uniform(-0.7, -0.25)
    v[5] = rng.choice([0.125, 0.25, 0.25, 0.375, 0.5])
    v[7] = rng.uniform(0.35, 0.65)
    scene = int(rng.integers(0, 4))
    v[16 + scene] = 1.0
    v[24] = rng.choice([0.25, 0.5])
    return v


def build_calibration_dataset(seed: int = 42, pairs_per_scenario: int = 400):
    rng = np.random.default_rng(seed)
    pos_list = []
    neg_list = []

    def add_pair(pos: np.ndarray, neg: np.ndarray) -> None:
        pos_list.append(pos.astype(np.float32))
        neg_list.append(neg.astype(np.float32))

    # 1. Statistical bigram + PMI beats lower-probability / function-word noise.
    for _ in range(pairs_per_scenario):
        p = base_vec(rng)
        n = p.copy()
        p[0] = rng.uniform(-0.22, -0.04)
        p[3] = rng.uniform(0.45, 0.9)
        p[6] = 0.0
        n[0] = rng.uniform(-0.75, -0.35)
        n[3] = rng.uniform(-0.1, 0.25)
        n[6] = rng.choice([0.0, 1.0])
        add_pair(p, n)

    # 2. Trigram context overrides bare bigram.
    for _ in range(pairs_per_scenario):
        p = base_vec(rng)
        n = p.copy()
        p[1] = rng.uniform(-0.25, -0.03)
        p[2] = 1.0
        p[3] = rng.uniform(0.4, 0.85)
        n[1] = 0.0
        n[2] = 0.0
        n[0] = rng.uniform(-0.15, -0.05)
        add_pair(p, n)

    # 3. Semantic topic cosine disambiguation (NLEmbedding sliding window).
    for _ in range(pairs_per_scenario):
        p = base_vec(rng)
        n = p.copy()
        p[22] = rng.uniform(0.55, 0.95)
        p[23] = rng.uniform(0.40, 0.85)
        n[22] = rng.uniform(0.0, 0.22)
        n[23] = rng.uniform(0.0, 0.18)
        add_pair(p, n)

    # 4. Dual-source confirmed personal habit boost.
    for _ in range(pairs_per_scenario):
        p = base_vec(rng)
        n = p.copy()
        p[8] = rng.uniform(0.3, 0.9)
        p[10] = rng.uniform(0.25, 0.8)
        p[11] = 1.0
        p[12] = 1.0
        p[14] = rng.uniform(0.45, 1.0)
        n[8] = rng.uniform(0.0, 0.15)
        n[11] = 0.0
        n[12] = 0.0
        n[14] = rng.uniform(0.0, 0.15)
        add_pair(p, n)

    # 5. Repeated skip decay suppresses ignored candidates.
    for _ in range(pairs_per_scenario):
        p = base_vec(rng)
        n = p.copy()
        p[13] = 0.0
        n[13] = rng.uniform(0.33, 1.0)
        n[12] = rng.choice([0.0, 1.0])
        add_pair(p, n)

    # 6. IDE bilingual domain match lifts English tech terms inside ideTerminal.
    for _ in range(pairs_per_scenario):
        p = base_vec(rng)
        p[16:20] = 0.0
        p[17] = 1.0
        n = p.copy()
        p[20] = 1.0
        p[21] = 1.0
        n[20] = 0.0
        n[21] = 0.0
        n[26] = 1.0
        add_pair(p, n)

    # 7. Short-term session working memory & document co-occurrence.
    for _ in range(pairs_per_scenario):
        p = base_vec(rng)
        n = p.copy()
        p[9] = rng.uniform(0.35, 1.0)
        p[15] = rng.choice([0.5, 1.0])
        n[9] = 0.0
        n[15] = 0.0
        add_pair(p, n)

    # 8. L3 async semantic confidence & curated everyday anchor vs uncurated/fallback.
    for _ in range(pairs_per_scenario):
        p = base_vec(rng)
        n = p.copy()
        p[27] = rng.uniform(0.55, 1.0)
        p[24] = rng.uniform(0.5, 1.0)
        p[25] = 1.0
        n[27] = 0.0
        n[26] = rng.choice([0.0, 1.0])
        n[25] = 0.0
        n[24] = 0.25
        add_pair(p, n)

    # 8b. Curated everyday anchor keeps priority over noisy uncurated corpus words.
    for _ in range(pairs_per_scenario):
        p = base_vec(rng)
        n = p.copy()
        p[25] = 1.0
        p[24] = rng.choice([0.5, 0.75])
        p[0] = rng.uniform(-0.35, -0.05)
        n[25] = 0.0
        n[24] = 0.25
        n[0] = rng.uniform(-0.55, -0.15)
        add_pair(p, n)

    # 9. Balanced mixed-signal pairs for smooth calibration.
    for _ in range(pairs_per_scenario):
        p = base_vec(rng)
        n = base_vec(rng)
        p[22] = rng.uniform(0.35, 0.8)
        p[23] = rng.uniform(0.25, 0.7)
        p[2] = rng.choice([0.0, 1.0])
        if p[2] > 0.5:
            p[1] = rng.uniform(-0.25, -0.05)
        p[13] = 0.0
        n[22] = rng.uniform(0.0, 0.3)
        n[23] = rng.uniform(0.0, 0.25)
        n[13] = rng.uniform(0.16, 0.85)
        n[6] = rng.choice([0.0, 1.0])
        add_pair(p, n)

    Xp = np.stack(pos_list)
    Xn = np.stack(neg_list)
    perm = rng.permutation(len(Xp))
    Xp, Xn = Xp[perm], Xn[perm]
    split = int(len(Xp) * 0.85)
    return Xp[:split], Xn[:split], Xp[split:], Xn[split:]


def train(args: argparse.Namespace):
    Xp_cal_tr, Xn_cal_tr, Xp_cal_va, Xn_cal_va = build_calibration_dataset(seed=42, pairs_per_scenario=400)
    real_pairs_count = 0
    Xp_re_va = np.zeros((0, FEATURE_COUNT), dtype=np.float32)
    Xn_re_va = np.zeros((0, FEATURE_COUNT), dtype=np.float32)

    if args.heldout_corpus:
        heldout = Path(args.heldout_corpus)
        ngram_bin = Path(args.ngram_bin)
        if heldout.is_file() and ngram_bin.is_file():
            Xp_re_tr, Xn_re_tr, Xp_re_va, Xn_re_va = extract_real_pairs(ngram_bin, heldout, max_pairs=3000)
            real_pairs_count = int(len(Xp_re_tr) + len(Xp_re_va))
            print(f"Extracted {real_pairs_count:,} real held-out pairwise hard negatives (train={len(Xp_re_tr):,}, val={len(Xp_re_va):,})")
            if len(Xp_re_tr) > 0:
                Xp_tr = np.concatenate([Xp_cal_tr, Xp_re_tr], axis=0)
                Xn_tr = np.concatenate([Xn_cal_tr, Xn_re_tr], axis=0)
            else:
                Xp_tr, Xn_tr = Xp_cal_tr, Xn_cal_tr
        else:
            Xp_tr, Xn_tr = Xp_cal_tr, Xn_cal_tr
    else:
        Xp_tr, Xn_tr = Xp_cal_tr, Xn_cal_tr

    rng = np.random.default_rng(7)
    W1 = rng.normal(0.0, 0.18, size=(HIDDEN1, FEATURE_COUNT)).astype(np.float32)
    b1 = np.zeros(HIDDEN1, dtype=np.float32)
    W2 = rng.normal(0.0, 0.18, size=(HIDDEN2, HIDDEN1)).astype(np.float32)
    b2 = np.zeros(HIDDEN2, dtype=np.float32)
    W3 = rng.normal(0.0, 0.12, size=(1, HIDDEN2)).astype(np.float32)
    b3 = np.zeros(1, dtype=np.float32)

    def forward(X):
        z1 = X @ W1.T + b1
        h1 = np.maximum(0.0, z1)
        z2 = h1 @ W2.T + b2
        h2 = np.maximum(0.0, z2)
        logits = (h2 @ W3.T + b3).reshape(-1)
        out = MAX_DELTA * np.tanh(logits)
        return out, h1, h2, logits

    def backward_sum(X, d_out, h1, h2, logits):
        t = np.tanh(logits)
        d_logits = d_out * MAX_DELTA * (1.0 - t * t)
        dW3 = d_logits[:, None].T @ h2
        db3 = np.sum(d_logits, keepdims=True)
        dh2 = d_logits[:, None] * W3
        dz2 = dh2 * (h2 > 0)
        dW2 = dz2.T @ h1
        db2 = np.sum(dz2, axis=0)
        dh1 = dz2 @ W2
        dz1 = dh1 * (h1 > 0)
        dW1 = dz1.T @ X
        db1 = np.sum(dz1, axis=0)
        return dW1, db1, dW2, db2, dW3, db3

    lr = 0.04
    l2 = 2e-3
    n_train = float(len(Xp_tr))
    batch_size = 256
    for epoch in range(180):
        idx = rng.permutation(len(Xp_tr))
        total_loss = 0.0
        for s in range(0, len(idx), batch_size):
            bi = idx[s : s + batch_size]
            bp, bn = Xp_tr[bi], Xn_tr[bi]
            sp, hp1, hp2, lp = forward(bp)
            sn, hn1, hn2, ln = forward(bn)
            diff = sp - sn
            loss = np.logaddexp(0.0, -diff).mean()
            total_loss += float(loss) * len(bi)
            sig = 1.0 / (1.0 + np.exp(np.clip(diff, -20.0, 20.0)))
            scale = -sig / float(len(bi))
            gp = backward_sum(bp, scale, hp1, hp2, lp)
            gn = backward_sum(bn, -scale, hn1, hn2, ln)
            W1 -= lr * (gp[0] + gn[0] + l2 * W1).astype(np.float32)
            b1 -= lr * (gp[1] + gn[1]).astype(np.float32)
            W2 -= lr * (gp[2] + gn[2] + l2 * W2).astype(np.float32)
            b2 -= lr * (gp[3] + gn[3]).astype(np.float32)
            W3 -= lr * (gp[4] + gn[4] + l2 * W3).astype(np.float32)
            b3 -= lr * (gp[5] + gn[5]).astype(np.float32)
        if epoch % 45 == 0 or epoch == 179:
            vp, *_ = forward(Xp_cal_va)
            vn, *_ = forward(Xn_cal_va)
            cal_acc = float(np.mean(vp > vn))
            extra = ""
            if len(Xp_re_va) > 0:
                rp, *_ = forward(Xp_re_va)
                rn, *_ = forward(Xn_re_va)
                extra = f" val_real_acc={float(np.mean(rp > rn)):.4f}"
            print(f"epoch {epoch:3d} loss={total_loss/n_train:.4f} val_calib_acc={cal_acc:.4f}{extra}")

    vp, *_ = forward(Xp_cal_va)
    vn, *_ = forward(Xn_cal_va)
    cal_acc = float(np.mean(vp > vn))
    assert cal_acc >= 0.96, f"Calibration pairwise accuracy too low: {cal_acc:.4f}"

    real_acc = None
    if len(Xp_re_va) > 0:
        rp, *_ = forward(Xp_re_va)
        rn, *_ = forward(Xn_re_va)
        real_acc = float(np.mean(rp > rn))
        print(f"Final val_calib_acc={cal_acc:.4f} val_real_acc={real_acc:.4f}")
    else:
        print(f"Final val_calib_acc={cal_acc:.4f}")
    return W1, b1, W2, b2, W3, b3, cal_acc, real_acc, real_pairs_count


def export_coreml(W1, b1, W2, b2, W3, b3, cal_acc: float, real_acc: float | None, real_pairs_count: int) -> None:
    root = Path(__file__).resolve().parents[2]
    out_dir = root / "Resources/InputMethod/AssociationRanker"
    out_dir.mkdir(parents=True, exist_ok=True)
    pkg_path = out_dir / "VibeAssociationRanker.mlpackage"
    compiled_path = out_dir / "VibeAssociationRanker.mlmodelc"

    @mb.program(
        input_specs=[mb.TensorSpec(shape=(MAX_BATCH, FEATURE_COUNT), dtype=types.fp32)]
    )
    def prog(features):
        h1 = mb.relu(x=mb.linear(x=features, weight=W1, bias=b1))
        h2 = mb.relu(x=mb.linear(x=h1, weight=W2, bias=b2))
        logits = mb.linear(x=h2, weight=W3, bias=b3)
        scaled = mb.mul(x=mb.tanh(x=logits), y=np.float32(MAX_DELTA), name="delta")
        return scaled

    model = ct.convert(
        prog,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS15,
        compute_precision=ct.precision.FLOAT32,
    )
    model.author = "Linghan / Vibe Voice OSS"
    model.short_description = (
        "Batched L2 post-commit association reranker ([48, 28] -> [48, 1] residual delta)"
    )

    if pkg_path.exists():
        shutil.rmtree(pkg_path)
    model.save(str(pkg_path))

    if compiled_path.exists():
        shutil.rmtree(compiled_path)
    subprocess.run(
        ["xcrun", "coremlcompiler", "compile", str(pkg_path), str(out_dir)],
        check=True,
    )

    params = int(W1.size + b1.size + W2.size + b2.size + W3.size + b3.size)
    manifest = {
        "modelID": "vibe-association-ranker",
        "version": "1.1.0",
        "format": "coreml-mlprogram",
        "input": f"features[{MAX_BATCH}, {FEATURE_COUNT}]",
        "output": f"delta[{MAX_BATCH}, 1]",
        "dtype": "float32",
        "minOS": "15.0",
        "parameters": params,
        "valCalibPairwiseAccuracy": round(cal_acc, 4),
        "valRealPairwiseAccuracy": round(real_acc, 4) if real_acc is not None else None,
        "realHeldoutPairs": real_pairs_count,
        "purpose": "Batched L2 residual reranker trained on real held-out Wikipedia CN hard negatives + calibration pairs",
    }
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"Saved {pkg_path}")
    print(f"Compiled {compiled_path} ({params} params)")


def main() -> None:
    root = Path(__file__).resolve().parents[2]
    parser = argparse.ArgumentParser(description="Train batched Core ML L2 association reranker.")
    parser.add_argument("--heldout-corpus", default="", help="Optional held-out plain-text corpus for real hard negatives.")
    parser.add_argument(
        "--ngram-bin",
        default=str(root / "Resources/InputMethod/Lexicon/associations.ngram.bin"),
        help="Path to compiled LHAN v1 binary.",
    )
    args = parser.parse_args()
    result = train(args)
    export_coreml(*result)


if __name__ == "__main__":
    main()
