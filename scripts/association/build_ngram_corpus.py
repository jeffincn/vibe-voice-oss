#!/usr/bin/env python3
"""Build a cleaned, PMI/LLR-filtered modern Chinese & bilingual N-gram TSV.

Always seeds from the repository's curated resources (`associations.tsv`,
`common-phrases.tsv`, `tech-terms.tsv`, `proper-nouns.tsv`, `term-zh.tsv`,
and `pinyin_simp.dict.yaml` strictly for vocabulary + unigram priors — never
raw boilerplate prefix slicing). Optionally ingests external modern Chinese
corpora (`--corpus <file_or_dir>...`, plain text or JSONL) using either
`jieba` (if installed) or a built-in dictionary-guided maximum-forward-match
segmenter protecting tech/proper-noun tokens.

Intermediate TSV format (UTF-8, tab-separated):
  U  <word>  <unigram_log10p>  <word_flags>
  B  <w1>    <next>            <log10p>  <pmi>  <posting_flags>
  T  <w2>    <w1>              <next>    <log10p>  <pmi>  <posting_flags>
"""
from __future__ import annotations

import argparse
import json
import math
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Sequence, Set, Tuple

try:
    import jieba  # type: ignore
except Exception:  # pragma: no cover - optional dependency
    jieba = None

# Word flags (must match compile_ngram_bin.py & MmapNgramStore.swift)
WORD_FLAG_ALL_HAN = 1 << 0
WORD_FLAG_ENGLISH_OR_MIXED = 1 << 1
WORD_FLAG_FUNCTION_WORD = 1 << 2
WORD_FLAG_SENTENCE_ENDING = 1 << 3

# Posting flags (must match compile_ngram_bin.py & MmapNgramStore.swift)
DOMAIN_GENERAL = 0
DOMAIN_IDE_TERMINAL = 1
DOMAIN_MESSAGING = 2
DOMAIN_DOCUMENT = 3

POST_FLAG_ENGLISH_OR_MIXED = 1 << 2
POST_FLAG_CURATED_OVERRIDE = 1 << 3
POST_FLAG_FUNCTION_WORD = 1 << 4

FUNCTION_WORDS: Set[str] = {
    "的", "了", "是", "在", "我", "有", "和", "就", "不", "都", "而", "及",
    "与", "着", "或", "均", "您", "被", "把", "从", "向", "以", "之", "其",
    "也", "很", "还", "再", "又", "但", "并", "且", "等", "这", "那", "此",
    "为", "于", "中", "上", "下", "年", "月", "日", "个", "位", "名", "所",
    "该", "至", "因", "由", "曾", "已", "将", "对", "可", "能", "会", "去",
}

# Strictly barred as non-curated corpus targets (bare function/date/unit/glued chars).
CORPUS_TARGET_STOP_CHARS: Set[str] = {
    "的", "了", "是", "在", "和", "与", "或", "及", "而", "为", "于", "中",
    "等", "均", "您", "被", "把", "从", "向", "以", "之", "其", "年", "月",
    "日", "个", "位", "名", "岁", "米", "亿", "万", "元", "号", "第", "各",
    "某", "该", "此", "着", "著", "过", "得", "地", "下", "上", "后", "并",
    "且", "对", "将", "他", "她", "它", "牠", "到", "出", "成", "局", "型",
    "节", "版", "筋", "杆", "室", "国", "起",
}

CORPUS_ARTIFACT_TARGETS: Set[str] = {
    "了一", "的第", "的书", "下的", "一场", "之行", "可做", "可作",
    "而来", "而成", "一届", "一些", "一个", "一种", "一次", "第一",
}

CORPUS_BAD_PREFIXES = ("了", "的", "地", "得", "着", "著", "牠", "并", "且")
CORPUS_BAD_SUFFIXES = ("的", "了", "着", "著")

SENTENCE_ENDING_PARTICLES: Set[str] = {
    "啊", "呢", "吧", "吗", "啦", "哦", "哈", "呀", "哇", "呗", "嘛", "咯", "哟", "哎",
}

# Explicit historical bad-case pairs that must never enter the association table.
BLOCKLIST_PAIRS: Set[Tuple[str, str]] = {
    ("内容", "均"),
    ("方面", "军"),
    ("优化", "大师"),
    ("使用", "作品"),
    ("输入", "您"),
    ("了", "如指掌"),
    ("了", "解自己"),
}

BOILERPLATE_PATTERNS = [
    re.compile(r"以下内容均来自互联网"),
    re.compile(r"版权归原作者所有"),
    re.compile(r"转载请注明出处"),
    re.compile(r"未经允许不得转载"),
    re.compile(r"https?://\S+"),
    re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"),
]

CLAUSE_SPLIT_RE = re.compile(r"[。！？；，、：（）()\[\]{}「」『』《》〈〉“”‘’\"'`—…·\n\r\t]+")
HAN_OR_TECH_TOKEN_RE = re.compile(r"[\u3400-\u9fff]+|[A-Za-z][A-Za-z0-9._+\-]{0,23}")
HAN_CHAR_RE = re.compile(r"^[\u3400-\u9fff]+$")
ASCII_TECH_RE = re.compile(r"^[A-Za-z][A-Za-z0-9._+\- ]{0,23}$")

