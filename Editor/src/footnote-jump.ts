/*
 * ⌘-click on a footnote's number goes to its note, and on the note's label back to where it was read (283).
 */

import { ensureSyntaxTree, syntaxTree } from "@codemirror/language";
import { type EditorState, type Extension, StateEffect, StateField } from "@codemirror/state";
import { EditorView } from "@codemirror/view";

interface Mark { from: number; to: number; label: string; isNote: boolean }

/** Where the reader was: the end of the number last followed. */
const followed = StateEffect.define<number>();
const cameFrom = StateField.define<number | null>({
  create: () => null,
  update(at, tr) {
    for (const effect of tr.effects) if (effect.is(followed)) return effect.value;
    return at === null ? null : tr.changes.mapPos(at, -1);
  },
});

/** Every number and every note's label, in order. Code holds none, and capitals do not count. */
function marks(state: EditorState): Mark[] {
  const out: Mark[] = [];
  (ensureSyntaxTree(state, state.doc.length, 100) ?? syntaxTree(state)).iterate({
    enter({ name, from, to }) {
      if (name !== "FootnoteReference" && name !== "FootnoteLabel") return;
      const label = /^\[\^([^\]]*)/.exec(state.sliceDoc(from, to))?.[1] ?? "";
      out.push({ from, to, label: label.toLowerCase(), isNote: name === "FootnoteLabel" });
    },
  });
  return out;
}

/** Where a ⌘-click at `pos` goes, or null when it is on no footnote or the other end is missing. */
function jumpFrom(state: EditorState, pos: number): { to: number; mark: Mark } | null {
  const all = marks(state);
  const mark = all.find((m) => m.from <= pos && pos < m.to) ?? all.find((m) => m.to === pos);
  if (!mark) return null;
  const ends = all.filter((m) => m.isNote !== mark.isNote && m.label === mark.label);
  if (ends.length === 0) return null;
  if (mark.isNote) return { to: (ends.find((m) => m.to === state.field(cameFrom)) ?? ends[0]!).to, mark };
  // The note's first word, past the label's colon and space.
  const { to } = ends[0]!;
  return { to: to + /^:?[ \t]*/.exec(state.sliceDoc(to, state.doc.lineAt(to).to))![0].length, mark };
}

export const footnoteJump: Extension = [
  cameFrom,
  EditorView.domEventHandlers({
    mousedown(event, view) {
      if (!event.metaKey || event.button !== 0) return false;
      if (!(event.target as Element).closest?.(".pane-footnote, .pane-footnote-label")) return false;
      const pos = view.posAtCoords({ x: event.clientX, y: event.clientY });
      const jump = pos === null ? null : jumpFrom(view.state, pos);
      if (!jump) return false;
      event.preventDefault();
      view.dispatch({
        selection: { anchor: jump.to },
        effects: [EditorView.scrollIntoView(jump.to, { y: "center" }), ...(jump.mark.isNote ? [] : [followed.of(jump.mark.to)])],
        userEvent: "select.pointer",
      });
      return true;
    },
  }),
];
