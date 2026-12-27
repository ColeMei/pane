/*
 * Pane's markdown: CommonMark and GFM, with four rules of its own — decisions 158, 219.
 *
 * The parser is the one reading every part of the app agrees on — what is drawn, where the caret
 * rests, what ⏎ continues, what renumbering counts — so the rules live here and nowhere else. The
 * bytes are never touched: a file means what it says, and Pane reads a few edge cases differently
 * from GitHub.
 *
 *   1. **A block marker waits for its space.** `#`, `-`, `1.` and `>` on their own are text; `# `,
 *      `- `, `1. ` and `> ` start the block. A rule and a fence have no space in them and still form
 *      on their third character (152).
 *   2. **A list item holds text.** No heading, rule, quote, fence, code block, table or HTML inside
 *      one, and no second list marker on its line: a nested list is made with ⇥, on a line of its
 *      own. A to-do is a bullet's; `1. [ ]` is a number followed by text.
 *      A note's first line is never a rule (159): it separates nothing, and front matter starts so.
 *   3. **A quote holds lists.** Paragraphs, lists and a deeper quote; no heading, rule, fence, code
 *      block, table or HTML.
 *   4. **No Setext headings (219).** `# ` and ⌥⌘1–3 are the only headings; `---` under text is a
 *      horizontal rule and `===` stays text.
 *
 * Each built-in block rule is replaced by name with a guard that calls the original, so everything
 * the original does (its node shapes, its continuation lines) is unchanged when the guard lets it
 * through.
 */

import { markdownLanguage } from "@codemirror/lang-markdown";
import { InlineContext } from "@lezer/markdown";
import type {
  BlockContext,
  BlockParser,
  LeafBlock,
  LeafBlockParser,
  Line,
  MarkdownConfig,
} from "@lezer/markdown";

type Parse = (cx: BlockContext, line: Line) => boolean | null;
type Leaf = (cx: BlockContext, leaf: LeafBlock) => LeafBlockParser | null;
type Inline = (cx: InlineContext, next: number, pos: number) => number;

/** The built-in rules, taken off the configured parser. Not public API, hence the cast. */
const base = markdownLanguage.parser as unknown as {
  blockNames: string[];
  blockParsers: (Parse | undefined)[];
  leafBlockParsers: (Leaf | undefined)[];
  inlineNames: string[];
  inlineParsers: (Inline | undefined)[];
  nodeSet: { types: readonly { id: number; name: string }[] };
};
const original = (name: string): Parse => base.blockParsers[base.blockNames.indexOf(name)]!;
const originalLeaf = (name: string): Leaf => base.leafBlockParsers[base.blockNames.indexOf(name)]!;
const linkEnd = base.inlineParsers[base.inlineNames.indexOf("LinkEnd")]!;

const isSpace = (code: number) => code === 32 || code === 9;

/** Whether any container on the stack is a list item or a quote. */
function inContainer(cx: BlockContext): boolean {
  for (let d = 0; d < cx.depth; d++) {
    const name = cx.parentType(d).name;
    if (name === "ListItem" || name === "Blockquote") return true;
  }
  return false;
}

/** The innermost container that decides what may start here: `ListItem`, `Blockquote` or null. */
function container(cx: BlockContext): string | null {
  for (let d = cx.depth - 1; d >= 0; d--) {
    const name = cx.parentType(d).name;
    if (name === "ListItem" || name === "Blockquote") return name;
  }
  return null;
}

/** A list marker already stands earlier on this line: `- - x`, `1. 1. x`. Quote marks do not count,
 * because `> - x` is how a list inside a quote is written. */
const markerEarlierOnLine = (line: Line) => /[^\s>]/.test(line.text.slice(0, line.pos));

/** The character after a marker `size` long is a space: the marker is finished. */
const spaced = (line: Line, size: number) => isSpace(line.text.charCodeAt(line.pos + size));

/** A leaf block only the top level may hold. */
const topLevelOnly = (name: string): BlockParser => {
  const parse = original(name);
  return { name, parse: (cx, line) => (inContainer(cx) ? false : parse(cx, line)) };
};

const listRule = (name: string, markerSize: (line: Line) => number): BlockParser => {
  const parse = original(name);
  return {
    name,
    parse(cx, line) {
      if (markerEarlierOnLine(line)) return false;
      const size = markerSize(line);
      if (size < 0 || !spaced(line, size)) return false;
      return parse(cx, line);
    },
    // An empty nested marker indented inside a `ListItem` (`1. a\n   - `, `- a\n  1. `) interrupts
    // the parent item's paragraph just as a same-kind marker already does (216). Requiring both
    // an empty marker and at least two spaces of matched `basePos` keeps top-level / same-indent
    // markers (`1. a\n- `, `- Hi\n2. A`, `> 1. a\n> - `) untouched.
    endLeaf(cx, line) {
      if (container(cx) !== "ListItem" || !/[ \t]{2,}$/.test(line.text.slice(0, line.basePos))) return false;
      if (markerEarlierOnLine(line)) return false;
      const size = markerSize(line);
      return size > 0 && spaced(line, size) && line.skipSpace(line.pos + size) === line.text.length;
    },
  };
};