# Context-sensitive 3-gram seeds for disambiguating polysemous verbs/nouns.
SEED_TRIGRAMS: List[Tuple[str, str, str, float, float, int]] = [
    # (w2, w1, next, log10p, pmi, flags)
    ("户外", "攀登", "珠峰", -0.35, 6.2, POST_FLAG_CURATED_OVERRIDE),
    ("户外", "攀登", "山峰", -0.45, 5.8, POST_FLAG_CURATED_OVERRIDE),
    ("户外", "攀登", "雪山", -0.58, 5.6, POST_FLAG_CURATED_OVERRIDE),
    ("户外", "攀登", "顶峰", -0.75, 5.2, POST_FLAG_CURATED_OVERRIDE),
    ("登山", "攀登", "珠峰", -0.38, 6.3, POST_FLAG_CURATED_OVERRIDE),
    ("登山", "攀登", "山峰", -0.48, 5.9, POST_FLAG_CURATED_OVERRIDE),
    ("登山", "攀登", "雪山", -0.60, 5.5, POST_FLAG_CURATED_OVERRIDE),
    ("职场", "攀登", "高峰", -0.32, 6.4, POST_FLAG_CURATED_OVERRIDE),
    ("职场", "攀登", "新高", -0.52, 5.8, POST_FLAG_CURATED_OVERRIDE),
    ("继续", "攀登", "高峰", -0.30, 6.1, POST_FLAG_CURATED_OVERRIDE),
    ("继续", "攀登", "新高", -0.55, 5.5, POST_FLAG_CURATED_OVERRIDE),
    ("继续", "攀登", "珠峰", -0.68, 5.4, POST_FLAG_CURATED_OVERRIDE),
    ("代码", "开发", "环境", -0.35, 5.9, DOMAIN_IDE_TERMINAL | POST_FLAG_CURATED_OVERRIDE),
    ("代码", "开发", "工具", -0.45, 5.7, DOMAIN_IDE_TERMINAL | POST_FLAG_CURATED_OVERRIDE),
    ("代码", "开发", "接口", -0.52, 5.5, DOMAIN_IDE_TERMINAL | POST_FLAG_CURATED_OVERRIDE),
    ("代码", "开发", "文档", -0.62, 5.2, DOMAIN_IDE_TERMINAL | POST_FLAG_CURATED_OVERRIDE),
    ("前端", "开发", "工具", -0.40, 5.8, DOMAIN_IDE_TERMINAL | POST_FLAG_CURATED_OVERRIDE),
    ("前端", "开发", "环境", -0.48, 5.6, DOMAIN_IDE_TERMINAL | POST_FLAG_CURATED_OVERRIDE),
    ("前端", "开发", "框架", -0.55, 5.5, DOMAIN_IDE_TERMINAL | POST_FLAG_CURATED_OVERRIDE),
    ("前端", "开发", "组件", -0.62, 5.4, DOMAIN_IDE_TERMINAL | POST_FLAG_CURATED_OVERRIDE),
    ("后端", "开发", "接口", -0.36, 5.9, DOMAIN_IDE_TERMINAL | POST_FLAG_CURATED_OVERRIDE),
    ("后端", "开发", "服务", -0.44, 5.8, DOMAIN_IDE_TERMINAL | POST_FLAG_CURATED_OVERRIDE),
    ("后端", "开发", "环境", -0.54, 5.5, DOMAIN_IDE_TERMINAL | POST_FLAG_CURATED_OVERRIDE),
    ("后端", "开发", "文档", -0.64, 5.1, DOMAIN_IDE_TERMINAL | POST_FLAG_CURATED_OVERRIDE),
    ("地产", "开发", "商", -0.22, 6.8, POST_FLAG_CURATED_OVERRIDE),
    ("地产", "开发", "区", -0.58, 5.6, POST_FLAG_CURATED_OVERRIDE),
    ("地产", "开发", "项目", -0.68, 5.1, POST_FLAG_CURATED_OVERRIDE),
    ("商业", "开发", "商", -0.35, 6.0, POST_FLAG_CURATED_OVERRIDE),
    ("商业", "开发", "区", -0.48, 5.7, POST_FLAG_CURATED_OVERRIDE),
    ("商业", "开发", "项目", -0.60, 5.2, POST_FLAG_CURATED_OVERRIDE),
    ("性能", "优化", "方案", -0.42, 5.4, DOMAIN_IDE_TERMINAL | POST_FLAG_CURATED_OVERRIDE),
    ("性能", "优化", "latency", -0.50, 6.1, DOMAIN_IDE_TERMINAL | POST_FLAG_ENGLISH_OR_MIXED | POST_FLAG_CURATED_OVERRIDE),
    ("性能", "优化", "benchmark", -0.62, 5.8, DOMAIN_IDE_TERMINAL | POST_FLAG_ENGLISH_OR_MIXED | POST_FLAG_CURATED_OVERRIDE),
    ("我们", "继续", "推进", -0.45, 5.0, POST_FLAG_CURATED_OVERRIDE),
    ("我们", "继续", "优化", -0.52, 4.9, POST_FLAG_CURATED_OVERRIDE),
    ("我们", "明天", "上午", -0.45, 5.1, POST_FLAG_CURATED_OVERRIDE),
    ("我们", "明天", "下午", -0.52, 5.0, POST_FLAG_CURATED_OVERRIDE),
    ("我们", "明天", "见", -0.60, 5.2, POST_FLAG_CURATED_OVERRIDE),
    ("问题", "排查", "日志", -0.38, 6.2, DOMAIN_IDE_TERMINAL | POST_FLAG_CURATED_OVERRIDE),
    ("问题", "排查", "原因", -0.46, 5.9, POST_FLAG_CURATED_OVERRIDE),
    ("问题", "排查", "bug", -0.52, 6.0, DOMAIN_IDE_TERMINAL | POST_FLAG_ENGLISH_OR_MIXED | POST_FLAG_CURATED_OVERRIDE),
]

