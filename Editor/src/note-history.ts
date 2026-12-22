/*
 * ⌘Z belongs to the note on screen, and each note keeps its own steps until Pane quits — decision 243.
 *
 * A note's undo history is kept beside the text it was left with, and handed back only if the note
 * returns with that text. Anything changed from outside starts fresh.
 */

import { history, historyField } from "@codemirror/commands";
import { EditorState, Transaction, type Extension } from "@codemirror/state";

interface Kept {
  text: string;
  steps: unknown;
}

const NOTES = 20;
const CHARACTERS = 2_000_000;

/** Oldest first; a `Map` keeps insertion order. */
const kept = new Map<string, Kept>();

const withoutTail = (text: string): string => text.replace(/\n+$/, "");

export function keepHistory(filename: string, state: EditorState): void {
  const steps = state.field(historyField, false);
  if (!steps) return;
  kept.delete(filename);
  kept.set(filename, { text: state.doc.toString(), steps });
  let total = 0;
  for (const note of kept.values()) total += note.text.length;
  for (const [name, note] of kept) {
    if (kept.size <= NOTES && total <= CHARACTERS) break;
    kept.delete(name);
    total -= note.text.length;
  }
}

/** The history to load with a note: its own steps, or an empty one. */
export function historyFor(filename: string | null, text: string): Extension {
  const note = filename ? kept.get(filename) : undefined;
  if (!note || withoutTail(note.text) !== withoutTail(text)) return history();
  let steps = note.steps;
  if (note.text !== text) {
    // A save ends the file in one newline (79) and the buffer may not have had it. Carry the steps
    // over that change, or most freshly typed notes would lose them.
    const from = withoutTail(text).length;
    steps = EditorState.create({
      doc: note.text,
      extensions: [historyField.init(() => note.steps), history()],
    }).update({
      changes: { from, to: note.text.length, insert: text.slice(from) },
      annotations: Transaction.addToHistory.of(false),
    }).state.field(historyField);
  }
  return [historyField.init(() => steps), history()];
}

export function forgetHistories(): void {
  kept.clear();
}
