#!/usr/bin/env python3
"""Train and export the Scheme 2A fixed-shape Core ML Tiny Association LM.

This model strictly scores candidate next words and emits a compact topic vector;
it never generates free text. All tensor shapes are static (no dynamic shape
jitter) so Core ML can keep the graph pinned on ANE/NPU:

  Inputs:
    context_ids   Int32[1, 8]   (left-padded token IDs; <PAD>=0, <UNK>=1)
    candidate_ids Int32[1, 16]  (padded candidate token IDs)
  Outputs:
    scores        Float32[1, 16] (unnormalized next-word compatibility logits)
    topic_vec     Float32[1, 64] (L2-normalized context representation)

Data source:
  Reads `Resources/InputMethod/Lexicon/associations.ngram.bin` (LHAN v1) to
  build the compact vocabulary (`vocab.json`, up to `--vocab-size` tokens) and
  extract positive (context -> next_word) pairs plus frequency-weighted hard
  negatives. Optionally enriches training pairs with `--train-corpus` plain text.

Prerequisites:
  pip install numpy torch 'coremltools>=8'
"""
from __future__ import annotations

import argparse
import json
import math
import random
import re
import shutil
import struct
import subprocess
import sys
from pathlib import Path

CONTEXT_LEN = 8
CANDIDATE_BATCH = 16
EMBED_DIM = 64
PAD_ID = 0
UNK_ID = 1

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
WORD_FLAG_FUNC = 1 << 2
POST_FLAG_FUNC = 1 << 4
CLAUSE_SPLIT_RE = re.compile(r"[。！？；，、：（）()\[\]{}「」『』《》〈〉“”‘’\"'`—…·\n\r\t]+")
HAN_RE = re.compile(r"^[\u3400-\u9fff]{2,4}$")


def read_lhan_vocab_and_pairs(path: Path, max_vocab: int) -> tuple[list[str], list[tuple[list[int], int]]]:
    data = path.read_bytes()
    header_size = struct.calcsize(HEADER_FMT)
    (
        magic,
        version,
        _flags,
        vocab_count,
        _bi_post_count,
        tri_key_count,
        _tri_post_count,
        _v_hash_off,
        v_off_off,
        v_blob_off,
        bi_idx_off,
        bi_post_off,
        tri_idx_off,
        tri_post_off,
        _crc,
        _res,
    ) = struct.unpack_from(HEADER_FMT, data, 0)
    if magic != b"LHAN" or version != 1:
        raise ValueError(f"Unsupported ngram binary format: magic={magic!r}, version={version}")
    assert header_size <= len(data)

    words: list[str] = []
    for i in range(vocab_count):
        s_off = struct.unpack_from("<I", data, v_off_off + i * 4)[0]
        e_off = struct.unpack_from("<I", data, v_off_off + (i + 1) * 4)[0]
        words.append(data[v_blob_off + s_off : v_blob_off + e_off].decode("utf-8", errors="ignore"))

    # Read bigram posting counts to rank the most useful Han content words.
    bi_counts: list[tuple[int, int]] = []
    for i in range(vocab_count):
        _start, count, _reserved = struct.unpack_from(BIGRAM_INDEX_FMT, data, bi_idx_off + i * BIGRAM_INDEX_SIZE)
        if count > 0 and HAN_RE.match(words[i]):
            bi_counts.append((count, i))
    bi_counts.sort(reverse=True)

    selected: list[str] = ["<PAD>", "<UNK>"]
    word_to_id: dict[str, int] = {"<PAD>": PAD_ID, "<UNK>": UNK_ID}
    for _cnt, idx in bi_counts:
        if len(selected) >= max_vocab:
            break
        w = words[idx]
        if w not in word_to_id:
            word_to_id[w] = len(selected)
            selected.append(w)

    pairs: list[tuple[list[int], int]] = []
    for w1_idx in range(vocab_count):
        w1 = words[w1_idx]
        t1 = word_to_id.get(w1)
        if t1 is None:
            continue
        start, count, _ = struct.unpack_from(BIGRAM_INDEX_FMT, data, bi_idx_off + w1_idx * BIGRAM_INDEX_SIZE)
        for p in range(count):
            w2_idx, _logp, _pmi, flags = struct.unpack_from(POSTING_FMT, data, bi_post_off + (start + p) * POSTING_SIZE)
            if (flags & POST_FLAG_FUNC) != 0:
                continue
            t2 = word_to_id.get(words[w2_idx])
            if t2 is not None and t2 != t1:
                pairs.append(([t1], t2))

    # Add trigram contexts when available.
    for k in range(tri_key_count):
        key, start, count, _ = struct.unpack_from(TRIGRAM_INDEX_FMT, data, tri_idx_off + k * TRIGRAM_INDEX_SIZE)
        w2_idx = (key >> 32) & 0xFFFFFFFF
        w1_idx = key & 0xFFFFFFFF
        if w2_idx >= vocab_count or w1_idx >= vocab_count:
            continue
        t2 = word_to_id.get(words[w2_idx])
        t1 = word_to_id.get(words[w1_idx])
        if t2 is None or t1 is None:
            continue
        for p in range(count):
            w3_idx, _logp, _pmi, flags = struct.unpack_from(POSTING_FMT, data, tri_post_off + (start + p) * POSTING_SIZE)
            if (flags & POST_FLAG_FUNC) != 0:
                continue
            t3 = word_to_id.get(words[w3_idx])
            if t3 is not None and t3 != t1:
                pairs.append(([t2, t1], t3))

    return selected, pairs