const bulletSize = (line: Line) => (line.next === 45 || line.next === 42 || line.next === 43 ? 1 : -1);
const orderedSize = (line: Line) => {
  const m = /^\d{1,9}[.)]/.exec(line.text.slice(line.pos));
  return m ? m[0].length : -1;
};

const table = originalLeaf("Table");
const task = originalLeaf("TaskList");

/**
 * The same rule for a bullet list's *next* item. CommonMark ends a bullet list at a line that is also
 * a rule, so `- a` ⏎ `- --` started a second list. That check lives in the list's markup skipper,
 * which the config cannot replace, so it is wrapped where it lives. The object is lezer's own and
 * shared by every markdown parser in the bundle; Pane has one.
 */
{
  const parser = markdownLanguage.parser as unknown as {
    nodeSet: { types: readonly { id: number; name: string }[] };
    skipContextMarkup: Record<number, (bl: { value: number }, cx: BlockContext, line: Line) => boolean>;
  };
  const id = parser.nodeSet.types.find((t) => t.name === "BulletList")!.id;
  const skip = parser.skipContextMarkup[id]!;
  if (!(skip as { pane?: true }).pane) {
    const wrapped = (bl: { value: number }, cx: BlockContext, line: Line): boolean =>
      skip(bl, cx, line) ||
      (line.indent < line.baseIndent + 4 && bulletSize(line) > 0 && spaced(line, 1) && line.next === bl.value);
    (wrapped as { pane?: true }).pane = true;
    parser.skipContextMarkup[id] = wrapped;
  }
}

/** What an inline parse holds so far: elements, and open brackets, whose `side` is 0 once they can be no link. */
interface Piece { type: unknown; side?: number; children?: Piece[] }

const idOf = (name: string) => base.nodeSet.types.find((t) => t.name === name)!.id;
const LINK = idOf("Link"), URL = idOf("URL"), MARK = idOf("LinkMark"), LINK_SYNTAX = new Set<unknown>([MARK, idOf("LinkLabel")]);

/** Of one inline parse: the brackets ruled out only by a `[4]` inside them, which is words if they close as a
 *  link (265), and how far into its pieces no bracket is open any more, so that none is looked at twice. */
const brackets = new WeakMap<InlineContext, { held: Set<Piece>; from: number }>();

/** A link's words: a `[4]` among them is text, and only what is drawn inside it stays. */
const words = (pieces: Piece[]): Piece[] => pieces.flatMap((piece) => {
  if (piece.children?.length) piece.children = words(piece.children);
  return piece.type === LINK ? piece.children!.filter((c) => !LINK_SYNTAX.has(c.type)) : [piece];
});

/** An address among a link's words is words: `[www.a.com](url)` drew nothing at all, its words taken for its target (265). */
const plainAddresses = (pieces: Piece[]): Piece[] => {
  const close = pieces.findIndex((piece, i) => i > 0 && piece.type === MARK);
  return pieces.filter((piece, i) => i > close || piece.type !== URL);
};