# IDE / terminal bilingual Chinese -> English technical collocations.
SEED_BILINGUAL_BIGRAMS: List[Tuple[str, List[str]]] = [
    ("优化", ["latency", "throughput", "memory", "benchmark", "cache", "pipeline"]),
    ("跑", ["benchmark", "test", "build", "script", "CI", "pytest"]),
    ("运行", ["benchmark", "test", "build", "server", "script", "Docker"]),
    ("提交", ["PR", "commit", "patch", "issue", "branch", "release"]),
    ("发起", ["PR", "issue", "review", "release"]),
    ("合并", ["PR", "branch", "main", "commit"]),
    ("排查", ["bug", "log", "crash", "error", "stacktrace", "latency"]),
    ("修复", ["bug", "issue", "crash", "regression", "warning"]),
    ("部署", ["Docker", "service", "worker", "release", "production", "staging"]),
    ("调用", ["API", "SDK", "RPC", "webhook", "endpoint", "CLI"]),
    ("接入", ["API", "SDK", "OAuth", "webhook", "Core ML", "MCP"]),
    ("配置", ["env", "CI", "YAML", "JSON", "TLS", "proxy"]),
    ("使用", ["Swift", "Core ML", "MLX", "Python", "Docker", "GitHub"]),
    ("重构", ["API", "module", "pipeline", "cache", "schema"]),
    ("编写", ["test", "README", "PR", "script", "spec", "doc"]),
    ("查看", ["log", "diff", "trace", "metrics", "status"]),
    ("监控", ["latency", "metrics", "error", "QPS", "CPU", "RSS"]),
    ("开启", ["debug", "cache", "flag", "logging", "trace"]),
    ("实现", ["API", "cache", "parser", "router", "trie"]),
    ("支持", ["JSON", "UTF-8", "macOS", "CLI", "async", "streaming"]),
    ("解析", ["JSON", "YAML", "TSV", "AST", "token", "header"]),
    ("构建", ["pipeline", "index", "binary", "bundle", "Docker"]),
]

# Extra modern Chinese 2-gram seeds complementing associations.tsv.
SEED_GENERAL_BIGRAMS: List[Tuple[str, List[str]]] = [
    ("排查", ["问题", "原因", "日志", "故障", "异常", "一下", "思路", "风险"]),
    ("重构", ["代码", "架构", "模块", "接口", "流程", "方案", "计划", "之后"]),
    ("实现", ["方案", "功能", "方式", "目标", "逻辑", "细节", "效果", "起来"]),
    ("开发", ["环境", "工具", "文档", "接口", "流程", "周期", "团队", "者", "成本", "人员", "商", "区"]),
    ("提交", ["代码", "记录", "审核", "时间", "信息", "申请", "失败", "成功", "修改"]),
    ("部署", ["环境", "流程", "方案", "文档", "脚本", "成功", "失败", "完成", "服务"]),
    ("调用", ["接口", "链", "栈", "失败", "次数", "方式", "参数", "超时", "关系"]),
    ("跑", ["起来", "测试", "一遍", "一下", "流程", "数据", "实验", "通"]),
    ("配置", ["文件", "项", "参数", "环境", "信息", "中心", "好了", "错误", "表"]),
    ("监控", ["指标", "告警", "日志", "系统", "平台", "数据", "面板", "范围"]),
    ("解析", ["失败", "器", "结果", "错误", "格式", "逻辑", "速度", "规则"]),
    ("构建", ["失败", "成功", "脚本", "时间", "工具", "产物", "速度", "流程"]),
    ("编写", ["测试", "文档", "代码", "脚本", "说明", "规则", "用例", "报告"]),
    ("查看", ["日志", "详情", "结果", "记录", "文档", "状态", "列表", "一下"]),
    ("修复", ["问题", "漏洞", "缺陷", "逻辑", "之后", "方案", "完成", "记录"]),
    ("合并", ["分支", "请求", "代码", "冲突", "之后", "到", "提交", "方案"]),
    ("性能", ["优化", "测试", "指标", "提升", "问题", "开销", "瓶颈", "分析", "对比"]),
    ("内存", ["占用", "泄漏", "对齐", "映射", "上限", "开销", "抖动", "分布"]),
    ("延迟", ["优化", "指标", "目标", "问题", "较高", "降低", "测试", "统计"]),
    ("词表", ["结构", "构建", "清洗", "压缩", "大小", "索引", "覆盖率", "更新"]),
    ("联想", ["词", "能力", "功能", "效果", "策略", "引擎", "触发", "质量"]),
    ("语料", ["清洗", "库", "质量", "构建", "规模", "过滤", "来源", "统计"]),
    ("模型", ["权重", "训练", "推理", "量化", "评估", "参数", "结构", "版本", "压缩"]),
    ("候选", ["词", "栏", "排序", "列表", "集合", "分布", "质量", "重排"]),
]


