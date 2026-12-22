import { syntaxTree } from "@codemirror/language";
import { isolateHistory } from "@codemirror/commands";
import { type EditorState, StateEffect, StateField, type Extension } from "@codemirror/state";
import { Decoration, type DecorationSet, EditorView, ViewPlugin, type ViewUpdate } from "@codemirror/view";

/**
 * Spelling (255): the page says which text is on screen, macOS says which words are wrong, and the
 * page draws the line. Nothing here changes a note except `replace`, which the user picks from a menu.
 */

export interface Chunk { from: number; text: string }

interface Outgoing {
  check(generation: number, chunks: Chunk[]): void;
  /** The misspelled word under a right-click, or "" for anywhere else. */
  contextWord(word: string): void;
}

/** Long enough that a pause between two words is not a check, short enough to feel like it noticed. */
const PAUSE = 500;

/** Code, addresses and markup hold no words to spell. A link's label goes with its link. */
const SKIPPED = new Set([
  "FencedCode", "CodeBlock", "InlineCode", "Link", "Autolink", "URL", "Image", "HTMLTag", "HTMLBlock",
  "Comment", "CommentBlock", "LinkReference", "FootnoteReference", "FootnoteLabel",
]);

const misspelled = Decoration.mark({ class: "pane-misspelled" });
const setMarks = StateEffect.define<DecorationSet>();

interface Marks {
  set: DecorationSet;
  /** Where the caret was left by typing: the word it touches is not finished, so not judged yet. */
  typingAt: number | null;
}

const marks = StateField.define<Marks>({
  create: () => ({ set: Decoration.none, typingAt: null }),
  update(value, tr) {
    let { set, typingAt } = value;
    if (tr.docChanged) {
      set = set.map(tr.changes);
      // A word whose letters changed is a different word.
      tr.changes.iterChangedRanges((_a, _b, from, to) => {
        set = set.update({ filterFrom: from, filterTo: to, filter: (f, t) => t < from || f > to });
      });
      typingAt = tr.newSelection.main.head;
    } else if (tr.selection) {
      typingAt = null;
    }
    for (const effect of tr.effects) if (effect.is(setMarks)) set = effect.value;
    return set === value.set && typingAt === value.typingAt ? value : { set, typingAt };
  },
  provide: (field) =>
    EditorView.decorations.from(field, ({ set, typingAt }) =>
      typingAt === null ? set : set.update({ filterFrom: typingAt, filterTo: typingAt, filter: () => false })),
});

