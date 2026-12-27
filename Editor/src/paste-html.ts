import { syntaxTree } from "@codemirror/language";
import type { EditorState } from "@codemirror/state";
import type { SyntaxNode } from "@lezer/common";
import { markerSpanEnd } from "./blocks";
import { isAllowedLinkTarget } from "./link-target";

/**
 * Formatted text from another app, written as markdown (257).
 *
 * `null` anywhere means "paste the plain text instead", so a paste is never lost and what this does not
 * understand is what it always was. No backslash is ever written (158): text that looks like markdown
 * means what it would if it were typed.
 */

type Mark = "strong" | "em" | "strike" | "mark" | "under" | "code" | `link:${string}`;
interface Run { text: string; marks: Mark[] }
type Block =
  | { kind: "text"; runs: Run[] }
  | { kind: "heading"; level: number; runs: Run[] }
  | { kind: "code"; text: string }
  | { kind: "rule" }
  | { kind: "quote"; blocks: Block[] }
  | { kind: "list"; ordered: boolean; start: number; items: Item[] }
  | { kind: "table"; rows: Run[][][] };
interface Item { task: boolean | null; blocks: Block[] }
type List = Extract<Block, { kind: "list" }>;

const FENCES: Record<string, [string, string]> = {
  strong: ["**", "**"], em: ["*", "*"], strike: ["~~", "~~"], mark: ["==", "=="], under: ["<u>", "</u>"],
};
const SKIP = new Set(["HEAD", "SCRIPT", "STYLE", "TEMPLATE", "NOSCRIPT", "SVG", "IFRAME", "SELECT", "TEXTAREA", "OBJECT"]);
const BLOCKS = new Set([
  "ADDRESS", "ARTICLE", "ASIDE", "BODY", "CENTER", "DD", "DETAILS", "DIV", "DL", "DT", "FIGCAPTION", "FIGURE", "FOOTER",
  "FORM", "HEADER", "HTML", "LI", "MAIN", "NAV", "P", "SECTION", "SUMMARY", "TBODY", "TD", "TH", "TR",
]);
const MONOSPACE = /mono|var\(--[\w-]*code|menlo|monaco|consolas|courier|"?sf mono|fira code|source code/i;
const MAX_DEPTH = 150;
const MAX_HTML = 2_000_000;

// ---- reading ------------------------------------------------------------------------------------

/** What a page's own buttons say. The words of any other are the page's, and are kept (266). */
const ACTION = /^(?:cop(?:y|ied)!?(?: (?:code|page|link|url|text|to clipboard))?|link copied!?|run|run code|reset|clear|play|reload|edit|share|fork|download|print|toggle|menu|search|close|expand|collapse|show (?:more|less)|view code|try it|复制|复制代码|已复制|運行|运行|重置|编辑|分享|下载|展开|收起)$/i;
const isAction = (el: Element) => el.tagName === "BUTTON" && ACTION.test((el.textContent ?? "").trim().replace(/\s+/g, " "));

interface Context { marks: Mark[]; code: boolean; pre: boolean; heading: boolean; depth: number }

class Reader {
  /** Text that is not code. Without any, this came from a code editor and belongs as it is. */
  prose = false;
  /** Lines whose indent means something, outside a code block. Markdown cannot hold it (262). */
  indented = false;
  /** Words left out on purpose: what a picture is said to show, and what a page's own button does (266). */
  left = "";

  /** The plain text without its spaces, and where they were. */
  private letters = "";
  private readonly spaces = new Set<number>();
  private at = 0;
  private misses = 0;
  /** The last letters read, so that a join near the start of a paragraph is looked up with what came before it. */
  private read = "";

  constructor(plain: string) {
    for (const word of plain.toLowerCase().split(/\s+/)) {
      this.spaces.add(this.letters.length);
      this.letters += word;
    }
  }

  /**
   * WebKit loses the space between two pieces where a line of its own wrapped. The plain text still has it, and is
   * looked up by the letters around the join, across paragraphs: `I2` alone is also in "HI 26.5" (266).
   */
  private spaced(runs: Run[]): Run[] {
    const bare = (text: string) => text.toLowerCase().replace(/\s+/g, "");
    const start = this.read.length;
    const all = this.read + runs.map((run) => bare(run.text)).join("");
    this.read = all.slice(-12);
    let here = start;
    return runs.flatMap((run, i) => {
      const last = runs[i - 1];
      const join = here;
      here += bare(run.text).length;
      if (!last || !/\S$/.test(last.text) || !/^\S/.test(run.text) || this.misses >= 200) return [run];
      const find = (from: number) => {
        const at = this.letters.indexOf(all.slice(from, join + 12), this.at);
        if (at >= 0) this.at = at;
        return at < 0 ? -1 : at + join - from;
      };
      let at = find(Math.max(0, join - 12));
      // The paragraph before may have ended in something left out. Then its own letters, if there are enough.
      const own = Math.max(start, join - 12);
      if (at < 0 && all.length - own >= 8) at = find(own);
      if (at < 0) this.misses++;
      return this.spaces.has(at) ? [{ text: " ", marks: run.marks.filter((mark) => last.marks.includes(mark)) }, run] : [run];
    });
  }

  /** Whether the plain text has these words. */
  private holds(words: string): boolean {
    return this.letters.includes(words.toLowerCase().replace(/\s+/g, ""));
  }

  /** The text of a code block, without the page's buttons and line numbers on it. */
  private preText(node: Node): string {
    if (node.nodeType === Node.TEXT_NODE) return node.nodeValue ?? "";
    if (node.nodeName === "BR") return "\n";
    let out = "";
    node.childNodes.forEach((child) => {
      if (child instanceof Element && child.getAttribute("aria-hidden") === "true") return;
      if (child instanceof Element && isAction(child)) {
        this.left += ` ${child.textContent}`;
        return;
      }
      if (out && !out.endsWith("\n") && BLOCKS.has(child.nodeName)) out += "\n";
      out += this.preText(child);
    });
    return out;
  }

  blocks(parent: Node, context: Context): Block[] {
    const out: Block[] = [];
    let runs: Run[] = [];
    let pictures: { at: number; name: string }[] = [];
    const flush = () => {
      // A picture in a sentence stands for a word of it, a formula's `n`, so its name is written there (266).
      for (const { at, name } of pictures) {
        const before = runs.slice(0, at).map((run) => run.text).join("").split("\n").pop()!;
        const after = runs.slice(at + 1).map((run) => run.text).join("").split("\n")[0]!;
        const inSentence = /[\p{L}\p{N}]/u.test(before) || (name.length <= 3 && /[\p{L}\p{N}]/u.test(after));
        if (inSentence && this.holds(name)) runs[at]!.text = name;
        else this.left += ` ${name}`;
      }
      pictures = [];
      for (const paragraph of paragraphs(this.spaced(runs))) out.push({ kind: "text", runs: paragraph });
      runs = [];
    };
    const visit = (node: Node, from: Context): void => {
      if (from.depth > MAX_DEPTH) throw new Error("too deep");
      if (node.nodeType === Node.TEXT_NODE) {
        let text = (node.nodeValue ?? "").replace(/\r\n?/g, "\n").replace(/\u00a0/g, " ");
        const lineStart = (runs.at(-1)?.text ?? "\n").endsWith("\n");
        if (!from.pre) text = text.replace(/[ \t\n\f]+/g, " ");
        else if (/\n(?:\t| {2,})\S/.test(text)) this.indented = true;
        if (from.code && !from.pre && lineStart && /^[ \t\n]*\u00a0[\u00a0 ]/.test(node.nodeValue ?? "")) this.indented = true;
        else if (from.code && /^(?:\t| {2,})(?:\S|$)/.test(text) && lineStart) this.indented = true;
        if (!from.code && /\S/.test(text)) this.prose = true;
        if (text) runs.push({ text, marks: from.marks });
        return;
      }
      if (!(node instanceof Element)) return;
      const el = node as HTMLElement;
      if (SKIP.has(el.tagName.toUpperCase())) return;
      if (isAction(el)) {
        this.left += ` ${el.textContent}`;
        return;
      }
      const style = el.style;
      if (el.hidden || el.getAttribute("aria-hidden") === "true" || style?.display === "none") return;
      const tag = el.tagName;
      if (tag === "BR") {
        if (!el.classList.contains("Apple-interchange-newline")) runs.push({ text: "\n", marks: [] });
        return;
      }
      if (tag === "IMG") {
        // An emoji drawn as a picture is still that emoji, and a formula that formula (266). Any other
        // image is dropped, as it was.
        const alt = el.getAttribute("alt") ?? "";
        if ((alt.length <= 12 && /^\p{Extended_Pictographic}/u.test(alt)) || /[\\^={}]/.test(alt)) runs.push({ text: alt, marks: from.marks });
        else if (alt.trim()) {
          pictures.push({ at: runs.length, name: alt.trim() });
          runs.push({ text: "", marks: from.marks });
        }
        return;
      }
      const inner = this.within(el, from);
      const children = (context: Context) => el.childNodes.forEach((child) => visit(child, context));

      const word = wordListItem(el);
      if (word) {
        flush();
        const item: Item = { task: null, blocks: this.blocks(el, inner) };
        let list = out.at(-1);
        if (word.level === 1 || list?.kind !== "list") {
          if (list?.kind !== "list" || list.ordered !== word.ordered) out.push((list = { kind: "list", ordered: word.ordered, start: 1, items: [] }));
          list.items.push(item);
        } else nest(list, word.level - 1, word.ordered, item);
        return;
      }
      if (/^H[1-6]$/.test(tag)) {
        flush();
        const inside = this.blocks(el, { ...inner, heading: true });
        const line = inside.flatMap((b, i) => (b.kind === "text" ? [...(i ? [{ text: " ", marks: [] }] : []), ...b.runs] : []));
        // The ¶ or # some pages hang on a heading is a link to itself, not part of its words.
        const words = line.filter((r) => !(/^\s*[#¶§]\s*$/.test(r.text) && r.marks.some((m) => m.startsWith("link:"))));
        if (words.some((r) => /\S/.test(r.text))) out.push({ kind: "heading", level: Number(tag[1]), runs: words });
      } else if (tag === "PRE") {
        flush();
        out.push({ kind: "code", text: this.preText(el).replace(/\r\n?/g, "\n").replace(/\n$/, "") });
      } else if (tag === "HR") {
        flush();
        out.push({ kind: "rule" });
      } else if (tag === "BLOCKQUOTE") {
        flush();
        const blocks = this.blocks(el, inner);
        if (blocks.length) out.push({ kind: "quote", blocks });
      } else if (tag === "UL" || tag === "OL" || tag === "MENU") {
        flush();
        const list = this.list(el, inner);
        if (list.items.length) out.push(list);
      } else if (tag === "TABLE") {
        flush();
        out.push(...this.table(el as HTMLTableElement, inner));
      } else if (BLOCKS.has(tag)) {
        flush();
        const before = this.indented, start = out.length;
        children(inner);
        flush();
        // A code editor in the page: a code block is the one place that holds its lines' indent (266).
        if (this.indented && !before && inner.code && inner.pre && !(from.code && from.pre)) {
          const text = this.preText(el).replace(/\r\n?/g, "\n").replace(/\u00a0/g, " ").replace(/^\n|\n$/g, "");
          // One line alone is a piece of a block whose lines are elements of their own, so that stays plain.
          if (text.includes("\n")) {
            out.splice(start, Infinity, { kind: "code", text });
            this.indented = false;
          }
        }
      } else {
        children(inner);
      }
    };
    parent.childNodes.forEach((child) => visit(child, context));
    flush();
    return out;
  }

  /** What an element adds to the text in it. A style beats the tag: Google Docs wraps all in a `<b>`. */
  private within(el: HTMLElement, from: Context): Context {
    const { tagName: tag, style } = el;
    const marks = new Set(from.marks);
    const set = (mark: Mark, on: boolean | null) => {
      if (on) marks.add(mark);
      else if (on === false) marks.delete(mark);
    };
    const link = [...marks].some((m) => m.startsWith("link:"));
    if (!from.heading) {
      const weight = style.fontWeight;
      set("strong", weight ? /^bold/.test(weight) || Number(weight) >= 600 : tag === "B" || tag === "STRONG" ? true : null);
    }
    set("em", style.fontStyle ? /italic|oblique/.test(style.fontStyle) : tag === "I" || tag === "EM" ? true : null);
    const line = `${style.textDecorationLine} ${style.textDecoration}`;
    set("strike", tag === "S" || tag === "DEL" || tag === "STRIKE" || line.includes("line-through") || null);
    set("mark", tag === "MARK" || null);
    if (tag === "A") {
      const href = linkTarget(el.getAttribute("href") ?? "");
      marks.delete("under");
      if (href && !link) marks.add(`link:${href}`);
    } else set("under", (!link && (tag === "U" || line.includes("underline"))) || null);
    const code = tag === "CODE" || tag === "KBD" || tag === "SAMP" || tag === "TT";
    set("code", code || null);
    const mono = MONOSPACE.test(style.fontFamily);
    // A heading and a table's header are drawn bold already, whatever the page's own style says (263).
    if (tag === "TH" || /^H[1-6]$/.test(tag)) marks.delete("strong");
    return {
      marks: [...marks],
      code: from.code || code || mono || tag === "PRE" || style.whiteSpace === "pre",
      pre: /^(pre|pre-wrap|break-spaces)$/.test(style.whiteSpace) || tag === "PRE" || (from.pre && !style.whiteSpace),
      heading: from.heading,
      depth: from.depth + 1,
    };
  }

  private list(el: HTMLElement, context: Context): List {
    const ordered = el.tagName === "OL";
    const first = el.querySelector(":scope > li")?.getAttribute("value");
    const start = Number.parseInt(first ?? el.getAttribute("start") ?? "1", 10);
    const items: Item[] = [];
    for (const child of el.childNodes) {
      if (child instanceof HTMLLIElement) {
        const box = child.querySelector<HTMLInputElement>("input[type=checkbox]");
        const mine = box && box.closest("li") === child ? box.hasAttribute("checked") : null;
        const blocks = this.blocks(child, this.within(child, context));
        const [only] = blocks;
        // An item that is only a deeper list is that list's items.
        if (blocks.length === 1 && only!.kind === "list") items.push(...only!.items);
        else if (blocks.length) items.push({ task: ordered ? null : mine, blocks });
      } else {
        // A list straight inside a list, as Google Docs and Notes write one, belongs to the item above.
        const holder = document.implementation.createHTMLDocument("").createElement("div");
        holder.append(child.cloneNode(true));
        const blocks = this.blocks(holder, context);
        if (blocks.length === 0) continue;
        const last = items.at(-1);
        if (last) last.blocks.push(...blocks);
        else items.push(...blocks.flatMap((b) => (b.kind === "list" ? b.items : [{ task: null, blocks: [b] }])));
      }
    }
    return { kind: "list", ordered, start: Number.isFinite(start) && start >= 0 ? start : 1, items };
  }

  private table(el: HTMLTableElement, context: Context): Block[] {
    const rows = [...el.rows].map((row) => [...row.cells]);
    const width = Math.max(0, ...rows.map((cells) => cells.length));
    // One column, or a table in a table, is a page laid out with a table.
    const caption = el.caption ? this.blocks(el.caption, this.within(el.caption, context)) : [];
    if (width < 2 || el.querySelector("table")) {
      return [...caption, ...rows.flat().flatMap((cell) => this.blocks(cell, this.within(cell, context)))];
    }
    /** Rows still to be covered, by column, by a cell further up (262). */
    const covered: number[] = [];
    const read = rows.map((cells) => {
      const row: Run[][] = [];
      const skip = () => {
        for (; covered[row.length]! > 0; row.push([])) covered[row.length]! -= 1;
      };
      for (const cell of cells) {
        skip();
        const lines = this.blocks(cell, { ...this.within(cell, context), heading: cell.tagName === "TH" }).flatMap(textOf);
        const runs = lines.flatMap((line, i) => (i ? [{ text: " ", marks: [] as Mark[] }, ...line] : line));
        for (let i = 0; i < Math.max(1, Math.min(cell.colSpan, 50)); i++) {
          covered[row.length] = (cell.rowSpan || rows.length) - 1;
          row.push(i ? [] : runs);
        }
      }
      skip();
      return row;
    }).filter((cells) => cells.some((runs) => runs.length));
    return [...caption, ...(read.length ? [{ kind: "table" as const, rows: read }] : [])];
  }
}

/** Every line of text in a block, for the places that can hold nothing else. */
function textOf(block: Block): Run[][] {
  switch (block.kind) {
    case "text": case "heading": return [block.runs];
    case "code": return block.text.split("\n").map((text) => [{ text, marks: [] }]);
    case "rule": return [];
    case "quote": return block.blocks.flatMap(textOf);
    case "list": return block.items.flatMap((item) => item.blocks.flatMap(textOf));
    case "table": return block.rows.map((cells) => cells.flatMap((runs, i) => (i ? [{ text: "\t", marks: [] as Mark[] }, ...runs] : runs)));
  }
}

/** Word writes a list as paragraphs that carry their level in a style of its own. */
function wordListItem(el: HTMLElement): { level: number; ordered: boolean } | null {
  if (el.tagName !== "P") return null;
  const level = /mso-list:[^;]*\blevel(\d)/.exec(el.getAttribute("style") ?? "");
  if (!level) return null;
  let ordered = false;
  el.querySelectorAll<HTMLElement>("span").forEach((span) => {
    if (!/mso-list:\s*ignore/i.test(span.getAttribute("style") ?? "")) return;
    ordered = /^\s*[\da-z]+[.)]/i.test(span.textContent ?? "");
    span.remove();
  });
  return { level: Number(level[1]), ordered };
}

function nest(list: List, levels: number, ordered: boolean, item: Item): void {
  const last = list.items.at(-1);
  if (!last) return void list.items.push(item);
  let inner = last.blocks.at(-1);
  if (inner?.kind !== "list") last.blocks.push((inner = { kind: "list", ordered, start: 1, items: [] }));
  if (levels > 1) nest(inner, levels - 1, ordered, item);
  else inner.items.push(item);
}

function linkTarget(raw: string): string | null {
  let href = raw.trim().replace(/\s/g, "%20").replace(/</g, "%3C").replace(/>/g, "%3E");
  let depth = 0;
  let balanced = true;
  for (const c of href) {
    if (c === "(") depth++;
    if (c === ")" && --depth < 0) balanced = false;
  }
  if (depth !== 0 || !balanced) href = href.replace(/\(/g, "%28").replace(/\)/g, "%29");
  return isAllowedLinkTarget(href) ? href : null;
}

/** Runs cut at blank lines, neighbours with the same marks joined, spaces at line edges gone. */
function paragraphs(runs: Run[]): Run[][] {
  const out: Run[][] = [];
  let current: Run[] = [];
  let tail = "\n";
  /** Blanks written only once something follows them on the line. Trimming the joined text took
   *  sixteen seconds on thirty thousand lines (262). */
  let blanks: Run | null = null;
  const add = (text: string, marks: Mark[]) => {
    const last = current.at(-1);
    if (last && same(last.marks, marks)) last.text += text;
    else current.push({ text, marks: [...marks] });
  };
  const end = () => {
    blanks = null;
    while (current.length) {
      const last = current.at(-1)!;
      last.text = last.text.replace(/\s+$/, "");
      if (last.text) break;
      current.pop();
    }
    if (current.length) out.push(current);
    current = [];
    tail = "\n";
  };
  for (const run of runs) {
    for (const piece of run.text.split(/(\n)/)) {
      if (!piece) continue;
      if (piece === "\n" && tail.endsWith("\n")) {
        if (current.length) end();
        continue;
      }
      if (piece === "\n") {
        // A line break belongs to the marks around it, or bold over two lines would be two bolds.
        blanks = null;
        add(piece, current.at(-1)?.marks ?? run.marks);
        tail = piece;
        continue;
      }
      const text = /\s$/.test(tail) ? piece.replace(/^[ \t]+/, "") : piece;
      if (!text) continue;
      if (blanks) add(blanks.text, blanks.marks);
      const body = text.trimEnd();
      if (body) add(body, run.marks);
      blanks = body.length < text.length ? { text: text.slice(body.length), marks: run.marks } : null;
      tail = text;
    }
  }
  end();
  return out;
}

const same = (a: Mark[], b: Mark[]) => a.length === b.length && a.every((mark) => b.includes(mark));

// ---- writing ------------------------------------------------------------------------------------

const space = (c: string) => c === "" || /\s/.test(c);
const punctuation = (c: string) => /[\p{P}\p{S}]/u.test(c);

/** Whether CommonMark reads markers put here as markers. `**foo:**bar` it does not. */
function reads(before: string, text: string, after: string): boolean {
  const first = text[0] ?? "", last = text.at(-1) ?? "";
  return !(punctuation(first) && !space(before) && !punctuation(before)) && !(punctuation(last) && !space(after) && !punctuation(after));
}

function inline(runs: Run[], done: Mark[] = [], before = "", after = ""): string {
  let out = "";
  for (let i = 0; i < runs.length; ) {
    const open = runs[i]!.marks.filter((mark) => !done.includes(mark));
    // The mark that reaches furthest goes outside; code is always innermost.
    let best: Mark | null = null, reach = 0;
    for (const mark of open) {
      if (mark === "code" && open.length > 1) continue;
      let to = i;
      while (to < runs.length && runs[to]!.marks.includes(mark)) to++;
      if (to - i > reach || (to - i === reach && mark.startsWith("link:"))) [best, reach] = [mark, to - i];
    }
    if (!best) {
      out += runs[i++]!.text;
      continue;
    }
    const group = runs.slice(i, i + reach);
    i += reach;
    out += wrap(best, group, [...done, best], out.at(-1) ?? before, runs[i]?.text[0] ?? after);
  }
  return out;
}

function wrap(mark: Mark, group: Run[], done: Mark[], before: string, after: string): string {
  const plain = () => inline(group, done, before, after);
  const raw = group.map((run) => run.text).join("");
  const lead = /^\s*/.exec(raw)![0], tail = raw.trim() ? /\s*$/.exec(raw)![0] : "";
  if (!raw.trim()) return raw;
  if (mark === "code") {
    const text = raw.trim().replace(/\s*\n\s*/g, " ");
    const ticks = "`".repeat(longest(text) + 1);
    const pad = text.startsWith("`") || text.endsWith("`") ? " " : "";
    return lead + ticks + pad + text + pad + ticks + tail;
  }
  if (mark.startsWith("link:")) {
    const url = mark.slice(5);
    const label = inline(group, done, "[", "]").trim().replace(/\s*\n\s*/g, " ");
    const bare = raw.trim();
    if (bare === url || `mailto:${bare}` === url || `${bare}/` === url) return lead + bare + tail;
    let depth = 0;
    for (const c of label) if ((c === "[" && ++depth > 9) || (c === "]" && --depth < 0)) return plain();
    return depth === 0 ? `${lead}[${label}](${url})${tail}` : plain();
  }
  const [open, close] = FENCES[mark]!;
  // The same character already in the words could pair with the marker instead.
  if (mark !== "under" && raw.includes(open[0]!)) return plain();
  const text = inline(group, done, open.at(-1), close[0]).trim();
  const written = mark === "under" || reads(lead ? " " : before, text, tail ? " " : after);
  return written ? lead + open + text + close + tail : plain();
}

const longest = (text: string) => Math.max(0, ...(text.match(/`+/g) ?? []).map((ticks) => ticks.length));
const oneLine = (runs: Run[]) => inline(runs).replace(/\s*\n\s*/g, " ").trim();

function fence(text: string): string {
  const ticks = "`".repeat(Math.max(3, longest(text) + 1));
  return `${ticks}\n${text}${text ? "\n" : ""}${ticks}`;
}

/** What a list item or a quote can hold (158): text and lists. Code is handed back in `lifted`. */
function held(blocks: Block[], quote: boolean, lifted: string[]): string[] {
  const out: string[] = [];
  for (const block of blocks) {
    let lines: string[];
    if (block.kind === "code") {
      lifted.push(fence(block.text));
      continue;
    } else if (block.kind === "list") lines = listLines(block, block.start, lifted);
    else if (block.kind === "quote" && quote) lines = held(block.blocks, true, lifted).map((line) => (line ? `> ${line}` : ">"));
    else if (block.kind === "text") lines = inline(block.runs).split("\n");
    else lines = textOf(block).map((runs) => oneLine(runs));
    if (quote && out.length && lines.length) out.push("");
    out.push(...lines);
  }
  return out;
}

function itemLines(item: Item, marker: string, lifted: string[]): string[] {
  const box = item.task === null ? "" : item.task ? "[x] " : "[ ] ";
  const lines = held(item.blocks, false, lifted);
  if (item.blocks[0]?.kind === "list") lines.unshift("");
  if (lines.length === 0) return [];
  return lines.map((line, i) => (i ? " ".repeat(marker.length) + line : marker + box + line));
}

function listLines(list: List, start: number, lifted: string[]): string[] {
  return list.items.flatMap((item, i) => itemLines(item, list.ordered ? `${start + i}. ` : "- ", lifted));
}

/** Blocks as they stand in a note, each to be parted from the next by a blank line. */
function top(blocks: Block[]): string[] {
  const out: string[] = [];
  for (const block of blocks) {
    switch (block.kind) {
      case "text": out.push(inline(block.runs)); break;
      case "heading": out.push(`${"#".repeat(block.level)} ${oneLine(block.runs)}`); break;
      case "code": out.push(fence(block.text)); break;
      case "rule": out.push("---"); break;
      case "quote": {
        const lifted: string[] = [];
        const lines = held(block.blocks, true, lifted);
        if (lines.length) out.push(lines.map((line) => (line ? `> ${line}` : ">")).join("\n"));
        out.push(...lifted);
        break;
      }
      case "list": {
        // Code in an item comes out after it, and the list goes on at its next number.
        let lines: string[] = [];
        block.items.forEach((item, i) => {
          const lifted: string[] = [];
          lines.push(...itemLines(item, block.ordered ? `${block.start + i}. ` : "- ", lifted));
          if (lifted.length === 0) return;
          if (lines.length) out.push(lines.join("\n"));
          out.push(...lifted);
          lines = [];
        });
        if (lines.length) out.push(lines.join("\n"));
        break;
      }
      case "table": out.push(table(block.rows)); break;
    }
  }
  return out;
}

function table(rows: Run[][][]): string {
  const cells = rows.map((row) => row.map(oneLine));
  const width = Math.max(...cells.map((row) => row.length));
  // A bar in a cell would need a backslash, so that table keeps its rows and gives up its bars.
  if (cells.some((row) => row.some((cell) => cell.includes("|")))) return cells.map((row) => row.join("\t")).join("\n");
  const lines = cells.map((row) => `| ${Array.from({ length: width }, (_, i) => row[i] ?? "").join(" | ")} |`);
  lines.splice(1, 0, `|${" --- |".repeat(width)}`);
  return lines.join("\n");
}

// ---- placing ------------------------------------------------------------------------------------

export interface Insertion { from: number; to: number; insert: string; caret: number }

const INSIDE = new Set([
  "FencedCode", "CodeBlock", "InlineCode", "Link", "Autolink", "URL", "Image", "StrongEmphasis", "Emphasis", "Strikethrough",
  "Highlight", "Underline", "HTMLBlock", "HTMLTag", "LinkReference",
]);

/** Whether `pos` is strictly inside something a paste would break: `**a|b**`, a fence, a link. */
function insideConstruct(state: EditorState, pos: number): boolean {
  for (const side of [-1, 1] as const) {
    for (let node: SyntaxNode | null = syntaxTree(state).resolveInner(pos, side); node; node = node.parent) {
      if (INSIDE.has(node.name) && node.from < pos && pos < node.to) return true;
      if ((node.name === "FencedCode" || node.name === "CodeBlock") && node.from <= pos && pos <= node.to) return true;
    }
  }
  const { doc } = state;
  if (doc.line(1).text !== "---") return false;
  for (let n = 2; n <= Math.min(doc.lines, 60); n++) if (doc.line(n).text === "---") return pos <= doc.line(n).to;
  return false;
}

/** Every word of the plain text has to be in what is written, or the plain text is what is pasted. */
function keepsEveryWord(plain: string, written: string): boolean {
  // Without its links first: a Chinese clause is one word here, and a link inside would split it (263).
  // In one case: WebKit writes a word as the page's style draws it, `js` as `JS` (266).
  const words = (text: string) => text.toLowerCase().replace(/\]\((?:[^()\s]|\([^()\s]*\))*\)/g, "").replace(/<\/?u>|[*~=`[\]]/g, "").split(/[^\p{L}\p{N}]+/u).filter(Boolean);
  const have = new Set(words(written));
  const wanted = words(plain);
  const missing = wanted.filter((word) => !have.has(word) && !/^\d{1,3}$/.test(word)).length;
  return missing <= Math.max(1, wanted.length * 0.02);
}

/**
 * A copy that ends in a list or a table arrives from WebKit whole, as a second `<html>` inside the
 * empty shell of that list. The innermost one is what was copied (263).
 */
function copied(html: string): Document {
  const parse = (text: string) => new DOMParser().parseFromString(text, "text/html");
  const at = html.lastIndexOf("<html");
  const nested = at > 0 && !/\S/.test(parse(html.slice(0, at)).body.textContent ?? "");
  return parse(nested ? html.slice(at) : html);
}

export function htmlInsertion(state: EditorState, html: string, plain: string): Insertion | null {
  const { from, to } = state.selection.main;
  if (!html || html.length > MAX_HTML || insideConstruct(state, from) || insideConstruct(state, to)) return null;
  try {
    // A document with no window: nothing in it runs or loads, and none of its nodes reach the page.
    const reader = new Reader(plain);
    const blocks = reader.blocks(copied(html).body, { marks: [], code: false, pre: false, heading: false, depth: 0 });
    const formatted = blocks.some((b) => b.kind !== "text" || b.runs.some((run) => run.marks.length > 0));
    if (!reader.prose || !formatted || reader.indented) return null;
    const placed = place(state, from, to, blocks);
    return placed && keepsEveryWord(plain, `${placed.insert} ${reader.left}`) ? placed : null;
  } catch {
    return null;
  }
}

function place(state: EditorState, from: number, to: number, blocks: Block[]): Insertion | null {
  const { doc } = state;
  const line = doc.lineAt(from), last = doc.lineAt(to);
  const markerEnd = markerSpanEnd(state, line.number);
  const textStart = Math.max(line.from, Math.min(from, markerEnd));
  const marker = doc.sliceString(line.from, textStart);
  const before = doc.sliceString(textStart, from).trim(), after = doc.sliceString(to, last.to).trim();
  const [first] = blocks;
  const at = (start: number, body: string, suffix = "", extra = 0): Insertion =>
    ({ from: start, to, insert: body + suffix, caret: start + body.length + extra });

  if (blocks.length === 1 && first!.kind === "text" && !marker.trim()) return at(from, inline(first!.runs));

  let list = false, quote = false;
  for (let node: SyntaxNode | null = syntaxTree(state).resolveInner(line.to, -1); node; node = node.parent) {
    if (node.name === "ListItem") list = true;
    if (node.name === "Blockquote") quote = true;
  }

  // Selected with its marker, the item or the quote is what the paste replaces, not what holds it (262).
  const replaced = to > from && from < markerEnd && !(list && blocks.every((b) => b.kind === "list"));

  if ((list || quote) && !replaced) {
    // Continuation lines stand under the item's text and keep the quote's own marks.
    const continued = marker.replace(/\[[ xX]\] $/, "").replace(/[^>\s]/g, " ");
    const lifted: string[] = [];
    const flat = !list && quote ? blocks.flatMap((b) => (b.kind === "quote" ? b.blocks : [b])) : blocks;
    const asSiblings = list && flat.every((b) => b.kind === "list");
    const lines = held(flat, quote && !list, lifted);
    if (lines.length === 0 || (after && (lifted.length > 0 || flat.at(-1)!.kind !== "text"))) return null;
    const tail = lifted.length ? `\n\n${lifted.join("\n\n")}\n` : "";
    if (asSiblings) {
      // Items beside this one; an empty item gives its place to the first of them.
      const outer = marker.replace(/(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s+)?$/, "").replace(/[^>\s]/g, " ");
      const body = lines.map((text, i) => (i || before ? outer : marker.slice(0, outer.length)) + text).join("\n");
      return before ? at(from, `\n${body}${tail}`) : at(line.from, body + tail);
    }
    if (flat[0]!.kind === "list" && before) lines.unshift("");
    return at(from, lines.map((text, i) => (i ? (text || !quote ? continued + text : continued.trimEnd()) : text)).join("\n") + tail);
  }

  const written = top(from === 0 && first!.kind === "rule" ? blocks.slice(1) : blocks);
  if (written.length === 0) return null;
  const body = written.join("\n\n");
  let start = from, prefix = "";
  if (first!.kind !== "text") {
    if (before) prefix = "\n\n";
    else {
      start = line.from; // over an empty heading's hashes, or an indent
      if (line.number > 1 && doc.line(line.number - 1).text.trim()) prefix = "\n";
    }
  }
  const ending = blocks.at(-1)!.kind;
  const next = last.number < doc.lines ? doc.line(last.number + 1).text.trim() : "";
  // A caret cannot rest on a fence or a rule (151), so those leave a line under them.
  const needsLine = ending === "code" || ending === "rule";
  if (after) return ending === "text" ? at(start, prefix + body) : at(start, prefix + body, "\n\n", 2);
  if (next) return at(start, prefix + body, "\n", needsLine ? 1 : 0);
  return at(start, prefix + body, needsLine ? "\n" : "", needsLine ? 1 : 0);
}
