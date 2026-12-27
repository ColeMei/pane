/*
 * Pasting a URL over selected text turns it into a markdown link — decision 212.
 *
 * When a user highlights a word or phrase and pastes an `http://` or `https://` URL, wrapping it
 * as `[label](url)` matches Typora, Obsidian and Raycast with zero chrome or settings. Every case
 * where plain paste is expected — empty caret, multi-line selection, code, an existing link, or a
 * selection that is already a URL — declines and falls through to normal paste.
 */

import { syntaxTree } from "@codemirror/language";
import type { EditorState, Extension } from "@codemirror/state";
import type { SyntaxNode } from "@lezer/common";
import { EditorView } from "@codemirror/view";
import { isolateHistory } from "@codemirror/commands";
import { markerSpanEnd } from "./blocks";
import { htmlInsertion } from "./paste-html";

const SKIP_NODES = new Set(["FencedCode", "CodeBlock", "InlineCode", "Link", "Autolink", "URL", "Image"]);

/** True when `raw` is a single `http://` or `https://` URL with no whitespace and a valid host. */
function isHttpUrl(raw: string): boolean {
  if (!/^https?:\/\/\S+$/i.test(raw)) return false;
  try {
    const parsed = new URL(raw);
    return (parsed.protocol === "http:" || parsed.protocol === "https:") && parsed.hostname.length > 0;
  } catch {
    return false;
  }
}

function insideExcluded(state: EditorState, pos: number, side: -1 | 1): boolean {
  for (let node: SyntaxNode | null = syntaxTree(state).resolveInner(pos, side); node; node = node.parent) {
    // `[4]` is a Link to the parser too. Without an address it is only words in brackets (265).
    if (SKIP_NODES.has(node.name) && (node.name !== "Link" || node.getChild("URL"))) return true;
  }
  return false;
}

/** Narrow `from..to` past any leading block marker and outer spaces (same rule as `format-bar.ts`). */
function trimmedSingleLine(state: EditorState, from: number, to: number): { from: number; to: number } | null {
  const doc = state.doc;
  if (doc.lineAt(from).number !== doc.lineAt(to).number) return null;
  let start = Math.min(Math.max(from, markerSpanEnd(state, doc.lineAt(from).number)), to);
  let end = to;
  while (start < end && /\s/.test(doc.sliceString(start, start + 1))) start++;
  while (end > start && /\s/.test(doc.sliceString(end - 1, end))) end--;
  return start < end ? { from: start, to: end } : null;
}

/** Set when a plain paste is on its way, so the paste that follows lands as literal text (218). */
let plainPasteUntil = 0;

/** ⇧⌥⌘V says this with its keydown; the right-click menu has no key, so Swift calls it (241). */
export function nextPasteIsPlain(): void {
  plainPasteUntil = Date.now() + 400;
}

export function pasteLinkExtension(): Extension {
  return EditorView.domEventHandlers({
    keydown(event) {
      if (event.metaKey && event.altKey && event.shiftKey && (event.code === "KeyV" || event.key.toLowerCase() === "v")) {
        nextPasteIsPlain();
      }
      return false;
    },
    paste(event, view) {
      if (Date.now() < plainPasteUntil) {
        plainPasteUntil = 0;
        return false;
      }

      const state = view.state;
      if (state.selection.ranges.length !== 1) return false;
      const range = state.selection.main;
      const raw = event.clipboardData?.getData("text/plain")?.trim() ?? "";
      if (!isHttpUrl(raw)) {
        // Formatting from another app, as markdown (257). Null is a plain paste, as before.
        const made = htmlInsertion(state, event.clipboardData?.getData("text/html") ?? "", raw);
        if (!made) return false;
        view.dispatch({
          changes: { from: made.from, to: made.to, insert: made.insert },
          selection: { anchor: made.caret },
          userEvent: "input.paste",
          annotations: isolateHistory.of("full"),
          scrollIntoView: true,
        });
        event.preventDefault();
        return true;
      }
      if (range.empty) return false;

      const span = trimmedSingleLine(state, range.from, range.to);
      if (!span) return false;

      if (insideExcluded(state, span.from, 1) || insideExcluded(state, span.to, -1)) return false;

      const label = state.doc.sliceString(span.from, span.to);
      // Pasting a URL over a selected URL replaces it rather than nesting `[https://a](https://b)`.
      if (/^(?:https?:\/\/|www\.)\S+$/i.test(label)) return false;

      const inserted = `[${label}](${raw})`;
      view.dispatch({
        changes: { from: span.from, to: span.to, insert: inserted },
        selection: { anchor: span.from + inserted.length },
        userEvent: "input.paste",
        scrollIntoView: true,
      });
      event.preventDefault();
      return true;
    },
  });
}