const wordish = /[\p{L}\p{M}\p{N}'’]/u;

/** `from`–`to` of the text to check, with what is not prose blanked to spaces so offsets hold. */
export function chunkOf(state: EditorState, from: number, to: number): Chunk {
  const { doc } = state;
  // Out to whole words, and no further: a note can be one line a megabyte long.
  for (let n = 0; n < 60 && from > 0 && wordish.test(doc.sliceString(from - 1, from)); n++) from--;
  for (let n = 0; n < 60 && to < doc.length && wordish.test(doc.sliceString(to, to + 1)); n++) to++;
  const text = doc.sliceString(from, to);
  const holes: [number, number][] = [];
  if (from === 0 && doc.line(1).text === "---") {
    for (let n = 2; n <= Math.min(doc.lines, 60); n++) {
      if (doc.line(n).text === "---") { holes.push([0, doc.line(n).to]); break; }
    }
  }
  syntaxTree(state).iterate({
    from, to,
    enter: (node) => {
      if (!SKIPPED.has(node.name)) return true;
      holes.push([node.from, node.to]);
      return false;
    },
  });
  let out = "", at = 0;
  for (const [a, b] of holes.sort((x, y) => x[0] - y[0])) {
    const start = Math.max(at, a - from), end = Math.min(text.length, b - from);
    if (end <= start) continue;
    out += text.slice(at, start) + text.slice(start, end).replace(/[^\n]/g, " ");
    at = end;
  }
  return { from, text: out + text.slice(at) };
}

/** Whether a word the checker flagged is one a person would call a word. */
export function isProse(state: EditorState, from: number, to: number): boolean {
  const line = state.doc.lineAt(from);
  if (to > line.to) return false;
  const a = from - line.from, b = to - line.from;
  const word = line.text.slice(a, b);
  if (/\p{Ll}\p{Lu}/u.test(word)) return false; // camelCase
  // Half of a word a marker stands inside, as in un**bold**ed.
  // Only what is near: this runs for every marked word, and a line can hold a picture's data (262).
  const before = line.text.slice(Math.max(0, a - 200), a), after = line.text.slice(b, b + 200);
  if (/[\p{L}\p{N}][*_~=`]+$/u.test(before) || /^[*_~=`]+[\p{L}\p{N}]/u.test(after)) return false;
  // A path, an address, a file name or an identifier.
  const token = /\S*$/.exec(before)![0] + word + /^\S*/.exec(after)![0];
  return !/[/\\@]|\w_\w|\p{L}\.\p{L}/u.test(token);
}

export function spelling(send: Outgoing) {
  let view: EditorView | null = null;
  let enabled = false;
  let onScreen = false;
  let generation = 0;
  let timer = 0;
  let target: { from: number; to: number; word: string } | null = null;

  const arm = () => {
    clearTimeout(timer);
    // A timer, never an animation frame: those stop while the pane is hidden.
    if (enabled && onScreen) timer = window.setTimeout(ask, PAUSE);
  };

  const ask = () => {
    if (!view || !enabled || !onScreen) return;
    if (view.composing) return arm(); // a mark would split the text an input method is holding (209)
    const chunks = view.visibleRanges.map(({ from, to }) => chunkOf(view!.state, from, to)).filter(({ text }) => /\p{L}/u.test(text));
    if (chunks.length > 0) send.check(generation, chunks);
  };

  const clear = () => {
    generation++;
    target = null;
    if (view && view.state.field(marks).set.size > 0) view.dispatch({ effects: setMarks.of(Decoration.none) });
  };

  const plugin = ViewPlugin.define((made) => {
    view = made;
    return {
      update(update: ViewUpdate) {
        if (update.docChanged) {
          generation++;
          target = null;
        }
        if (update.docChanged || update.viewportChanged) arm();
      },
    };
  });

  const extension: Extension = [marks, plugin];

  return {
    extension,

    /** Swift's answer. One for text that has changed since is dropped; the change asked again. */
    show(answered: number, ranges: [number, number][]): void {
      if (!view || !enabled || answered !== generation) return;
      if (view.composing) return arm();
      const { state } = view;
      const found = ranges.filter(([from, to]) => from < to && to <= state.doc.length && isProse(state, from, to));
      view.dispatch({ effects: setMarks.of(Decoration.set(found.map(([from, to]) => misspelled.range(from, to)), true)) });
    },

    setEnabled(on: boolean): void {
      if (on === enabled) return;
      enabled = on;
      if (on) arm();
      else { clearTimeout(timer); clear(); }
    },

    /** Nothing is checked before the pane has been seen, or while it is away. */
    setOnScreen(on: boolean): void {
      if (on === onScreen) return;
      onScreen = on;
      if (on) arm();
      else clearTimeout(timer);
    },

    /** Another note, or a word just learned: what was marked no longer holds. */
    recheck(): void {
      clear();
      arm();
    },

    /** A right-click in the note: remembers the word for `replace` and tells Swift what it is. */
    contextMenu(event: MouseEvent, inNote: boolean): void {
      target = null;
      if (view && enabled && inNote) {
        const at = view.posAtCoords({ x: event.clientX, y: event.clientY });
        if (at !== null) {
          view.state.field(marks).set.between(at, at, (from, to) => {
            target = { from, to, word: view!.state.doc.sliceString(from, to) };
            return false;
          });
        }
      }
      send.contextWord(target ? (target as { word: string }).word : "");
    },

    /** One ordinary edit, so it is one undo step and is written like any other (10, 243). */
    replace(word: string, replacement: string): void {
      if (!view || !target || target.word !== word) return;
      const { from, to } = target;
      if (view.state.doc.sliceString(from, to) !== word) return;
      view.dispatch({
        changes: { from, to, insert: replacement },
        selection: { anchor: from + replacement.length },
        userEvent: "input.replace",
        annotations: isolateHistory.of("full"),
        scrollIntoView: true,
      });
      view.focus();
    },
  };
}
