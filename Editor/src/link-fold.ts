/*
 * A bare link is drawn as its site and last part, `example.com/…/station-hotel` (278). The file has
 * all of it, and so does a copy.
 *
 * It opens on a click or while it is typed, and folds when the caret leaves. A caret passing through
 * opens nothing: opening can add a row, and that would move the lines below (143).
 */

import { syntaxTree } from "@codemirror/language";
import { type EditorState, type Extension, Prec, StateEffect, StateField, Transaction } from "@codemirror/state";
import { EditorView } from "@codemirror/view";
import { heldReveal, released } from "./pointer-select";

export interface Fold { from: number; to: number; dots?: true }

/** The parts of `url` that are not drawn, as offsets into it. Whatever stands before the site's `@` stays. */
export function foldOf(url: string): Fold[] {
  const parts = /^(https?:\/\/(?:www\.)?|www\.)([^/?#]+)([^?#]*)/i.exec(url);
  if (!parts) return [];
  const folds: Fold[] = [{ from: 0, to: parts[1]!.length }];
  const path = parts[1]!.length + parts[2]!.length;
  const end = path + parts[3]!.replace(/\/+$/, "").length;
  const last = url.lastIndexOf("/", end - 1);
  if (end > path && last > path + 1) folds.push({ from: path + 1, to: last, dots: true });
  if (end < url.length) folds.push({ from: end, to: url.length });
  return folds;
}

interface Span { from: number; to: number }

/** The bare or angle link around or against `pos`, if it is one that folds. */
function linkAt(state: EditorState, pos: number): Span | null {
  for (const side of [-1, 1] as const) {
    let node = syntaxTree(state).resolveInner(pos, side);
    if (node.parent?.name === "Autolink") node = node.parent;
    if (folds(state, node.name, node.parent?.name, node.from, node.to)) return { from: node.from, to: node.to };
  }
  return null;
}

/** Is the node a link drawn folded? One inside `[words](…)` is hidden already, and a definition is not a link. */
export function folds(state: EditorState, name: string, parent: string | undefined, from: number, to: number): boolean {
  if (name === "URL" ? parent === "Link" || parent === "Image" || parent === "LinkReference" : name !== "Autolink") return false;
  return foldOf(state.sliceDoc(from, to).replace(/^<|>$/g, "")).length > 0;
}

/** The link the caret was typed up to. A full stop on the end is not the link's until more follows it. */
function typedLink(state: EditorState): Span | null {
  const { head, empty } = state.selection.main;
  if (!empty) return null;
  const line = state.doc.lineAt(head);
  const tail = /[?!.,:*_~'")\]]*$/.exec(line.text.slice(0, head - line.from))![0].length;
  const link = linkAt(state, head) ?? linkAt(state, head - tail);
  return link && link.from < head ? { from: link.from, to: Math.max(link.to, head) } : null;
}

const open = StateEffect.define<Span>();

const openLink = StateField.define<Span | null>({
  create: () => null,
  update(value, tr) {
    if (tr.annotation(Transaction.addToHistory) === false) return null;
    if (value && tr.docChanged) value = { from: tr.changes.mapPos(value.from, 1), to: tr.changes.mapPos(value.to, -1) };
    for (const effect of tr.effects) if (effect.is(open)) return effect.value;
    // A press holds the page still, and its release is the click (207).
    if (heldReveal()) return value;
    if (tr.docChanged) return typedLink(tr.state);
    const { from, to } = tr.state.selection.main;
    if (tr.effects.some((effect) => effect.is(released))) {
      const link = linkAt(tr.state, from);
      return link && link.from <= from && link.to >= to ? link : null;
    }
    return value && value.from <= from && value.to >= to ? value : null;
  },
});

export function isOpen(view: EditorView, from: number, to: number): boolean {
  const link = view.state.field(openLink, false);
  return !!link && view.hasFocus && link.from < to && link.to > from;
}

/** Did this transaction open or fold a link? */
export const linkOpened = (before: EditorState, after: EditorState) => before.field(openLink, false) !== after.field(openLink, false);

/* A delete against a folded link opens it first. CodeMirror takes hidden text whole, so ⌫ at the end
 * would take a `?query` nobody could see go. */
const openForDelete = EditorView.domEventHandlers({
  keydown(event, view) {
    const back = event.key === "Backspace" || (event.ctrlKey && /^[hwu]$/.test(event.key));
    if (!back && event.key !== "Delete" && !(event.ctrlKey && /^[dk]$/.test(event.key))) return false;
    const { head, empty } = view.state.selection.main;
    const link = empty ? linkAt(view.state, head) : null;
    if (link && (back ? link.from < head : link.to > head)) view.dispatch({ effects: open.of(link) });
    return false;
  },
});

export const linkFold: Extension = [openLink, Prec.highest(openForDelete)];
