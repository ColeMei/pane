import { syntaxTree } from "@codemirror/language";
import type { EditorState } from "@codemirror/state";

/**
 * How much air stands above a line that starts a block (251): `item` between the items of a list,
 * `after` below a list, quote or code block, `block` everywhere else.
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

const leaves = (above: Set<number>, here: Set<number>) => [...above].some((from) => !here.has(from));

/** The gap above line `n`, whose line above is not blank. */
export function gapAbove(state: EditorState, n: number): Gap {
  const above = holders(state, n - 1, "end");
  const here = holders(state, n, "start");
  if (leaves(above.blocks, here.blocks)) return "after";
  if (here.startsItem && above.lists.size > 0) return "item";
  return leaves(above.lists, here.lists) ? "after" : "block";
}

/**
 * What the blank line `n` stands for: `after` when it is the first one below a list, quote or code
 * block. A heading and a rule bring space of their own, so the line above one stays a plain break.
 */
export function blankGap(state: EditorState, n: number): "after" | "block" {
  if (n < 2 || state.doc.line(n - 1).length === 0) return "block";
  const above = holders(state, n - 1, "end");
  if (above.lists.size + above.blocks.size === 0) return "block";
  let next = n + 1;
  while (next <= state.doc.lines && state.doc.line(next).length === 0) next++;
  if (next <= state.doc.lines && holders(state, next, "start").opens) return "block";
  return "after";
}
