#!/usr/bin/env python3
"""Compile intermediate association N-gram TSV into the read-only LHAN v1 binary.

Binary layout (little-endian, 8-byte aligned sections):
  Header (88 bytes):
    magic[4]              = b"LHAN"
    version: u16          = 1
    flags: u16            = bit0:hasTrigrams, bit1:hasBilingual
    vocabCount: u32
    bigramPostingCount: u32
    trigramKeyCount: u32
    trigramPostingCount: u32
    vocabHashTableOffset: u64
    vocabOffsetsOffset: u64
    vocabBlobOffset: u64
    bigramIndexOffset: u64
    bigramPostingsOffset: u64
    trigramIndexOffset: u64
    trigramPostingsOffset: u64
    checksumCRC32: u32    = zlib.crc32(payload_bytes[88:]) & 0xffffffff
    reserved: u32         = 0

  VocabHashEntry (16 bytes, sorted ascending by hash64):
    hash64: u64, wordID: u32, unigramLogProbQ16: i16, wordFlags: u16
  vocabOffsets: u32[vocabCount + 1]
  vocabBlob: contiguous UTF-8 bytes
  BigramIndexEntry (8 bytes, length vocabCount):
    postingOffset: u32, postingCount: u16, backoffQ16: i16
  TrigramIndexEntry (16 bytes, sorted ascending by pairKey):
    pairKey: u64 ((w_t2 << 32) | w_t1), postingOffset: u32, postingCount: u16, reserved: u16
  NgramPosting (8 bytes):
    nextWordID: u32, logProbQ16: i16, pmiQ8: i8, flags: u8
"""
from __future__ import annotations

import argparse
import math
import struct
import zlib
from collections import defaultdict
from pathlib import Path
from typing import Dict, List, Tuple

MAGIC = b"LHAN"
VERSION = 1
HEADER_FMT = "<4sHHIIIIQQQQQQQII"
HEADER_SIZE = 88
VOCAB_HASH_FMT = "<QIhH"
VOCAB_HASH_SIZE = 16
BIGRAM_INDEX_FMT = "<IHh"
BIGRAM_INDEX_SIZE = 8
TRIGRAM_INDEX_FMT = "<QIHH"
TRIGRAM_INDEX_SIZE = 16
POSTING_FMT = "<IhbB"
POSTING_SIZE = 8

assert struct.calcsize(HEADER_FMT) == HEADER_SIZE
assert struct.calcsize(VOCAB_HASH_FMT) == VOCAB_HASH_SIZE
assert struct.calcsize(BIGRAM_INDEX_FMT) == BIGRAM_INDEX_SIZE
assert struct.calcsize(TRIGRAM_INDEX_FMT) == TRIGRAM_INDEX_SIZE
assert struct.calcsize(POSTING_FMT) == POSTING_SIZE

FLAG_HAS_TRIGRAMS = 1 << 0
FLAG_HAS_BILINGUAL = 1 << 1
POST_FLAG_ENGLISH_OR_MIXED = 1 << 2
POST_FLAG_CURATED_OVERRIDE = 1 << 3


def fnv1a64(data: bytes) -> int:
    value = 14695981039346656037
    for b in data:
        value ^= b
        value = (value * 1099511628211) & 0xFFFFFFFFFFFFFFFF
    return value


def align8(n: int) -> int:
    rem = n & 7
    return n if rem == 0 else n + (8 - rem)


def quantize_logprob(log10p: float) -> int:
    q = int(round(log10p * 2500.0))
    return max(-32768, min(0, q))


def quantize_pmi(pmi: float) -> int:
    q = int(round((pmi - 6.3) * 10.0))
    return max(-128, min(127, q))