def extract_sliding_window_pairs(
    corpus_path: Path,
    word_to_id: dict[str, int],
    max_pairs: int,
) -> list[tuple[list[int], int]]:
    """Extract up to `max_pairs` sliding-window (context<=8 -> next_word) samples
    from a plain-text Chinese corpus using longest-match tokenization against the
    model vocabulary so `topic_vec` learns full multi-word context beyond bigrams."""
    max_len = max((len(w) for w in word_to_id if len(w) <= 4 and not w.startswith("<")), default=2)
    pairs: list[tuple[list[int], int]] = []
    with corpus_path.open("r", encoding="utf-8", errors="ignore") as fh:
        for line in fh:
            for clause in CLAUSE_SPLIT_RE.split(line):
                clause = clause.strip()
                if len(clause) < 4:
                    continue
                # Longest-match greedy segmentation over contiguous Han runs.
                for han_run in re.findall(r"[\u3400-\u9fff]+", clause):
                    if len(han_run) < 4:
                        continue
                    ids: list[int] = []
                    pos = 0
                    while pos < len(han_run):
                        matched = None
                        for length in range(min(max_len, len(han_run) - pos), 1, -1):
                            piece = han_run[pos : pos + length]
                            tid = word_to_id.get(piece)
                            if tid is not None:
                                matched = (tid, length)
                                break
                        if matched is not None:
                            ids.append(matched[0])
                            pos += matched[1]
                        else:
                            pos += 1
                    if len(ids) < 2:
                        continue
                    for idx in range(1, len(ids)):
                        ctx = ids[max(0, idx - CONTEXT_LEN) : idx]
                        target = ids[idx]
                        if target != ctx[-1]:
                            pairs.append((ctx, target))
                            if len(pairs) >= max_pairs:
                                return pairs
    return pairs


