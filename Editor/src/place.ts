/*
 * The pane comes back and the paragraph the caret is in is washed with the accent, then fades (280).
 *
 * One element behind the text, faded by the compositor, so it moves nothing and typing never waits for it. It is in
 * the pane and not in the note's scroller, which stops at the measure and would cut it short in a wide pane.
 */

import { syntaxTree } from "@codemirror/language";
import type { EditorState } from "@codemirror/state";
import type { EditorView } from "@codemirror/view";

const TEXT = /^(?:Paragraph|Task|ATXHeading\d|SetextHeading\d|FencedCode|CodeBlock|HTMLBlock)$/;
/** How far the wash stands past the text, above and below. */
const PAST = 3;

/** The first and last line of the paragraph the caret is in. */
function paragraph(state: EditorState): [number, number] {
  const line = state.doc.lineAt(state.selection.main.head);
  let node = line.length ? syntaxTree(state).resolveInner(line.to, -1) : null;
  while (node && !TEXT.test(node.name)) node = node.parent;
  return node ? [state.doc.lineAt(node.from).number, state.doc.lineAt(node.to).number] : [line.number, line.number];
}

const paneOf = (view: EditorView) => view.dom.closest<HTMLElement>(".pane__content")!;

let unfollow = () => {};

export function clearPlace(view: EditorView): void {
  unfollow();
  paneOf(view).querySelector(".pane-place")?.remove();
}

export function showPlace(view: EditorView): void {
  clearPlace(view);
  if (view.state.doc.length === 0) return;
  view.requestMeasure({
    key: showPlace,
    read() {
      const { doc } = view.state;
      const [first, last] = paragraph(view.state);
      const top = view.lineBlockAt(doc.line(first).from).top;
      const bottom = view.lineBlockAt(doc.line(last).to).bottom;
      // The gap above a block is its first line's padding (251), and no part of the paragraph.
      const node = view.domAtPos(doc.line(first).from).node;
      const el = (node instanceof Element ? node : node.parentElement)?.closest(".cm-line");
      const gap = el && view.posAtDOM(el) === doc.line(first).from ? parseFloat(getComputedStyle(el).paddingTop) : 0;
      const origin = view.documentTop - paneOf(view).getBoundingClientRect().top;
      return { top: origin + top + gap - PAST, height: bottom - top - gap + 2 * PAST };
    },
    write({ top, height }) {
      clearPlace(view);
      const wash = document.createElement("div");
      wash.className = "pane-place";
      wash.style.top = `${top}px`;
      wash.style.height = `${height}px`;
      wash.addEventListener("animationend", () => clearPlace(view));
      const from = view.scrollDOM.scrollTop;
      const follow = () => { wash.style.transform = `translateY(${from - view.scrollDOM.scrollTop}px)`; };
      view.scrollDOM.addEventListener("scroll", follow);
      unfollow = () => view.scrollDOM.removeEventListener("scroll", follow);
      paneOf(view).prepend(wash);
    },
  });
}
