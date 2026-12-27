import { syntaxTree } from "@codemirror/language";
import type { EditorState } from "@codemirror/state";

/**
 * How much air stands above a line that starts a block (251): `item` between the items of a list and
 * below an h2 or smaller (275), `after` below a list, quote or code block, `block` everywhere else.
 *
 * Asked of the document rather than of the stylesheet. CodeMirror draws only the lines near the
 * viewport, so a rule about "the line before" would change a line's height as its neighbour scrolled
 * out of the page.
 */
export type Gap = "item" | "after" | "block";

interface Holders {
  /** Where each list, and each quote or code block, around the line begins. */
  lists: Set<number>;
  blocks: Set<number>;
  startsItem: boolean;
  opens?: string;
}

const LISTS = new Set(["BulletList", "OrderedList"]);
const BLOCKS = new Set(["Blockquote", "FencedCode", "CodeBlock"]);

function holders(state: EditorState, n: number, end: "start" | "end"): Holders {
  const line = state.doc.line(n);
  const at = end === "end" ? line.to : line.from + (/^[ \t]*/.exec(line.text)?.[0].length ?? 0);
  const found: Holders = { lists: new Set(), blocks: new Set(), startsItem: false };
  let node: ReturnType<ReturnType<typeof syntaxTree>["resolveInner"]> | null =
    syntaxTree(state).resolveInner(at, end === "end" ? -1 : 1);
  for (; node; node = node.parent) {
    if (LISTS.has(node.name)) found.lists.add(node.from);
    if (BLOCKS.has(node.name)) found.blocks.add(node.from);
    if (/^(ATX|Setext)Heading|^HorizontalRule$/.test(node.name)) found.opens = node.name;
  }
  // An item can begin after a quote's `>`, so its marker is looked for anywhere on the line.
  syntaxTree(state).iterate({
    from: line.from,
    to: line.to,
    enter: (inner) => {
      if (inner.name === "ListItem" && inner.from >= line.from && inner.from <= line.to) found.startsItem = true;
    },
  });
  return found;
}

/** Nothing on the line, or only the `>` of a quote that began above it (275). */
export function isBlank(state: EditorState, n: number): boolean {
  const line = state.doc.line(n);
  if (line.length === 0) return true;
  const quote = /^ *(?=>)[> \t]*$/.exec(line.text);
  if (!quote) return false;
  let node = syntaxTree(state).resolveInner(line.from + line.text.indexOf(">"), 1);
  if (node.name !== "QuoteMark") return false;
  while (node.name !== "Blockquote" && node.parent) node = node.parent;
  return node.name === "Blockquote" && node.from < line.from;
}

/** An h2 or smaller belongs to what follows it. The h1 is the note's title. */
const belowHeading = (above: Holders) => /Heading[2-6]$/.test(above.opens ?? "");

const leaves = (above: Set<number>, here: Set<number>) => [...above].some((from) => !here.has(from));

/** How many quotes and code blocks end above line `n`. A blank line inside a quote leaves none (275). */
const leavesOnly = (state: EditorState, above: Holders, n: number) => {
  const here = holders(state, n, "start").blocks;
  return [...above.blocks].filter((from) => !here.has(from)).length;
};

/** The gap above line `n`, whose line above is not blank. */
export function gapAbove(state: EditorState, n: number): Gap {
  const above = holders(state, n - 1, "end");
  const here = holders(state, n, "start");
  if (leaves(above.blocks, here.blocks)) return "after";
  if (here.startsItem && above.lists.size > 0) return "item";
  if (belowHeading(above)) return "item";
  return leaves(above.lists, here.lists) ? "after" : "block";
}

/**
 * What the blank line `n` stands for: `after` when it is the first one below a list, quote or code
 * block, `item` below an h2 or smaller. A heading and a rule bring space of their own, so the line above one stays a plain break.
 */
export function blankGap(state: EditorState, n: number): Gap {
  if (n < 2 || isBlank(state, n - 1)) return "block";
  const above = holders(state, n - 1, "end");
  const small = belowHeading(above);
  if (!small && above.lists.size + leavesOnly(state, above, n) === 0) return "block";
  let next = n + 1;
  while (next <= state.doc.lines && isBlank(state, next)) next++;
  if (next <= state.doc.lines && holders(state, next, "start").opens) return "block";
  return small ? "item" : "after";
}