export const paneDialect: MarkdownConfig = {
  // No Setext headings (219): `# ` and ⌥⌘1–3 own headings; `---` under text is a rule, `===` is text.
  remove: ["SetextHeading"],
  defineNodes: ["FootnoteReference", "FootnoteLabel", "FootnoteMark"],
  parseInline: [
    {
      // `[[4]](url)` is one link that reads `[4]`, as CommonMark has it (265). Lezer takes any `[4]` for a
      // link to a definition and, since no link holds another, gives up the one around it.
      name: "LinkEnd",
      parse(cx, next, pos) {
        if (next !== 93) return -1;
        const own = cx as unknown as { parts: (Piece | null)[] };
        const { linkStart, imageStart } = InlineContext;
        let at = own.parts.length - 1;
        while (at >= 0 && own.parts[at]?.type !== linkStart && own.parts[at]?.type !== imageStart) at--;
        const open = own.parts[at];
        if (!open) return linkEnd(cx, next, pos);
        const state = brackets.get(cx) ?? { held: new Set(), from: 0 };
        brackets.set(cx, state);
        state.from = Math.min(state.from, at);
        const address = cx.char(pos + 1) === 40;
        if (address && state.held.has(open)) {
          const inside = own.parts.slice(at);
          open.side = 1;
          const end = linkEnd(cx, next, pos);
          if (end > pos + 1) {
            const link = own.parts[at]!;
            link.children = plainAddresses(words(link.children!));
            state.held.clear();
            return end;
          }
          // What follows is not an address, so it is no link after all.
          open.side = 0;
          own.parts = own.parts.slice(0, at).concat(inside);
        }
        if (!open.side || open.type !== linkStart) return linkEnd(cx, next, pos);
        const end = linkEnd(cx, next, pos);
        if (end < 0) return end;
        if (address && end > pos + 1) {
          state.held.clear();
          own.parts[at]!.children = plainAddresses(own.parts[at]!.children!);
        } else for (let i = state.from; i < at; i++) if (own.parts[i]?.type === linkStart) state.held.add(own.parts[i]!);
        state.from = at;
        return end;
      },
    },
    {
      // `[^1]` is a footnote, never a link. At the start of its line and followed by `:` it labels
      // the note itself (245).
      name: "Footnote",
      before: "Link",
      parse(cx, next, pos) {
        if (next !== 91 || cx.char(pos + 1) !== 94) return -1;
        const text = /^\[\^[^\s[\]]+\]/.exec(cx.slice(pos, cx.end))?.[0];
        if (!text) return -1;
        const end = pos + text.length;
        if (cx.char(end) === 40) return -1;
        const before = cx.slice(cx.offset, pos);
        const startsLine = /^[\s>]*$/.test(before.slice(before.lastIndexOf("\n") + 1));
        if (startsLine && cx.char(end) === 58) {
          return cx.addElement(cx.elt("FootnoteLabel", pos, end + 1, [
            cx.elt("FootnoteMark", pos + 1, pos + 2),
            cx.elt("FootnoteMark", end, end + 1),
          ]));
        }
        return cx.addElement(cx.elt("FootnoteReference", pos, end, [
          cx.elt("FootnoteMark", pos, pos + 2),
          cx.elt("FootnoteMark", end - 1, end),
        ]));
      },
    },
  ],
  parseBlock: [
    {
      // `[^1]: word` has the shape of a link definition, and is a footnote's text (245).
      name: "LinkReference",
      leaf: (cx, leaf) => (leaf.content.startsWith("[^") ? null : originalLeaf("LinkReference")(cx, leaf)),
    },
    {
      name: "ATXHeading",
      parse(cx, line) {
        if (inContainer(cx)) return false;
        const m = /^#{1,6}/.exec(line.text.slice(line.pos));
        if (!m || !spaced(line, m[0].length)) return false;
        return original("ATXHeading")(cx, line);
      },
    },
    {
      // `> ` starts a quote, and so does `>> ` — a run of marks is one marker, finished by its space.
      // A quote may hold a quote (a deeper level, as ⇥ makes a deeper list), never inside an item.
      name: "Blockquote",
      parse(cx, line) {
        if (container(cx) === "ListItem" || !/^>(?:[ \t]*>)*[ \t]/.test(line.text.slice(line.pos))) return false;
        return original("Blockquote")(cx, line);
      },
    },
    {
      // After a list marker and its space the line is an item: `- --` is a bullet holding dashes,
      // not CommonMark's rule, and so is `* * *`. A rule is `---`, `***` or `___` with no marker.
      name: "HorizontalRule",
      parse(cx, line) {
        if (inContainer(cx) || /^([-*+])[ \t]/.test(line.text.slice(line.pos))) return false;
        // Not on a note's first line: a rule there separates nothing, and `---` there is how front
        // matter is typed (159).
        if (cx.lineStart === 0) return false;
        return original("HorizontalRule")(cx, line);
      },
    },
    listRule("BulletList", bulletSize),
    listRule("OrderedList", orderedSize),
    topLevelOnly("FencedCode"),
    topLevelOnly("IndentedCode"),
    topLevelOnly("HTMLBlock"),
    {
      name: "Table",
      leaf: (cx, leaf) => (container(cx) ? null : table(cx, leaf)),
    },
    {
      // A to-do is a bullet's: `1. [ ]` is a numbered item whose text starts with brackets.
      name: "TaskList",
      leaf(cx, leaf) {
        if (container(cx) !== "ListItem") return null;
        const text = (cx as unknown as { line: Line }).line.text;
        const before = text.slice(0, leaf.start - cx.lineStart);
        if (!/[-*+][ \t]+$/.test(before)) return null;
        return task(cx, leaf);
      },
    },
  ],
};