def is_all_han(text: str) -> bool:
    return bool(text) and bool(HAN_CHAR_RE.match(text))


def is_ascii_or_mixed(text: str) -> bool:
    return any(("a" <= ch <= "z") or ("A" <= ch <= "Z") for ch in text)


def word_flags_for(word: str) -> int:
    flags = 0
    if is_all_han(word):
        flags |= WORD_FLAG_ALL_HAN
    if is_ascii_or_mixed(word):
        flags |= WORD_FLAG_ENGLISH_OR_MIXED
    if word in FUNCTION_WORDS:
        flags |= WORD_FLAG_FUNCTION_WORD
    if word in SENTENCE_ENDING_PARTICLES:
        flags |= WORD_FLAG_SENTENCE_ENDING
    return flags


def is_boilerplate_line(line: str) -> bool:
    return any(pat.search(line) for pat in BOILERPLATE_PATTERNS)


def load_pinyin_dict_unigrams(path: Path, max_words: int) -> Dict[str, int]:
    """Read pinyin_simp.dict.yaml strictly for vocabulary & unigram priors."""
    weights: Dict[str, int] = {}
    if not path.is_file():
        return weights
    past_header = False
    with path.open("r", encoding="utf-8", errors="ignore") as f:
        for raw in f:
            line = raw.strip()
            if line == "...":
                past_header = True
                continue
            if not past_header or not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 2:
                continue
            word = parts[0].strip()
            if not word or not (1 <= len(word) <= 6) or not is_all_han(word):
                continue
            try:
                w = int(parts[2]) if len(parts) >= 3 else 0
            except ValueError:
                w = 0
            if len(word) == 1 and w < 50:
                continue
            if w > weights.get(word, -1):
                weights[word] = w
    if max_words > 0 and len(weights) > max_words:
        top = sorted(weights.items(), key=lambda kv: (-kv[1], kv[0]))[:max_words]
        return dict(top)
    return weights


def load_associations_tsv(path: Path) -> Dict[str, List[str]]:
    table: Dict[str, List[str]] = {}
    if not path.is_file():
        return table
    with path.open("r", encoding="utf-8", errors="ignore") as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t", 1)
            if len(parts) != 2:
                continue
            trigger = parts[0].strip()
            if not trigger:
                continue
            seen: Set[str] = set(table.get(trigger, []))
            values = table.setdefault(trigger, [])
            for item in parts[1].split(","):
                word = item.strip()
                if word and word not in seen and (trigger, word) not in BLOCKLIST_PAIRS:
                    seen.add(word)
                    values.append(word)
    return table


def load_protected_terms(lexicon_dir: Path) -> Set[str]:
    terms: Set[str] = set()
    common = lexicon_dir / "common-phrases.tsv"
    if common.is_file():
        for raw in common.read_text(encoding="utf-8", errors="ignore").splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) >= 2 and parts[1].strip():
                terms.add(parts[1].strip())
    for name in ("tech-terms.tsv", "proper-nouns.tsv"):
        p = lexicon_dir / name
        if p.is_file():
            for raw in p.read_text(encoding="utf-8", errors="ignore").splitlines():
                line = raw.strip()
                if not line or line.startswith("#"):
                    continue
                parts = line.split("\t")
                if len(parts) >= 2 and parts[1].strip():
                    terms.add(parts[1].strip())
    term_zh = lexicon_dir / "term-zh.tsv"
    if term_zh.is_file():
        for raw in term_zh.read_text(encoding="utf-8", errors="ignore").splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) >= 2:
                if parts[0].strip():
                    terms.add(parts[0].strip())
                if parts[1].strip():
                    terms.add(parts[1].strip())
    return terms


class Segmenter:
    """Dictionary-guided forward max-match segmenter (uses jieba if installed)."""

    def __init__(self, vocab: Set[str], protected: Set[str]) -> None:
        self.vocab = {w for w in (vocab | protected) if 1 <= len(w) <= 6}
        self.first_char_max_len: Dict[str, int] = {}
        for w in self.vocab:
            ch = w[0]
            ln = min(len(w), 4 if w not in protected else 6)
            if ln > self.first_char_max_len.get(ch, 1):
                self.first_char_max_len[ch] = ln
        self.use_jieba = jieba is not None
        if self.use_jieba:
            for term in protected:
                if is_all_han(term) and len(term) >= 2:
                    jieba.add_word(term, freq=10000)

    def segment_clause(self, clause: str) -> List[str]:
        tokens: List[str] = []
        for span in HAN_OR_TECH_TOKEN_RE.findall(clause):
            if is_all_han(span):
                if self.use_jieba:
                    for tok in jieba.cut(span):  # type: ignore[union-attr]
                        tok = tok.strip()
                        if 1 <= len(tok) <= 6 and is_all_han(tok):
                            tokens.append(tok)
                else:
                    tokens.extend(self._fmm(span))
            elif ASCII_TECH_RE.match(span) and len(span) >= 2:
                tokens.append(span)
        return tokens

    def _fmm(self, text: str) -> List[str]:
        out: List[str] = []
        vocab = self.vocab
        fmax = self.first_char_max_len
        i = 0
        n = len(text)
        while i < n:
            max_l = fmax.get(text[i], 1)
            matched = None
            if max_l > 1:
                upper = n if i + max_l > n else i + max_l
                for j in range(upper, i + 1, -1):
                    cand = text[i:j]
                    if cand in vocab:
                        matched = cand
                        break
            if matched is not None:
                out.append(matched)
                i += len(matched)
            else:
                out.append(text[i])
                i += 1
        return out