def compile_bin(input_tsv: Path, output_bin: Path) -> None:
    unigrams: Dict[str, Tuple[float, int]] = {}
    bigrams: Dict[str, List[Tuple[str, float, float, int]]] = defaultdict(list)
    trigrams: Dict[Tuple[str, str], List[Tuple[str, float, float, int]]] = defaultdict(list)
    has_bilingual = False

    with input_tsv.open("r", encoding="utf-8") as f:
        for raw in f:
            line = raw.rstrip("\r\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            kind = parts[0]
            if kind == "U" and len(parts) >= 4:
                unigrams[parts[1]] = (float(parts[2]), int(parts[3]))
            elif kind == "B" and len(parts) >= 6:
                flags = int(parts[5])
                if flags & POST_FLAG_ENGLISH_OR_MIXED:
                    has_bilingual = True
                bigrams[parts[1]].append((parts[2], float(parts[3]), float(parts[4]), flags))
            elif kind == "T" and len(parts) >= 7:
                flags = int(parts[6])
                if flags & POST_FLAG_ENGLISH_OR_MIXED:
                    has_bilingual = True
                trigrams[(parts[1], parts[2])].append((parts[3], float(parts[4]), float(parts[5]), flags))

    # Ensure every referenced token has a vocab entry.
    for w1, items in bigrams.items():
        unigrams.setdefault(w1, (-5.0, 0))
        for w2, *_ in items:
            unigrams.setdefault(w2, (-5.0, 0))
    for (w0, w1), items in trigrams.items():
        unigrams.setdefault(w0, (-5.0, 0))
        unigrams.setdefault(w1, (-5.0, 0))
        for w2, *_ in items:
            unigrams.setdefault(w2, (-5.0, 0))

    words = sorted(unigrams.keys())
    word_to_id: Dict[str, int] = {w: idx for idx, w in enumerate(words)}
    vocab_count = len(words)

    # Vocab hash table (sorted by hash64, then wordID for determinism).
    hash_entries: List[Tuple[int, int, int, int]] = []
    blob = bytearray()
    offsets: List[int] = [0]
    for word_id, word in enumerate(words):
        encoded = word.encode("utf-8")
        blob.extend(encoded)
        offsets.append(len(blob))
        lp, wflags = unigram_info = unigrams[word]
        _ = unigram_info
        hash_entries.append((fnv1a64(encoded), word_id, quantize_logprob(lp), wflags & 0xFFFF))
    hash_entries.sort(key=lambda e: (e[0], e[1]))

    # Bigram index (O(1) by prevWordID) and postings.
    bigram_index: List[Tuple[int, int, int]] = []
    bigram_postings = bytearray()
    bigram_posting_count = 0
    for word_id, word in enumerate(words):
        items = bigrams.get(word)
        if not items:
            bigram_index.append((0, 0, quantize_logprob(-1.0)))
            continue
        # Sort descending by (curated, log10p + 0.08*pmi).
        items.sort(key=lambda it: (-(1 if (it[3] & POST_FLAG_CURATED_OVERRIDE) else 0), -(it[1] + 0.08 * it[2]), it[0]))
        start_offset = bigram_posting_count
        # Backoff approximates remaining probability mass.
        mass = sum(10.0 ** it[1] for it in items)
        backoff_lp = math.log10(max(0.01, min(0.95, 1.0 - mass * 0.5)))
        count = min(len(items), 0xFFFF)
        for next_word, lp, pmi, fl in items[:count]:
            bigram_postings.extend(
                struct.pack(POSTING_FMT, word_to_id[next_word], quantize_logprob(lp), quantize_pmi(pmi), fl & 0xFF)
            )
            bigram_posting_count += 1
        bigram_index.append((start_offset, count, quantize_logprob(backoff_lp)))

    # Trigram index (sorted ascending by pairKey) and postings.
    tri_records: List[Tuple[int, List[Tuple[str, float, float, int]]]] = []
    for (w0, w1), items in trigrams.items():
        pair_key = (word_to_id[w0] << 32) | word_to_id[w1]
        items.sort(key=lambda it: (-(1 if (it[3] & POST_FLAG_CURATED_OVERRIDE) else 0), -(it[1] + 0.08 * it[2]), it[0]))
        tri_records.append((pair_key, items))
    tri_records.sort(key=lambda r: r[0])

    trigram_index: List[Tuple[int, int, int, int]] = []
    trigram_postings = bytearray()
    trigram_posting_count = 0
    for pair_key, items in tri_records:
        start_offset = trigram_posting_count
        count = min(len(items), 0xFFFF)
        for next_word, lp, pmi, fl in items[:count]:
            trigram_postings.extend(
                struct.pack(POSTING_FMT, word_to_id[next_word], quantize_logprob(lp), quantize_pmi(pmi), fl & 0xFF)
            )
            trigram_posting_count += 1
        trigram_index.append((pair_key, start_offset, count, 0))

    trigram_key_count = len(trigram_index)

    # Assemble sections with 8-byte alignment.
    payload = bytearray()

    def place(chunk: bytes) -> int:
        padded = align8(len(payload))
        if padded > len(payload):
            payload.extend(b"\x00" * (padded - len(payload)))
        offset = HEADER_SIZE + len(payload)
        payload.extend(chunk)
        return offset

    hash_bytes = b"".join(struct.pack(VOCAB_HASH_FMT, *e) for e in hash_entries)
    vocab_hash_offset = place(hash_bytes)

    offsets_bytes = struct.pack(f"<{len(offsets)}I", *offsets)
    vocab_offsets_offset = place(offsets_bytes)

    vocab_blob_offset = place(bytes(blob))

    bi_idx_bytes = b"".join(struct.pack(BIGRAM_INDEX_FMT, *e) for e in bigram_index)
    bigram_index_offset = place(bi_idx_bytes)

    bigram_postings_offset = place(bytes(bigram_postings))

    tri_idx_bytes = b"".join(struct.pack(TRIGRAM_INDEX_FMT, *e) for e in trigram_index)
    trigram_index_offset = place(tri_idx_bytes)

    trigram_postings_offset = place(bytes(trigram_postings))

    header_flags = 0
    if trigram_key_count > 0:
        header_flags |= FLAG_HAS_TRIGRAMS
    if has_bilingual:
        header_flags |= FLAG_HAS_BILINGUAL

    checksum = zlib.crc32(payload) & 0xFFFFFFFF
    header = struct.pack(
        HEADER_FMT,
        MAGIC,
        VERSION,
        header_flags,
        vocab_count,
        bigram_posting_count,
        trigram_key_count,
        trigram_posting_count,
        vocab_hash_offset,
        vocab_offsets_offset,
        vocab_blob_offset,
        bigram_index_offset,
        bigram_postings_offset,
        trigram_index_offset,
        trigram_postings_offset,
        checksum,
        0,
    )

    output_bin.parent.mkdir(parents=True, exist_ok=True)
    with output_bin.open("wb") as out:
        out.write(header)
        out.write(payload)

    size_mb = (len(header) + len(payload)) / (1024 * 1024)
    print(
        f"Compiled {output_bin} ({len(header) + len(payload):,} bytes / {size_mb:.2f} MB): "
        f"vocab={vocab_count:,} bi_postings={bigram_posting_count:,} "
        f"tri_keys={trigram_key_count:,} tri_postings={trigram_posting_count:,} crc32={checksum:#010x}"
    )


def verify_bin(path: Path) -> None:
    data = path.read_bytes()
    assert len(data) >= HEADER_SIZE, "File smaller than header"
    (
        magic,
        version,
        flags,
        vocab_count,
        bi_post_count,
        tri_key_count,
        tri_post_count,
        v_hash_off,
        v_off_off,
        v_blob_off,
        bi_idx_off,
        bi_post_off,
        tri_idx_off,
        tri_post_off,
        checksum,
        _reserved,
    ) = struct.unpack_from(HEADER_FMT, data, 0)
    assert magic == MAGIC, f"Bad magic: {magic!r}"
    assert version == VERSION, f"Bad version: {version}"
    actual_crc = zlib.crc32(data[HEADER_SIZE:]) & 0xFFFFFFFF
    assert actual_crc == checksum, f"CRC mismatch: {actual_crc:#x} != {checksum:#x}"

    # Verify bounds
    assert v_hash_off + vocab_count * VOCAB_HASH_SIZE <= len(data)
    assert v_off_off + (vocab_count + 1) * 4 <= len(data)
    assert bi_idx_off + vocab_count * BIGRAM_INDEX_SIZE <= len(data)
    assert bi_post_off + bi_post_count * POSTING_SIZE <= len(data)
    assert tri_idx_off + tri_key_count * TRIGRAM_INDEX_SIZE <= len(data)
    assert tri_post_off + tri_post_count * POSTING_SIZE <= len(data)

    # Verify hash table sorted order
    prev_h = -1
    for i in range(vocab_count):
        h, wid, _lp, _wf = struct.unpack_from(VOCAB_HASH_FMT, data, v_hash_off + i * VOCAB_HASH_SIZE)
        assert h >= prev_h, "VocabHashTable not sorted"
        assert 0 <= wid < vocab_count
        prev_h = h

    # Verify trigram index sorted order
    prev_k = -1
    for i in range(tri_key_count):
        pk, off, cnt, _ = struct.unpack_from(TRIGRAM_INDEX_FMT, data, tri_idx_off + i * TRIGRAM_INDEX_SIZE)
        assert pk > prev_k, "TrigramIndex not strictly sorted"
        assert off + cnt <= tri_post_count
        prev_k = pk

    def get_word(wid: int) -> str:
        s = struct.unpack_from("<I", data, v_off_off + wid * 4)[0]
        e = struct.unpack_from("<I", data, v_off_off + (wid + 1) * 4)[0]
        return data[v_blob_off + s : v_blob_off + e].decode("utf-8")

    def find_id(text: str) -> int:
        enc = text.encode("utf-8")
        h = fnv1a64(enc)
        lo, hi = 0, vocab_count - 1
        while lo <= hi:
            mid = (lo + hi) // 2
            mh = struct.unpack_from("<Q", data, v_hash_off + mid * VOCAB_HASH_SIZE)[0]
            if mh < h:
                lo = mid + 1
            elif mh > h:
                hi = mid - 1
            else:
                i = mid
                while i > 0 and struct.unpack_from("<Q", data, v_hash_off + (i - 1) * VOCAB_HASH_SIZE)[0] == h:
                    i -= 1
                while i < vocab_count and struct.unpack_from("<Q", data, v_hash_off + i * VOCAB_HASH_SIZE)[0] == h:
                    wid = struct.unpack_from("<I", data, v_hash_off + i * VOCAB_HASH_SIZE + 8)[0]
                    if get_word(wid) == text:
                        return wid
                    i += 1
                return -1
        return -1

    def bigram(text: str) -> List[str]:
        wid = find_id(text)
        if wid < 0:
            return []
        off, cnt, _bo = struct.unpack_from(BIGRAM_INDEX_FMT, data, bi_idx_off + wid * BIGRAM_INDEX_SIZE)
        res: List[str] = []
        for j in range(min(cnt, 6)):
            nwid, _lp, _pmi, _fl = struct.unpack_from(POSTING_FMT, data, bi_post_off + (off + j) * POSTING_SIZE)
            res.append(get_word(nwid))
        return res

    # Verify spot checks & bad-case absence
    for trigger in ("攀登", "明天", "优化", "内容", "方面", "输入", "了"):
        hits = bigram(trigger)
        print(f"  verify bigram[{trigger}] -> {hits}")
    assert "均" not in bigram("内容"), "Bad case 内容->均 leaked!"
    assert "军" not in bigram("方面"), "Bad case 方面->军 leaked!"
    assert "大师" not in bigram("优化"), "Bad case 优化->大师 leaked!"
    assert "您" not in bigram("输入"), "Bad case 输入->您 leaked!"
    print(f"VERIFIED OK: {path} (flags={flags:#x})")


def main() -> None:
    parser = argparse.ArgumentParser(description="Compile association N-gram TSV into LHAN v1 mmap binary.")
    parser.add_argument("--input", default="/tmp/linghan_assoc_core.tsv", help="Input intermediate TSV.")
    parser.add_argument(
        "--output",
        default=str(Path(__file__).resolve().parents[2] / "Resources/InputMethod/Lexicon/associations.ngram.bin"),
        help="Output .ngram.bin path.",
    )
    parser.add_argument("--verify", action="store_true", help="Verify binary integrity and spot-check queries.")
    args = parser.parse_args()
    out = Path(args.output)
    compile_bin(Path(args.input), out)
    if args.verify:
        verify_bin(out)


if __name__ == "__main__":
    main()