def main() -> None:
    parser = argparse.ArgumentParser(description="Train & export Scheme 2A fixed-shape Core ML Tiny Association LM.")
    parser.add_argument("--ngram-bin", default="Resources/InputMethod/Lexicon/associations.ngram.bin")
    parser.add_argument("--train-corpus", default="", help="Optional plain-text corpus for 8-word sliding-window samples.")
    parser.add_argument("--max-corpus-pairs", type=int, default=200_000)
    parser.add_argument("--out-dir", default="Resources/InputMethod/TinyAssociationLM")
    parser.add_argument("--vocab-size", type=int, default=8192)
    parser.add_argument("--epochs", type=int, default=6)
    parser.add_argument("--batch-size", type=int, default=256)
    parser.add_argument("--lr", type=float, default=3e-3)
    parser.add_argument("--seed", type=int, default=42)
    args = parser.parse_args()

    missing = []
    for mod in ("numpy", "torch", "coremltools"):
        try:
            __import__(mod)
        except Exception:
            missing.append(mod)
    if missing:
        print(
            f"error: missing Python packages: {', '.join(missing)}\n"
            "Install them first:\n"
            "  python3 -m venv .venv-assoc && source .venv-assoc/bin/activate\n"
            "  pip install numpy torch 'coremltools>=8'",
            file=sys.stderr,
        )
        sys.exit(2)

    import numpy as np
    import torch
    import torch.nn as nn
    import torch.nn.functional as F
    import coremltools as ct

    random.seed(args.seed)
    np.random.seed(args.seed)
    torch.manual_seed(args.seed)

    ngram_path = Path(args.ngram_bin)
    if not ngram_path.exists():
        raise FileNotFoundError(f"Missing ngram binary: {ngram_path}")

    print(f"Loading vocab & n-gram pairs from {ngram_path}...")
    vocab, pairs = read_lhan_vocab_and_pairs(ngram_path, args.vocab_size)
    if len(pairs) < 100:
        raise RuntimeError(f"Not enough training pairs extracted: {len(pairs)}")
    print(f"  vocab_size={len(vocab)}, ngram_pairs={len(pairs)}")

    corpus_pairs_count = 0
    if args.train_corpus:
        corpus_path = Path(args.train_corpus)
        if not corpus_path.exists():
            raise FileNotFoundError(f"Missing --train-corpus file: {corpus_path}")
        word_to_id = {w: i for i, w in enumerate(vocab)}
        corpus_pairs = extract_sliding_window_pairs(corpus_path, word_to_id, max(0, args.max_corpus_pairs))
        corpus_pairs_count = len(corpus_pairs)
        pairs.extend(corpus_pairs)
        print(f"  added {corpus_pairs_count} sliding-window pairs from {corpus_path}")

    random.shuffle(pairs)
    split = int(len(pairs) * 0.9)
    train_pairs = pairs[:split]
    val_pairs = pairs[split:]

    def pad_ctx(ctx: list[int]) -> list[int]:
        trimmed = ctx[-CONTEXT_LEN:]
        return [PAD_ID] * (CONTEXT_LEN - len(trimmed)) + trimmed

    class TinyAssociationLM(nn.Module):
        def __init__(self, vocab_size: int, dim: int = EMBED_DIM) -> None:
            super().__init__()
            self.embed = nn.Embedding(vocab_size, dim, padding_idx=PAD_ID)
            self.pos = nn.Parameter(torch.zeros(1, CONTEXT_LEN, dim))
            self.proj = nn.Sequential(
                nn.Linear(dim, dim),
                nn.GELU(),
                nn.Linear(dim, dim),
            )
            self.norm = nn.LayerNorm(dim)
            self.cand_bias = nn.Embedding(vocab_size, 1, padding_idx=PAD_ID)
            nn.init.normal_(self.embed.weight, std=0.05)
            nn.init.zeros_(self.embed.weight[PAD_ID])
            nn.init.zeros_(self.cand_bias.weight)

        def forward(self, context_ids: torch.Tensor, candidate_ids: torch.Tensor) -> tuple[torch.Tensor, torch.Tensor]:
            # Fixed static shapes: context_ids [1, 8], candidate_ids [1, 16]
            mask = (context_ids != PAD_ID).float().unsqueeze(-1)
            h = self.embed(context_ids) + self.pos
            # Recency-weighted pooling so the latest trigger dominates.
            weights = torch.linspace(0.25, 1.0, CONTEXT_LEN, device=context_ids.device).view(1, CONTEXT_LEN, 1)
            w = mask * weights
            denom = w.sum(dim=1).clamp(min=1e-5)
            pooled = (h * w).sum(dim=1) / denom
            topic = self.norm(pooled + self.proj(pooled))
            topic = F.normalize(topic, dim=-1, eps=1e-6)

            cand_vec = self.embed(candidate_ids)
            cand_vec = F.normalize(cand_vec, dim=-1, eps=1e-6)
            bias = self.cand_bias(candidate_ids).squeeze(-1)
            scores = (cand_vec * topic.unsqueeze(1)).sum(dim=-1) * 8.0 + bias
            return scores, topic

    model = TinyAssociationLM(len(vocab), EMBED_DIM)
    optimizer = torch.optim.AdamW(model.parameters(), lr=args.lr, weight_decay=1e-4)

    def make_batch(batch_items: list[tuple[list[int], int]]) -> tuple[torch.Tensor, torch.Tensor]:
        ctxs = torch.tensor([pad_ctx(c) for c, _ in batch_items], dtype=torch.int32)
        pos = [t for _, t in batch_items]
        negs = [[random.randint(2, len(vocab) - 1) for _ in range(CANDIDATE_BATCH - 1)] for _ in batch_items]
        cands = torch.tensor([[p] + n for p, n in zip(pos, negs)], dtype=torch.int32)
        return ctxs, cands

    print(f"Training for {args.epochs} epochs...")
    for epoch in range(1, args.epochs + 1):
        model.train()
        random.shuffle(train_pairs)
        total_loss = 0.0
        steps = 0
        for i in range(0, len(train_pairs), args.batch_size):
            chunk = train_pairs[i : i + args.batch_size]
            if len(chunk) < 8:
                continue
            ctxs, cands = make_batch(chunk)
            scores, _ = model(ctxs, cands)
            labels = torch.zeros(scores.size(0), dtype=torch.long)
            loss = F.cross_entropy(scores, labels)
            optimizer.zero_grad()
            loss.backward()
            optimizer.step()
            total_loss += float(loss.item())
            steps += 1

        model.eval()
        with torch.no_grad():
            eval_slice = val_pairs[: min(2048, len(val_pairs))]
            ctxs, cands = make_batch(eval_slice)
            scores, _ = model(ctxs, cands)
            top1 = float((scores.argmax(dim=-1) == 0).float().mean().item())
        print(f"  epoch {epoch}/{args.epochs} loss={total_loss / max(1, steps):.4f} val_top1_of_{CANDIDATE_BATCH}={top1:.4f}")

    model.eval()
    # Export directly via coremltools MIL Builder from trained numpy weights so
    # the static FP16 graph does not depend on torch.jit.trace (removed in torch 2.16).
    from coremltools.converters.mil import Builder as mb
    from coremltools.converters.mil.mil import types

    sd = {k: v.detach().cpu().numpy().astype(np.float32) for k, v in model.state_dict().items()}
    embed_w = sd["embed.weight"]          # [V, D]
    pos_b = sd["pos"][0]                  # [T, D]
    fc1_w = sd["proj.0.weight"]           # [D, D]
    fc1_b = sd["proj.0.bias"]             # [D]
    fc2_w = sd["proj.2.weight"]           # [D, D]
    fc2_b = sd["proj.2.bias"]             # [D]
    ln_w = sd["norm.weight"]              # [D]
    ln_b = sd["norm.bias"]                # [D]
    cand_bias_w = sd["cand_bias.weight"].reshape(-1)  # [V]
    recency_w = np.linspace(0.25, 1.0, CONTEXT_LEN, dtype=np.float32).reshape(1, CONTEXT_LEN, 1)

    @mb.program(
        input_specs=[
            mb.TensorSpec(shape=(1, CONTEXT_LEN), dtype=types.int32),
            mb.TensorSpec(shape=(1, CANDIDATE_BATCH), dtype=types.int32),
        ],
        opset_version=ct.target.macOS15,
    )
    def tiny_lm_prog(context_ids, candidate_ids):
        e_table = mb.const(val=embed_w, name="embed_table")
        p_bias = mb.const(val=pos_b, name="pos_bias")
        rec = mb.const(val=recency_w, name="recency_w")
        pad_c = mb.const(val=np.int32(PAD_ID), name="pad_id")
        eps_c = mb.const(val=np.float32(1e-5), name="eps")
        scale_c = mb.const(val=np.float32(8.0), name="logit_scale")
        zero_f = mb.const(val=np.float32(0.0), name="zero_f")

        ctx_emb = mb.gather(x=e_table, indices=context_ids, axis=0)  # [1, T, D]
        h = mb.add(x=ctx_emb, y=p_bias)
        not_pad = mb.not_equal(x=context_ids, y=pad_c)
        mask = mb.cast(x=not_pad, dtype="fp32")
        mask = mb.expand_dims(x=mask, axes=[2])  # [1, T, 1]
        w = mb.mul(x=mask, y=rec)
        denom = mb.maximum(x=mb.reduce_sum(x=w, axes=[1], keep_dims=False), y=eps_c)  # [1, 1]
        pooled = mb.real_div(x=mb.reduce_sum(x=mb.mul(x=h, y=w), axes=[1], keep_dims=False), y=denom)  # [1, D]

        p1 = mb.gelu(x=mb.linear(x=pooled, weight=mb.const(val=fc1_w), bias=mb.const(val=fc1_b)))
        p2 = mb.linear(x=p1, weight=mb.const(val=fc2_w), bias=mb.const(val=fc2_b))
        res = mb.add(x=pooled, y=p2)
        normed = mb.layer_norm(x=res, axes=[-1], gamma=mb.const(val=ln_w), beta=mb.const(val=ln_b), epsilon=1e-5)

        topic_norm = mb.sqrt(x=mb.add(x=mb.reduce_sum(x=mb.mul(x=normed, y=normed), axes=[-1], keep_dims=True), y=eps_c))
        topic_vec = mb.real_div(x=normed, y=topic_norm, name="topic_vec")  # [1, D]

        cand_emb = mb.gather(x=e_table, indices=candidate_ids, axis=0)  # [1, K, D]
        cand_norm = mb.sqrt(x=mb.add(x=mb.reduce_sum(x=mb.mul(x=cand_emb, y=cand_emb), axes=[-1], keep_dims=True), y=eps_c))
        cand_unit = mb.real_div(x=cand_emb, y=cand_norm)

        topic_exp = mb.expand_dims(x=topic_vec, axes=[1])  # [1, 1, D]
        dots = mb.reduce_sum(x=mb.mul(x=cand_unit, y=topic_exp), axes=[-1], keep_dims=False)  # [1, K]
        bias_table = mb.const(val=cand_bias_w, name="cand_bias_table")
        cb = mb.gather(x=bias_table, indices=candidate_ids, axis=0)  # [1, K]
        scores = mb.add(x=mb.mul(x=dots, y=scale_c), y=cb, name="scores")
        return scores, topic_vec

    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    mlpackage_path = out_dir / "VibeTinyAssociationLM.mlpackage"
    if mlpackage_path.exists():
        shutil.rmtree(mlpackage_path)

    mlmodel = ct.convert(
        tiny_lm_prog,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS15,
        compute_precision=ct.precision.FLOAT16,
    )
    mlmodel.save(str(mlpackage_path))

    # Compile to .mlmodelc for direct bundle use.
    subprocess.run(
        ["xcrun", "coremlcompiler", "compile", str(mlpackage_path), str(out_dir)],
        check=True,
    )

    vocab_path = out_dir / "vocab.json"
    vocab_path.write_text(json.dumps(vocab, ensure_ascii=False), encoding="utf-8")

    param_count = sum(p.numel() for p in model.parameters())
    manifest = {
        "modelID": "vibe-tiny-association-lm-2a",
        "version": "1.0.0",
        "format": "coreml-mlprogram",
        "inputs": {
            "context_ids": f"int32[1, {CONTEXT_LEN}]",
            "candidate_ids": f"int32[1, {CANDIDATE_BATCH}]",
        },
        "outputs": {
            "scores": f"float32[1, {CANDIDATE_BATCH}]",
            "topic_vec": f"float32[1, {EMBED_DIM}]",
        },
        "vocabSize": len(vocab),
        "corpusPairs": corpus_pairs_count,
        "parameters": param_count,
        "minOS": "15.0",
        "valTop1Of16": round(top1, 4),
        "purpose": "Scheme 2A fixed-shape Core ML next-word scorer and topic vector extractor",
    }
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"Exported Scheme 2A model to {out_dir}")


if __name__ == "__main__":
    main()