def iter_corpus_lines(paths: Sequence[Path]) -> Iterable[str]:
    for path in paths:
        if path.is_dir():
            files = sorted(p for p in path.rglob("*") if p.is_file() and p.suffix in {".txt", ".jsonl", ".md", ".tsv"})
        elif path.is_file():
            files = [path]
        else:
            print(f"warning: corpus path not found: {path}", file=sys.stderr)
            continue
        for fp in files:
            with fp.open("r", encoding="utf-8", errors="ignore") as f:
                if fp.suffix == ".jsonl":
                    for raw in f:
                        raw = raw.strip()
                        if not raw:
                            continue
                        try:
                            obj = json.loads(raw)
                        except json.JSONDecodeError:
                            continue
                        text = obj.get("text") or obj.get("content") or ""
                        if isinstance(text, str) and text.strip():
                            yield text
                else:
                    for raw in f:
                        raw = raw.strip()
                        if raw:
                            yield raw


def dunning_llr(k11: float, c1: float, c2: float, total: float) -> float:
    """Dunning log-likelihood ratio (G^2) for bigram independence."""
    if total <= 0 or k11 <= 0 or c1 <= 0 or c2 <= 0:
        return 0.0
    k12 = max(0.0, c1 - k11)
    k21 = max(0.0, c2 - k11)
    k22 = max(0.0, total - c1 - c2 + k11)

    def xlogx(x: float) -> float:
        return x * math.log(x) if x > 0 else 0.0

    row1 = k11 + k12
    row2 = k21 + k22
    col1 = k11 + k21
    col2 = k12 + k22
    n = row1 + row2
    if n <= 0:
        return 0.0
    g2 = 2.0 * (
        xlogx(k11) + xlogx(k12) + xlogx(k21) + xlogx(k22)
        - xlogx(row1) - xlogx(row2) - xlogx(col1) - xlogx(col2)
        + xlogx(n)
    )
    return max(0.0, g2)


def clamp(val: float, lo: float, hi: float) -> float:
    return lo if val < lo else (hi if val > hi else val)


