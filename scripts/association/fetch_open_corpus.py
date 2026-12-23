#!/usr/bin/env python3
"""Stream an open-license Simplified Chinese Wikipedia slice for local N-gram training.

Source: HuggingFace `0xDing/wikipedia-cn-20230720-filtered` (CC BY-SA 3.0).
Uses stdlib `urllib` with HTTP Range so only `--mb` megabytes are downloaded.
Writes 90% train / 10% held-out plain-text articles outside the git repo
(`/tmp/linghan_corpus/{train,heldout}_corpus.txt`).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path

DEFAULT_URL = "https://huggingface.co/datasets/0xDing/wikipedia-cn-20230720-filtered/resolve/main/wikipedia-cn-20230720-filtered.json"
MIRROR_URL = "https://hf-mirror.com/datasets/0xDing/wikipedia-cn-20230720-filtered/resolve/main/wikipedia-cn-20230720-filtered.json"

BOILERPLATE_RE = re.compile(
    r"(以下内容均来自互联网|版权归原作者所有|转载请注明出处|未经允许不得转载|https?://|www\.)"
)
HAN_RE = re.compile(r"[\u3400-\u9fff]")


def download_range(url: str, max_bytes: int, dest: Path) -> bytes:
    req = urllib.request.Request(
        url,
        headers={
            "Range": f"bytes=0-{max_bytes - 1}",
            "User-Agent": "LinghanCorpusTool/1.0 (+https://github.com/jeffincn/vibe-voice-oss)",
        },
    )
    chunks = []
    downloaded = 0
    with urllib.request.urlopen(req, timeout=60) as resp:
        while downloaded < max_bytes:
            chunk = resp.read(min(1024 * 1024, max_bytes - downloaded))
            if not chunk:
                break
            chunks.append(chunk)
            downloaded += len(chunk)
            if downloaded % (16 * 1024 * 1024) == 0 or downloaded >= max_bytes:
                print(f"  downloaded {downloaded / (1024 * 1024):.1f} MB...", file=sys.stderr)
    data = b"".join(chunks)
    dest.parent.mkdir(parents=True, exist_ok=True)
    return data


def parse_partial_json_array(raw: bytes) -> list[str]:
    """Decode complete objects from a truncated JSON array of `{"completion": ...}`."""
    text = raw.decode("utf-8", errors="ignore")
    last_obj_end = text.rfind("}")
    if last_obj_end <= 0:
        raise ValueError("No complete JSON object found in downloaded slice")
    candidate = text[: last_obj_end + 1].rstrip()
    if candidate.endswith(","):
        candidate = candidate[:-1]
    if not candidate.endswith("]"):
        candidate = candidate + "\n]"
    items = json.loads(candidate)
    articles: list[str] = []
    for item in items:
        if not isinstance(item, dict):
            continue
        body = item.get("completion")
        if not isinstance(body, str):
            continue
        cleaned = body.strip()
        if len(cleaned) < 40 or BOILERPLATE_RE.search(cleaned):
            continue
        articles.append(cleaned)
    return articles


def main() -> None:
    parser = argparse.ArgumentParser(description="Fetch open-license Simplified Chinese Wikipedia slice.")
    parser.add_argument("--mb", type=int, default=80, help="Megabytes to stream via HTTP Range.")
    parser.add_argument("--out-dir", default="/tmp/linghan_corpus", help="Output directory outside repo.")
    parser.add_argument("--mirror", action="store_true", help="Use hf-mirror.com directly.")
    args = parser.parse_args()

    max_bytes = max(1, args.mb) * 1024 * 1024
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    urls = [MIRROR_URL, DEFAULT_URL] if args.mirror else [DEFAULT_URL, MIRROR_URL]

    raw = b""
    last_err: Exception | None = None
    for url in urls:
        try:
            print(f"Streaming {args.mb} MB from {url}...", file=sys.stderr)
            raw = download_range(url, max_bytes, out_dir / "raw.bin")
            if raw:
                break
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            last_err = exc
            print(f"warning: failed from {url}: {exc}", file=sys.stderr)
    if not raw:
        raise SystemExit(f"error: unable to download corpus slice: {last_err}")

    articles = parse_partial_json_array(raw)
    train_path = out_dir / "train_corpus.txt"
    heldout_path = out_dir / "heldout_corpus.txt"
    train_count = 0
    heldout_count = 0
    han_chars = 0

    with train_path.open("w", encoding="utf-8", newline="\n") as ftr, heldout_path.open(
        "w", encoding="utf-8", newline="\n"
    ) as fhe:
        for idx, art in enumerate(articles):
            han_chars += len(HAN_RE.findall(art))
            bucket = int.from_bytes(hashlib.blake2b(str(idx).encode("ascii"), digest_size=2).digest(), "little") % 10
            line = " ".join(art.splitlines()) + "\n"
            if bucket == 0:
                fhe.write(line)
                heldout_count += 1
            else:
                ftr.write(line)
                train_count += 1

    print(
        f"Fetched {len(articles):,} articles ({han_chars:,} Han chars): "
        f"train={train_count:,} ({train_path.stat().st_size / (1024*1024):.1f} MB) "
        f"heldout={heldout_count:,} ({heldout_path.stat().st_size / (1024*1024):.1f} MB)"
    )


if __name__ == "__main__":
    main()
