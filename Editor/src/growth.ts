/*
 * The text stays where it is while the window grows to hold it (282).
 *
 * The window answers a new height a few frames late. Until it does, the caret's new line is below the edge, and
 * CodeMirror would scroll to it and the window would undo that a frame later. So while the window is expected to
 * follow, the scroll waits. If the window has stopped growing by then, the caret is scrolled to after all.
 */

import type { Extension } from "@codemirror/state";
import { EditorView } from "@codemirror/view";

/** About twice the slowest answer measured, 85 ms. Only a window that cannot grow is ever waited out. */
const ANSWER = 160;

export interface Growth {
  extension: Extension;
  /** True from the edit that needs more room until the window has it. */
  waiting(): boolean;
  /** The window has a new size. */
  resized(view: EditorView): void;
  /** Another note is on the page: it opens at its caret. */
  reset(): void;
}

/** `hasRoom` says whether the window is as tall as the note last asked for. */
export function growth(hasRoom: () => boolean, settled: () => void): Growth {
  let typed = false;
  let atTop = false;
  let timer = 0;

  const stop = () => { clearTimeout(timer); timer = 0; };
  const wait = (view: EditorView) => {
    stop();
    // A frame more, so that after a stall an answer that is already in is heard first.
    timer = window.setTimeout(() => requestAnimationFrame(() => {
      if (!timer) return;
      timer = 0;
      settled();
      if (!hasRoom()) view.dispatch({ effects: EditorView.scrollIntoView(view.state.selection.main.head) });
    }), ANSWER);
  };

  return {
    extension: [
      EditorView.updateListener.of((update) => {
        if (!update.docChanged) return;
        typed = update.transactions.some((tr) => ["input", "delete", "move", "undo", "redo"].some((name) => tr.isUserEvent(name)));
      }),
      // WebKit puts typed text in itself, and scrolls to the caret itself, before or after the editor hears of it.
      EditorView.domEventObservers({
        beforeinput(_, view) { if (!timer) atTop = view.scrollDOM.scrollTop === 0; },
        scroll(_, view) { if (timer && view.scrollDOM.scrollTop > 0) view.scrollDOM.scrollTop = 0; },
      }),
      EditorView.scrollHandler.of((view) => {
        const { scrollTop, scrollHeight, clientHeight } = view.scrollDOM;
        if (!timer) {
          if (!typed || (scrollTop > 0 && !atTop) || scrollHeight <= clientHeight || !hasRoom()) return false;
          wait(view);
        }
        if (scrollTop > 0) view.scrollDOM.scrollTop = 0;
        return true;
      }),
    ],
    waiting: () => timer !== 0,
    resized(view) {
      if (!timer) return;
      if (hasRoom()) { stop(); settled(); } else wait(view);
    },
    reset() { typed = false; stop(); },
  };
}