def build(args: argparse.Namespace) -> None:
    root = Path(args.repo_root).resolve()
    lexicon_dir = root / "Resources/InputMethod/Lexicon"
    rime_dict = root / "Resources/InputMethod/RimeData/pinyin_simp.dict.yaml"

    if args.profile == "core":
        max_vocab = 60_000
        max_bigrams_total = 260_000
        max_trigrams_total = 60_000
        per_bi_corpus = 16
        per_tri_corpus = 8
    else:
        max_vocab = 120_000
        max_bigrams_total = 1_000_000
        max_trigrams_total = 500_000
        per_bi_corpus = 24
        per_tri_corpus = 12

    dict_weights = load_pinyin_dict_unigrams(rime_dict, max_vocab - 4_000)
    protected = load_protected_terms(lexicon_dir)
    curated = load_associations_tsv(lexicon_dir / "associations.tsv")

    # Initialize unigram log10 probabilities from pinyin_simp weights.
    total_dict_weight = float(sum(max(1, w) for w in dict_weights.values())) or 1.0
    unigram_logp: Dict[str, float] = {}
    for word, w in dict_weights.items():
        unigram_logp[word] = clamp(math.log10(max(1.0, float(w)) / total_dict_weight), -9.5, -0.5)

    def ensure_unigram(word: str, default_lp: float = -5.0) -> None:
        if word not in unigram_logp:
            unigram_logp[word] = default_lp

    # Optional external modern Chinese corpus statistics.
    uni_counts: Counter[str] = Counter()
    bi_counts: Counter[Tuple[str, str]] = Counter()
    tri_counts: Counter[Tuple[str, str, str]] = Counter()
    bigram_targets_by_prev: Dict[str, Counter[str]] = defaultdict(Counter)
    trigram_targets_by_pair: Dict[Tuple[str, str], Counter[str]] = defaultdict(Counter)
    continuation_types: Counter[str] = Counter()  # Kneser-Ney unique predecessors

    corpus_paths = [Path(p) for p in args.corpus] if args.corpus else []
    if corpus_paths:
        seg = Segmenter(set(dict_weights.keys()), protected)
        print(
            f"Ingesting corpus paths={len(corpus_paths)} backend={'jieba' if seg.use_jieba else 'fmm'}...",
            file=sys.stderr,
        )
        for line in iter_corpus_lines(corpus_paths):
            if is_boilerplate_line(line):
                continue
            for clause in CLAUSE_SPLIT_RE.split(line):
                clause = clause.strip()
                if len(clause) < 2:
                    continue
                tokens = seg.segment_clause(clause)
                if len(tokens) < 2:
                    continue
                for tok in tokens:
                    uni_counts[tok] += 1
                for i in range(len(tokens) - 1):
                    w1, w2 = tokens[i], tokens[i + 1]
                    if w1 == w2 or (w1, w2) in BLOCKLIST_PAIRS:
                        continue
                    bi_counts[(w1, w2)] += 1
                    bigram_targets_by_prev[w1][w2] += 1
                for i in range(len(tokens) - 2):
                    w0, w1, w2 = tokens[i], tokens[i + 1], tokens[i + 2]
                    if w1 == w2 or (w1, w2) in BLOCKLIST_PAIRS:
                        continue
                    tri_counts[(w0, w1, w2)] += 1
                    trigram_targets_by_pair[(w0, w1)][w2] += 1

        for (_, w2), c in bi_counts.items():
            if c >= 1:
                continuation_types[w2] += 1

        total_tokens = float(sum(uni_counts.values()))
        if total_tokens > 0:
            for word, count in uni_counts.most_common(max_vocab):
                lp = clamp(math.log10(count / total_tokens), -9.5, -0.5)
                if word in unigram_logp:
                    unigram_logp[word] = max(unigram_logp[word], lp)
                else:
                    unigram_logp[word] = lp

    # Collect final bigrams: (w1 -> {next: (log10p, pmi, flags)})
    bigrams: Dict[str, Dict[str, Tuple[float, float, int]]] = defaultdict(dict)
    trigrams: Dict[Tuple[str, str], Dict[str, Tuple[float, float, int]]] = defaultdict(dict)

    # 1. Corpus statistical bigrams (Modified Kneser-Ney interpolation + PMI/LLR filtering).
    if bi_counts:
        total_tokens = float(sum(uni_counts.values())) or 1.0
        total_unique_bi = float(sum(continuation_types.values())) or 1.0
        discount = 0.75
        for w1, target_map in bigram_targets_by_prev.items():
            # Never emit non-curated bigrams triggered by sentence-ending particles.
            if w1 in SENTENCE_ENDING_PARTICLES or w1 in CORPUS_TARGET_STOP_CHARS:
                continue
            if len(w1) == 1 and w1 not in {"跑", "提", "改", "写", "做", "看", "查", "找", "用", "问", "选", "学"}:
                continue
            c_w1 = float(uni_counts[w1])
            if c_w1 < 4:
                continue
            unique_next = len(target_map)
            alpha = (discount * unique_next) / c_w1
            for w2, c_12 in target_map.items():
                if c_12 < 3 or (w1, w2) in BLOCKLIST_PAIRS:
                    continue
                if w2 in CORPUS_TARGET_STOP_CHARS or w2 in SENTENCE_ENDING_PARTICLES or w2 in CORPUS_ARTIFACT_TARGETS:
                    continue
                if w2.startswith(CORPUS_BAD_PREFIXES) or w2.endswith(CORPUS_BAD_SUFFIXES):
                    continue
                if not is_all_han(w2) or not (1 <= len(w2) <= 4):
                    continue
                c_w2 = float(uni_counts[w2])
                p_cont = max(1e-8, float(continuation_types[w2]) / total_unique_bi)
                p_kn = max(c_12 - discount, 0.0) / c_w1 + alpha * p_cont
                log10p = clamp(math.log10(max(p_kn, 1e-10)), -9.5, -0.05)
                p_joint = float(c_12) / total_tokens
                p_indep = (c_w1 / total_tokens) * (c_w2 / total_tokens)
                pmi = math.log2(p_joint / max(p_indep, 1e-15))
                llr = dunning_llr(float(c_12), c_w1, c_w2, total_tokens)

                is_func = w2 in FUNCTION_WORDS
                if is_func:
                    if pmi <= 1.8 or llr <= 40.0:
                        continue
                elif len(w2) == 1:
                    if pmi < 2.2 or llr < 40.0:
                        continue
                else:
                    if pmi < 0.8 or llr < 18.0:
                        continue

                flags = DOMAIN_GENERAL
                if is_func:
                    flags |= POST_FLAG_FUNCTION_WORD
                bigrams[w1][w2] = (log10p, clamp(pmi, -6.4, 19.0), flags)
                ensure_unigram(w1)
                ensure_unigram(w2)

        # Corpus trigrams (require cleaner multi-char context and >=3 observations).
        for (w0, w1), target_map in trigram_targets_by_pair.items():
            if w1 in SENTENCE_ENDING_PARTICLES or w1 in CORPUS_TARGET_STOP_CHARS:
                continue
            if w0 in CORPUS_TARGET_STOP_CHARS or w0 in SENTENCE_ENDING_PARTICLES:
                continue
            if not is_all_han(w0) or not is_all_han(w1) or len(w1) < 2:
                continue
            c_01 = float(bi_counts.get((w0, w1), 0))
            if c_01 < 4:
                continue
            unique_next = len(target_map)
            alpha = (discount * unique_next) / c_01
            for w2, c_012 in target_map.items():
                if c_012 < 3 or (w1, w2) in BLOCKLIST_PAIRS:
                    continue
                if not is_all_han(w2) or len(w2) < 2 or len(w2) > 4:
                    continue
                if w2 in FUNCTION_WORDS or w2 in CORPUS_TARGET_STOP_CHARS or w2 in SENTENCE_ENDING_PARTICLES or w2 in CORPUS_ARTIFACT_TARGETS:
                    continue
                if w2.startswith(CORPUS_BAD_PREFIXES) or w2.endswith(CORPUS_BAD_SUFFIXES):
                    continue
                bi_lp = bigrams.get(w1, {}).get(w2, (-3.0, 0.0, 0))[0]
                p_kn = max(c_012 - discount, 0.0) / c_01 + alpha * (10.0 ** bi_lp)
                log10p = clamp(math.log10(max(p_kn, 1e-10)), -9.5, -0.05)
                c_w2 = float(uni_counts[w2]) or 1.0
                pmi = clamp(math.log2((c_012 / c_01) / (c_w2 / total_tokens)), -6.4, 19.0)
                if pmi < 1.2:
                    continue
                trigrams[(w0, w1)][w2] = (log10p, pmi, DOMAIN_GENERAL)

    # 2. Merge curated associations.tsv (highest-confidence anchors).
    for trigger, nexts in curated.items():
        if trigger in SENTENCE_ENDING_PARTICLES:
            continue
        ensure_unigram(trigger, -4.2)
        for rank, word in enumerate(nexts):
            if (trigger, word) in BLOCKLIST_PAIRS:
                continue
            ensure_unigram(word, -4.4)
            log10p = clamp(-0.35 - 0.14 * rank, -3.5, -0.15)
            pmi = clamp(6.0 - 0.35 * rank, 1.8, 10.0)
            flags = DOMAIN_GENERAL | POST_FLAG_CURATED_OVERRIDE
            if is_ascii_or_mixed(word):
                flags |= POST_FLAG_ENGLISH_OR_MIXED
            if word in FUNCTION_WORDS:
                flags |= POST_FLAG_FUNCTION_WORD
                # Curated particles still keep modest PMI so non-stopword content wins.
                pmi = min(pmi, 3.0)
            existing = bigrams[trigger].get(word)
            if existing is None or log10p > existing[0] or (existing[2] & POST_FLAG_CURATED_OVERRIDE) == 0:
                bigrams[trigger][word] = (log10p, pmi, flags)

    # 3. Merge built-in modern Chinese 2-gram seeds (fill gaps not already curated).
    for trigger, nexts in SEED_GENERAL_BIGRAMS:
        ensure_unigram(trigger, -4.3)
        for rank, word in enumerate(nexts):
            if (trigger, word) in BLOCKLIST_PAIRS:
                continue
            ensure_unigram(word, -4.5)
            if word in bigrams[trigger]:
                continue
            log10p = clamp(-0.42 - 0.13 * rank, -3.2, -0.25)
            pmi = clamp(5.6 - 0.3 * rank, 2.0, 9.0)
            flags = DOMAIN_GENERAL | POST_FLAG_CURATED_OVERRIDE
            if word in FUNCTION_WORDS:
                flags |= POST_FLAG_FUNCTION_WORD
            bigrams[trigger][word] = (log10p, pmi, flags)

    # 4. Merge IDE/terminal bilingual collocations (domain=ideTerminal, englishOrMixed).
    for trigger, nexts in SEED_BILINGUAL_BIGRAMS:
        ensure_unigram(trigger, -4.3)
        for rank, word in enumerate(nexts):
            if (trigger, word) in BLOCKLIST_PAIRS:
                continue
            ensure_unigram(word, -5.2)
            log10p = clamp(-0.48 - 0.14 * rank, -3.0, -0.3)
            pmi = clamp(6.4 - 0.3 * rank, 2.5, 10.5)
            flags = DOMAIN_IDE_TERMINAL | POST_FLAG_ENGLISH_OR_MIXED | POST_FLAG_CURATED_OVERRIDE
            bigrams[trigger][word] = (log10p, pmi, flags)

    # 5. Merge context-sensitive 3-gram seeds.
    for w0, w1, nxt, lp, pmi, flags in SEED_TRIGRAMS:
        if (w1, nxt) in BLOCKLIST_PAIRS:
            continue
        ensure_unigram(w0, -4.5)
        ensure_unigram(w1, -4.2)
        ensure_unigram(nxt, -4.5)
        trigrams[(w0, w1)][nxt] = (lp, pmi, flags)

    # Guarantee every word referenced by bigrams/trigrams exists in unigram_logp.
    for w1, m in bigrams.items():
        ensure_unigram(w1, -5.0)
        for w2 in m:
            ensure_unigram(w2, -5.0)
    for (w0, w1), m in trigrams.items():
        ensure_unigram(w0, -5.0)
        ensure_unigram(w1, -5.0)
        for w2 in m:
            ensure_unigram(w2, -5.0)

    # Prune per-context posting lists: top-24 bigram, top-12 trigram.
    def sort_key(item: Tuple[str, Tuple[float, float, int]]) -> Tuple[int, float, str]:
        word, (lp, pmi, flags) = item
        curated_rank = 1 if (flags & POST_FLAG_CURATED_OVERRIDE) else 0
        combined = lp + 0.08 * pmi
        return (-curated_rank, -combined, word)

    pruned_bigrams: Dict[str, List[Tuple[str, float, float, int]]] = {}
    for w1, m in bigrams.items():
        has_curated = any((fl & POST_FLAG_CURATED_OVERRIDE) != 0 for (_lp, _pmi, fl) in m.values())
        cap = 24 if has_curated else per_bi_corpus
        ordered = sorted(m.items(), key=sort_key)[:cap]
        pruned_bigrams[w1] = [(w, lp, pmi, fl) for w, (lp, pmi, fl) in ordered]

    # Global bigram cap
    all_bi_count = sum(len(v) for v in pruned_bigrams.values())
    if all_bi_count > max_bigrams_total:
        flat = [
            (w1, w2, lp, pmi, fl)
            for w1, items in pruned_bigrams.items()
            for (w2, lp, pmi, fl) in items
        ]
        flat.sort(key=lambda r: (-(1 if (r[4] & POST_FLAG_CURATED_OVERRIDE) else 0), -(r[2] + 0.08 * r[3]), r[0], r[1]))
        flat = flat[:max_bigrams_total]
        pruned_bigrams = defaultdict(list)
        for w1, w2, lp, pmi, fl in flat:
            pruned_bigrams[w1].append((w2, lp, pmi, fl))

    pruned_trigrams: Dict[Tuple[str, str], List[Tuple[str, float, float, int]]] = {}
    for key, m in trigrams.items():
        has_curated = any((fl & POST_FLAG_CURATED_OVERRIDE) != 0 for (_lp, _pmi, fl) in m.values())
        cap = 12 if has_curated else per_tri_corpus
        ordered = sorted(m.items(), key=sort_key)[:cap]
        pruned_trigrams[key] = [(w, lp, pmi, fl) for w, (lp, pmi, fl) in ordered]

    all_tri_count = sum(len(v) for v in pruned_trigrams.values())
    if all_tri_count > max_trigrams_total:
        flat_tri = [
            (k[0], k[1], w2, lp, pmi, fl)
            for k, items in pruned_trigrams.items()
            for (w2, lp, pmi, fl) in items
        ]
        flat_tri.sort(key=lambda r: (-(1 if (r[5] & POST_FLAG_CURATED_OVERRIDE) else 0), -(r[3] + 0.08 * r[4]), r[0], r[1], r[2]))
        flat_tri = flat_tri[:max_trigrams_total]
        pruned_trigrams = defaultdict(list)
        for w0, w1, w2, lp, pmi, fl in flat_tri:
            pruned_trigrams[(w0, w1)].append((w2, lp, pmi, fl))

    # Write intermediate TSV.
    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with out_path.open("w", encoding="utf-8", newline="\n") as out:
        out.write(f"# Linghan association N-gram TSV (profile={args.profile})\n")
        for word in sorted(unigram_logp.keys()):
            out.write(f"U\t{word}\t{unigram_logp[word]:.5f}\t{word_flags_for(word)}\n")
        for w1 in sorted(pruned_bigrams.keys()):
            for w2, lp, pmi, fl in pruned_bigrams[w1]:
                out.write(f"B\t{w1}\t{w2}\t{lp:.5f}\t{pmi:.4f}\t{fl}\n")
        for w0, w1 in sorted(pruned_trigrams.keys()):
            for w2, lp, pmi, fl in pruned_trigrams[(w0, w1)]:
                out.write(f"T\t{w0}\t{w1}\t{w2}\t{lp:.5f}\t{pmi:.4f}\t{fl}\n")

    final_bi = sum(len(v) for v in pruned_bigrams.values())
    final_tri = sum(len(v) for v in pruned_trigrams.values())
    print(
        f"Wrote {out_path}: vocab={len(unigram_logp)} bigrams={final_bi} "
        f"(triggers={len(pruned_bigrams)}) trigrams={final_tri} (keys={len(pruned_trigrams)})"
    )


def main() -> None:
    parser = argparse.ArgumentParser(description="Build cleaned Chinese/bilingual association N-gram TSV.")
    parser.add_argument(
        "--repo-root",
        default=str(Path(__file__).resolve().parents[2]),
        help="Repository root directory.",
    )
    parser.add_argument(
        "--corpus",
        nargs="*",
        default=[],
        help="Optional external modern Chinese corpus files/directories (txt/jsonl/md).",
    )
    parser.add_argument(
        "--profile",
        choices=("core", "full"),
        default="core",
        help="Vocabulary/posting cap profile (core=bundled, full=user-installed).",
    )
    parser.add_argument(
        "--output",
        default="/tmp/linghan_assoc_core.tsv",
        help="Output intermediate TSV path.",
    )
    args = parser.parse_args()
    build(args)


if __name__ == "__main__":
    main()
