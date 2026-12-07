#!/usr/bin/env python3
"""Generate deterministic synthetic Pane vaults under ~/Pane-scratch-bench.

Vaults:
  v200    -    200 notes, 5,120 B each (~1 MB)
  v2000   -  2,000 notes, 5,120 B each (~10 MB)
  v10000  - 10,000 notes, 5,120 B each (~50 MB, design vault)
  v50000  - 50,000 notes, 5,120 B each (~250 MB, stress vault)
  v1mb    -      3 notes, newest is a 1,048,576 B (1 MiB) Markdown note

Positive controls (verified on every vault of size N in {200, 2000, 10000, 50000}):
  - ""           -> N notes
  - "zephyr"     -> 10 title matches (notes 11..20)
  - "zephyrk"    -> 1 title match (note 15)
  - "quasarx"    -> N / 100 body matches (i % 100 == 25)
  - "quasarxy"   -> N / 200 body matches (i % 200 == 25)
  - "雪"         -> N / 100 body matches (i % 100 == 0)
  - "東"         -> N / 100 body matches (i % 100 == 50)
  - "東京"       -> N / 200 body matches (i % 200 == 50)
  - "absentxyz"  -> 0 matches

All normal titles and filenames avoid the letters q, x, z, k and CJK characters so body
queries never match titles/filenames by subsequence, and title queries never match bodies.
Each note has a realistic ~320-byte unwrapped first body paragraph (exercising preview
extraction) followed by structured Markdown sections, bullet lists, and paragraphs totaling
exactly 5,120 UTF-8 bytes with a single trailing newline.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import pathlib
import stat
import sys
import time

MANIFEST_VERSION = 1
NOTE_BYTES = 5120
ONE_MB_BYTES = 1024 * 1024
DEFAULT_SIZES = [200, 2000, 10000, 50000]

# Fixed reference epoch for deterministic filenames and mtimes (2026-12-06 12:00:00 UTC).
BASE_EPOCH = int(dt.datetime(2026, 12, 6, 12, 0, 0, tzinfo=dt.timezone.utc).timestamp())

# Filler paragraphs deliberately omit q, x, z, CJK, and any needle substring.
FIRST_PARA = (
    "This note captures the afternoon planning session covering storage layout, "
    "incremental file updates, latency budgets, and local folder ownership. "
    "We reviewed the core premise that ordinary markdown files stay readable in "
    "any editor while the panel remains responsive during everyday capture and "
    "navigation across large personal archives."
)

BODY_BLOCKS = [
    (
        "## Overview\n\n"
        "A flat folder of plain markdown documents keeps synchronization simple and "
        "predictable. Each file holds its own heading, body paragraphs, and trailing "
        "newline without hidden metadata headers or proprietary wrappers.\n\n"
    ),
    (
        "## Field Notes\n\n"
        "- Measure physical footprint rather than resident size on every run.\n"
        "- Keep background scans away from the serial write path during saves.\n"
        "- Record display scale alongside graphics memory readings.\n"
        "- Verify positive match counts before trusting timing distributions.\n\n"
    ),
    (
        "## Follow-up\n\n"
        "During the review we compared cold launch responsiveness, warm summon "
        "behavior, and switcher filtering under realistic archive sizes. Long prose "
        "paragraphs wrap naturally in the editor without hard line breaks, and "
        "multiple sections separate ideas cleanly for reading later.\n\n"
    ),
]

FILLER_LINE = (
    "Plain prose line for realistic archive density with ordinary words, "
    "punctuation, numbers 12345, and balanced paragraph rhythm.\n"
)


def open_safe_root_fd(root: pathlib.Path) -> tuple[pathlib.Path, int]:
    home = pathlib.Path.home().resolve()
    canonical_root = home / "Pane-scratch-bench"
    if canonical_root.is_symlink():
        sys.exit(f"REFUSING symlinked canonical bench root: {canonical_root}")
    raw = pathlib.Path(os.path.expanduser(str(root)))
    cur = raw
    while True:
        if cur.is_symlink():
            sys.exit(f"REFUSING symlink component in bench root: {cur}")
        if cur == cur.parent or cur == canonical_root:
            break
        cur = cur.parent
    resolved = raw.resolve()
    expected = canonical_root.resolve()
    if resolved != expected and expected not in resolved.parents:
        sys.exit(f"REFUSING to write outside {expected}: got {resolved}")
    for forbidden in ("CloudDocs", "Mobile Documents", "Documents/Pane", "Application Support"):
        if forbidden in str(resolved):
            sys.exit(f"REFUSING forbidden path segment '{forbidden}' in {resolved}")

    # Open canonical ~/Pane-scratch-bench relative to home_fd with O_NOFOLLOW, then walk any
    # relative sub-components descriptor-by-descriptor.
    home_fd = os.open(home, os.O_RDONLY | os.O_DIRECTORY)
    try:
        try:
            os.mkdir("Pane-scratch-bench", mode=0o755, dir_fd=home_fd)
        except FileExistsError:
            pass
        cur_fd = os.open("Pane-scratch-bench", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=home_fd)
    finally:
        os.close(home_fd)

    rel = resolved.relative_to(expected)
    for part in rel.parts:
        try:
            os.mkdir(part, mode=0o755, dir_fd=cur_fd)
        except FileExistsError:
            pass
        nxt = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=cur_fd)
        os.close(cur_fd)
        cur_fd = nxt
    return resolved, cur_fd


def expected_counts(n: int) -> dict[str, int]:
    return {
        "": n,
        "zephyr": min(10, max(0, n - 10)),
        "zephyrk": 1 if n >= 15 else 0,
        "session": n,
        "quasarx": n // 100,
        "quasarxy": n // 200,
        "q": n // 100,
        "j": 0,
        "qu": n // 100,
        "jq": 0,
        "雪": n // 100,
        "東": n // 100,
        "東京": n // 200,
        "absentxyz": 0,
    }


def make_note_content(i: int, target_bytes: int = NOTE_BYTES) -> tuple[str, bytes]:
    # Stagger timestamps across 180 days so recency bands (Today/Yesterday/This week/months)
    # are populated, with the highest index being the newest note.
    # For 1..n, offset is computed by caller; here we return (slug, bytes).
    if i == 15:
        title = f"# Zephyrk Log {i:02d}"
        slug = f"zephyrk-log-{i:02d}"
    elif 11 <= i <= 20:
        title = f"# Zephyr Log {i:02d}"
        slug = f"zephyr-log-{i:02d}"
    else:
        title = f"# Note {i:05d} — Field Log"
        slug = f"note-{i:05d}"

    needles: list[str] = []
    if i % 100 == 0:
        needles.append("Winter marker: 雪 appears in this section.")
    if i % 100 == 50:
        if i % 200 == 50:
            needles.append("City marker: 東京 appears in this section.")
        else:
            needles.append("Direction marker: 東 appears in this section.")
    if i % 100 == 25:
        if i % 200 == 25:
            needles.append("Signal marker: quasarxy appears in this section.")
        else:
            needles.append("Signal marker: quasarx appears in this section.")

    parts = [title, "\n\n", FIRST_PARA, "\n\n"]
    if needles:
        parts.append("## Markers\n\n")
        for line in needles:
            parts.append(line + "\n")
        parts.append("\n")
    parts.extend(BODY_BLOCKS)

    prefix = "".join(parts).encode("utf-8")
    filler_b = FILLER_LINE.encode("utf-8")

    if len(prefix) >= target_bytes:
        # Should never happen for 5120 B; guard anyway.
        trimmed = prefix[: target_bytes - 1].decode("utf-8", errors="ignore").rstrip("\n") + "\n"
        return slug, trimmed.encode("utf-8")

    chunks = [prefix]
    cur = len(prefix)
    # Repeat filler lines while leaving at least 2 bytes (or exact fit) for a clean final line.
    while cur + len(filler_b) <= target_bytes - 2 or cur + len(filler_b) == target_bytes:
        chunks.append(filler_b)
        cur += len(filler_b)

    rem = target_bytes - cur
    if rem > 0:
        assert rem >= 2, f"unexpected remainder {rem}"
        # Pad the final line with ordinary lowercase ASCII letters (no q/x/z/k) + '\n'.
        pad_unit = b"ordinary archival prose padding words "
        pad = (pad_unit * ((rem // len(pad_unit)) + 2))[: rem - 1]
        # Avoid trailing whitespace before newline.
        if pad.endswith(b" "):
            pad = pad[:-1] + b"."
        chunks.append(pad + b"\n")

    raw = b"".join(chunks)
    assert len(raw) == target_bytes, f"note {i}: len={len(raw)} != {target_bytes}"
    assert raw.endswith(b"\n") and not raw.endswith(b"\n\n")
    return slug, raw


def verify_manifest(root_fd: int, vault_name: str, expected: dict) -> bool:
    try:
        dir_fd = os.open(vault_name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=root_fd)
    except OSError:
        return False
    try:
        try:
            mfd = os.open(".bench-manifest.json", os.O_RDONLY | os.O_NOFOLLOW, dir_fd=dir_fd)
        except OSError:
            return False
        try:
            with os.fdopen(mfd, "r", encoding="utf-8") as f:
                data = json.load(f)
        except Exception:
            return False
        if data != expected:
            return False
        # Count regular non-symlink .md files, verify exact expected byte sizes (catching any
        # note left mutated by an interrupted/killed bench run), and refuse any symlinked entry.
        md_count = 0
        expected_size = expected.get("bytes_per_note")
        big_name = expected.get("big_note")
        big_size = expected.get("big_note_bytes")
        newest_name = None
        newest_mtime = -1.0
        for entry in os.scandir(dir_fd):
            if entry.is_symlink():
                sys.exit(f"REFUSING symlinked entry inside bench vault {vault_name}: {entry.name}")
            if entry.name.endswith(".md") and entry.is_file(follow_symlinks=False):
                st = entry.stat(follow_symlinks=False)
                if expected_size is not None and st.st_size != expected_size:
                    return False
                if big_name is not None:
                    want = big_size if entry.name == big_name else NOTE_BYTES
                    if st.st_size != want:
                        return False
                if st.st_mtime > newest_mtime or (st.st_mtime == newest_mtime and (newest_name is None or entry.name > newest_name)):
                    newest_mtime = st.st_mtime
                    newest_name = entry.name
                md_count += 1
        if md_count != expected["notes"]:
            return False
        # Also verify the newest note's exact content for sized vaults (catches same-length overwrites).
        if expected.get("kind") == "sized" and newest_name is not None:
            _, want_bytes = make_note_content(expected["notes"], NOTE_BYTES)
            nfd = os.open(newest_name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=dir_fd)
            try:
                with os.fdopen(nfd, "rb") as nf:
                    if nf.read() != want_bytes:
                        return False
            except OSError:
                return False
        return True
    finally:
        os.close(dir_fd)


def write_file_in_dir(dir_fd: int, name: str, data: bytes, mtime: int | None = None) -> None:
    if "/" in name or name in ("", ".", ".."):
        sys.exit(f"REFUSING non-basename file target: {name}")
    fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=dir_fd)
    try:
        view = memoryview(data)
        written = 0
        while written < len(view):
            written += os.write(fd, view[written:])
        if mtime is not None:
            os.utime(fd, (mtime, mtime))
    finally:
        os.close(fd)


def open_clean_vault_fd(root_fd: int, vault_name: str) -> int:
    if "/" in vault_name or vault_name in ("", ".", ".."):
        sys.exit(f"REFUSING non-basename vault name: {vault_name}")
    try:
        os.mkdir(vault_name, mode=0o755, dir_fd=root_fd)
    except FileExistsError:
        pass
    # Open relative to root_fd with O_NOFOLLOW and keep the descriptor open through generation so
    # no path or symlink swap can redirect cleanup or writes outside ~/Pane-scratch-bench.
    dir_fd = os.open(vault_name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=root_fd)
    try:
        for entry in os.scandir(dir_fd):
            if entry.is_file(follow_symlinks=False) or entry.is_symlink():
                os.unlink(entry.name, dir_fd=dir_fd)
    except Exception:
        os.close(dir_fd)
        raise
    return dir_fd


def generate_sized_vault(root: pathlib.Path, root_fd: int, n: int, regenerate: bool) -> pathlib.Path:
    vault_name = f"v{n}"
    vault = root / vault_name
    counts = expected_counts(n)
    manifest = {
        "version": MANIFEST_VERSION,
        "kind": "sized",
        "notes": n,
        "bytes_per_note": NOTE_BYTES,
        "expected": counts,
    }
    if not regenerate and verify_manifest(root_fd, vault_name, manifest):
        print(f"  ✓ {vault_name}: {n} notes already present and verified")
        return vault

    t0 = time.monotonic()
    dir_fd = open_clean_vault_fd(root_fd, vault_name)
    try:
        # Spread timestamps over 180 days; newest notes sit in Today / Yesterday / This week.
        span_seconds = 180 * 86400
        step = span_seconds / max(1, n)
        for i in range(1, n + 1):
            # i == n is newest (BASE_EPOCH - 60s), i == 1 is oldest.
            mtime = int(BASE_EPOCH - 60 - (n - i) * step)
            stamp = dt.datetime.fromtimestamp(mtime, tz=dt.timezone.utc).strftime("%Y-%m-%d-%H%M")
            slug, content = make_note_content(i, NOTE_BYTES)
            filename = f"{stamp}-{slug}.md"
            write_file_in_dir(dir_fd, filename, content, mtime=mtime)

        manifest_bytes = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode("utf-8")
        write_file_in_dir(dir_fd, ".bench-manifest.json", manifest_bytes)
    finally:
        os.close(dir_fd)

    elapsed = time.monotonic() - t0
    mb = (n * NOTE_BYTES) / 1_000_000
    print(f"  + {vault_name}: generated {n} notes ({mb:.1f} MB) in {elapsed:.2f}s")
    return vault


def generate_1mb_vault(root: pathlib.Path, root_fd: int, regenerate: bool) -> pathlib.Path:
    vault_name = "v1mb"
    vault = root / vault_name
    big_name = "2026-12-06-1159-one-megabyte-note.md"
    manifest = {
        "version": MANIFEST_VERSION,
        "kind": "one_mb",
        "notes": 3,
        "big_note": big_name,
        "big_note_bytes": ONE_MB_BYTES,
    }
    if not regenerate and verify_manifest(root_fd, vault_name, manifest):
        dir_fd = os.open(vault_name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=root_fd)
        try:
            st = os.stat(big_name, dir_fd=dir_fd, follow_symlinks=False)
            if stat.S_ISREG(st.st_mode) and st.st_size == ONE_MB_BYTES:
                print(f"  ✓ {vault_name}: 1 MiB note + 2 companions verified")
                return vault
        except OSError:
            pass
        finally:
            os.close(dir_fd)

    t0 = time.monotonic()
    dir_fd = open_clean_vault_fd(root_fd, vault_name)
    try:
        # Two small companion notes (older mtime).
        for idx in (1, 2):
            mtime = BASE_EPOCH - (idx + 2) * 3600
            _, content = make_note_content(idx, NOTE_BYTES)
            write_file_in_dir(dir_fd, f"2026-12-06-0{idx}00-companion-0{idx}.md", content, mtime=mtime)

        # One realistic 1 MiB Markdown note with newest mtime so Pane opens it by default.
        header = (
            "# One Megabyte Stress Note\n\n"
            "Worst single note from the v0.8.0 budget: one megabyte of structured Markdown "
            "with headings, lists, emphasis, inline code, and occasional CJK text (東京, 雪).\n\n"
        ).encode("utf-8")
        sections: list[bytes] = [header]
        total = len(header)
        sec = 1
        while total < ONE_MB_BYTES - 512:
            block = (
                f"## Section {sec:04d}\n\n"
                f"Paragraph {sec} discussing *live preview*, **editing latency**, and `full-text` sync "
                f"across long documents. Every keystroke should stay smooth without stalling a frame.\n\n"
                f"- Item A in section {sec}: verify caret stability and word count deferral.\n"
                f"- Item B in section {sec}: ordinary prose and a short CJK note: 雪と東京の記録。\n\n"
            ).encode("utf-8")
            if total + len(block) >= ONE_MB_BYTES:
                break
            sections.append(block)
            total += len(block)
            sec += 1

        rem = ONE_MB_BYTES - total
        if rem == 1:
            sections.append(b"\n")
        elif rem > 1:
            pad_unit = b"ordinary stress note prose line for exact megabyte size. "
            pad = (pad_unit * ((rem // len(pad_unit)) + 2))[: rem - 1]
            if pad.endswith(b" "):
                pad = pad[:-1] + b"."
            sections.append(pad + b"\n")

        raw = b"".join(sections)
        assert len(raw) == ONE_MB_BYTES, f"1mb note len={len(raw)}"
        write_file_in_dir(dir_fd, big_name, raw, mtime=BASE_EPOCH - 30)

        manifest_bytes = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode("utf-8")
        write_file_in_dir(dir_fd, ".bench-manifest.json", manifest_bytes)
    finally:
        os.close(dir_fd)

    print(f"  + {vault.name}: generated 1 MiB note ({sec - 1} sections) in {time.monotonic() - t0:.2f}s")
    return vault


# Realistic Chinese prose blocks for measuring SQLite index disk usage on real Chinese notes
# (PLAN-0.8.0 §7 item 4), rather than uniform-random Chinese characters.
CJK_TOPICS = [
    ("研究记录", "实验设计", "对比基线与消融实验的参数配置，确保样本分布和随机种子在复现过程中完全一致。"),
    ("读书笔记", "系统架构", "缓存应当永远保持可丢弃属性，磁盘上的原始文件才是唯一可信的数据来源，任何同步冲突都保留副本。"),
    ("周报整理", "性能分析", "冷启动路径只枚举文件名而不读取正文，索引重建放在后台分批推进，保证主线程与保存队列不被阻塞。"),
    ("会议纪要", "交互细节", "快捷键唤起浮窗后直接聚焦编辑区域，按回车提交候选结果，中文输入法组合态期间不触发多余搜索请求。"),
    ("技术方案", "存储结构", "目录监听器只负责标记变更路径，不依赖事件标志区分下载或驱逐，具体状态统一通过文件属性重新核对。"),
    ("日常随笔", "工具心得", "顺手的笔记工具往往克制而轻量，打开即写，关掉即存，不需要在菜单和文件夹层级里反复切换上下文。"),
    ("项目排期", "里程碑", "先补齐自动化回归用例并确认失败，再逐步落地实现，最后在真实样本库上核验延迟、内存和索引体积。"),
    ("排障记录", "内存观察", "排查常驻内存时应以物理内存占用为准，结合进程组视图区分主程序、渲染进程与图形服务的各自开销。"),
    ("设计评审", "搜索体验", "标题与文件名继续保留模糊子序列匹配，正文检索按查询长度自动走三元组或短词索引，保持排序完全一致。"),
    ("版本规划", "兼容性", "最低部署版本沿用系统自带数据库能力，不引入外部扩展加载；若索引无法创建则自动退回内存路径继续工作。"),
]

CJK_PARAS = [
    "在日常使用中，绝大多数笔记都集中在几百到几千字之间，包含标题、项目符号列表、代码片段以及零散的阶段性结论。为了避免文件同步软件产生半写入内容，所有保存操作都通过原子替换完成，并严格保留末尾单个换行符。",
    "跨设备同步依赖云盘机制时，长期未打开的旧文档可能被系统自动回收为占位文件。这类文件在目录列表中保留原始文件名、字节长度与修改时间，直接读取会触发数秒网络阻塞，因此在扫描索引前必须检查本地可用状态。",
    "性能基准测试需要覆盖不同规模的资料库：小型文档集验证日常开销，万篇文档模拟长期积累，单篇百万字节长文检验输入响应。每一项指标都记录中位数与九十五分位，确保偶发抖动也能被准确捕获。",
    "当查询词长度只有一到两个字符时，常规三元组倒排索引无法直接命中。通过在索引阶段切分短片段并写入独立检索表，可以在不扫描全部正文的前提下快速定位中英文短查询候选集，并由应用层裁切高亮摘要。",
    "文档命名在首次落盘时确定，随后在离开当前笔记前随首行标题动态更新。这样做既保证了文件路径稳定可追踪，又让快速记录的想法自动拥有清晰可读的文件名称，方便在其他编辑器或终端里直接检索。",
    "界面交互的很多问题无法只靠阅读源码发现，往往需要在真实窗口里反复输入、切换、滚动并测量绘制矩形。将容易回归的场景沉淀为可重复运行的自动化测试，比依赖人工记忆检查列表可靠得多。",
]


def make_cjk_note_content(i: int, target_bytes: int = NOTE_BYTES) -> tuple[str, bytes]:
    topic, sub, summary = CJK_TOPICS[i % len(CJK_TOPICS)]
    t2, s2, sum2 = CJK_TOPICS[(i * 7 + 3) % len(CJK_TOPICS)]
    title = f"# {topic} {i:05d} — {sub}"
    slug = f"cjk-note-{i:05d}"

    parts = [
        f"{title}\n\n",
        f"{summary}{sum2}\n\n",
        f"## {sub}与{s2}\n\n",
        f"- 编号 {i:05d}：{CJK_PARAS[i % len(CJK_PARAS)]}\n",
        f"- 补充说明：{CJK_PARAS[(i + 2) % len(CJK_PARAS)]}\n",
        f"- 关联条目：{t2} / {s2}，记录于第 {(i % 52) + 1} 周。\n\n",
    ]
    if i % 100 == 0:
        parts.append("季节标记：冬日初雪落在窗台。\n\n")
    if i % 200 == 50:
        parts.append("城市标记：东京出差行程备忘。\n\n")
    elif i % 100 == 50:
        parts.append("方位标记：东侧会议室讨论纪要。\n\n")

    raw_chunks = ["".join(parts).encode("utf-8")]
    cur = len(raw_chunks[0])
    idx = i
    while cur < target_bytes:
        para = (f"### 小节 {(idx % 12) + 1}\n\n" + CJK_PARAS[idx % len(CJK_PARAS)] + "\n\n").encode("utf-8")
        if cur + len(para) >= target_bytes:
            break
        raw_chunks.append(para)
        cur += len(para)
        idx += 1

    raw = b"".join(raw_chunks)
    if len(raw) < target_bytes:
        # Pad with clean Chinese prose trimmed on a UTF-8 character boundary + trailing newline.
        rem = target_bytes - len(raw)
        if rem == 1:
            raw += b"\n"
        else:
            pad_str = (CJK_PARAS[(i + 1) % len(CJK_PARAS)] + "。") * 4
            pad_bytes = b""
            for ch in pad_str:
                cb = ch.encode("utf-8")
                if len(pad_bytes) + len(cb) > rem - 1:
                    break
                pad_bytes += cb
            while len(pad_bytes) < rem - 1:
                pad_bytes += b"."
            raw += pad_bytes + b"\n"
    if len(raw) > target_bytes:
        # Trim cleanly on UTF-8 boundary + '\n'.
        raw = raw[: target_bytes - 1].decode("utf-8", errors="ignore").rstrip("\n").encode("utf-8") + b"\n"
    return slug, raw


def generate_cjk_vault(root: pathlib.Path, root_fd: int, n: int, regenerate: bool) -> pathlib.Path:
    vault_name = f"vcjk{n}"
    vault = root / vault_name
    manifest = {
        "version": MANIFEST_VERSION,
        "kind": "cjk_realistic",
        "notes": n,
        "bytes_per_note": NOTE_BYTES,
    }
    if not regenerate and verify_manifest(root_fd, vault_name, manifest):
        print(f"  ✓ {vault_name}: {n} realistic Chinese notes already present and verified")
        return vault

    t0 = time.monotonic()
    dir_fd = open_clean_vault_fd(root_fd, vault_name)
    try:
        span_seconds = 180 * 86400
        step = span_seconds / max(1, n)
        for i in range(1, n + 1):
            mtime = int(BASE_EPOCH - 60 - (n - i) * step)
            stamp = dt.datetime.fromtimestamp(mtime, tz=dt.timezone.utc).strftime("%Y-%m-%d-%H%M")
            slug, content = make_cjk_note_content(i, NOTE_BYTES)
            filename = f"{stamp}-{slug}.md"
            write_file_in_dir(dir_fd, filename, content, mtime=mtime)
        manifest_bytes = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode("utf-8")
        write_file_in_dir(dir_fd, ".bench-manifest.json", manifest_bytes)
    finally:
        os.close(dir_fd)

    elapsed = time.monotonic() - t0
    mb = (n * NOTE_BYTES) / 1_000_000
    print(f"  + {vault_name}: generated {n} realistic Chinese notes ({mb:.1f} MB) in {elapsed:.2f}s")
    return vault


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate synthetic Pane bench vaults.")
    parser.add_argument(
        "--root",
        default=os.path.expanduser("~/Pane-scratch-bench"),
        help="Bench vault root (must be ~/Pane-scratch-bench)",
    )
    parser.add_argument(
        "--sizes",
        default=",".join(str(s) for s in DEFAULT_SIZES),
        help="Comma-separated vault sizes (default: 200,2000,10000,50000)",
    )
    parser.add_argument(
        "--cjk-size",
        type=int,
        default=0,
        help="If > 0, also generate a realistic Chinese vault vcjk<N> (e.g. 10000)",
    )
    parser.add_argument("--regenerate", action="store_true", help="Force rewrite existing vaults")
    args = parser.parse_args()

    root, root_fd = open_safe_root_fd(pathlib.Path(args.root))
    try:
        sizes = [int(s.strip()) for s in args.sizes.split(",") if s.strip()]
        print(f"Bench vaults root: {root}")
        for n in sizes:
            generate_sized_vault(root, root_fd, n, args.regenerate)
        if args.cjk_size > 0:
            generate_cjk_vault(root, root_fd, args.cjk_size, args.regenerate)
        generate_1mb_vault(root, root_fd, args.regenerate)
    finally:
        os.close(root_fd)


if __name__ == "__main__":
    main()
