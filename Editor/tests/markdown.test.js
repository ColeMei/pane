/*
 * The markdown torture suite: what a text worker actually does to an editor.
 *
 * Separate from `commands.test.js` because it asks a different question. That file is about the
 * **commands** — eleven of them against every shape of selection. This one is about the
 * **keyboard**: what a person typing markdown gets, measured against our locked decisions first,
 * CommonMark second, and Typora third.
 *
 * It started as an instrument, printing divergences and exiting 0 while eleven of them waited for a
 * decision. All eleven are fixed, so it is a gate now: red means a regression.
 *
 * Two things make it different from everything already here:
 *
 * 1. **It types.** Every case in `commands.test.js` sets a document and presses a command. Nothing
 *    in this repo has ever driven the editor a keystroke at a time, and every list bug this project
 *    has had was found by a person typing (decisions 85, 100, 103). Typing goes through the
 *    `EditorView.inputHandler` facet, which is where `bulletInputRule` and `checkboxInputRule` live,
 *    so `- ` and `[] ` behave here exactly as they do under a real keyboard.
 *
 * 2. **It looks.** Bytes are only half the claim. A nested list whose bytes are right and whose
 *    third level renders at the second level's indent is still broken, so structure (which
 *    decoration classes and widgets landed where) and geometry (where the marker and the text
 *    actually are, in pixels) are asserted alongside the buffer.
 *
 * Not asserted: colour and anything else needing `getComputedStyle` on a painted value. The probe's
 * window is offscreen and never key, and computed values are stale there (measured).
 */

// ------------------------------------------------------------------------------------------------
// The keyboard
// ------------------------------------------------------------------------------------------------

const KEYCODE = {
  Enter: 13, Tab: 9, Backspace: 8, ArrowUp: 38, ArrowDown: 40,
  ArrowLeft: 37, ArrowRight: 39, Escape: 27,
};

/**
 * A driver that types the way a person does.
 *
 * `view.dispatch` is not typing. Real input reaches CodeMirror through the `inputHandler` facet
 * first, and Pane puts two rules in there — the one that makes `[] ` a checkbox and the one that
 * makes a new bullet take the marker the list above it is using (decision 59). A case that
 * dispatched its text straight into the document would skip both and quietly test nothing.
 *
 * The facet is reached off `view.constructor` because this module is imported as a data: URL and
 * has no access to the bundle's own imports. `EditorView.inputHandler` is a static, and esbuild
 * keeps it.
 */
function driver(view, doc) {
  const EditorView = view.constructor;
  const content = doc.querySelector(".cm-content");

  const type = (text) => {
    for (const ch of text) {
      const { from, to } = view.state.selection.main;
      const handlers = view.state.facet(EditorView.inputHandler);
      // The fifth argument is CodeMirror's `defaultInsert`, and it has to be the real thing: it
      // returns the transaction the plain insert *would* have made, and `autoCloseTags` — which is
      // live in Pane, because markdown embeds HTML — reads `.state` off it. A stand-in returning a
      // plain object throws on every `>` that closes a tag, which is one confident false bug report
      // this file already produced.
      const defaultInsert = () => view.state.update({
        changes: { from, to, insert: ch },
        selection: { anchor: from + ch.length },
        userEvent: "input.type",
        scrollIntoView: true,
      });
      let handled = false;
      for (const handler of handlers) {
        if (handler(view, from, to, ch, defaultInsert)) {
          handled = true;
          break;
        }
      }
      if (handled) continue;
      view.dispatch({
        changes: { from, to, insert: ch },
        selection: { anchor: from + ch.length },
        userEvent: "input.type",
      });
    }
  };

  const press = (key, mods = {}) =>
    content.dispatchEvent(new KeyboardEvent("keydown", {
      key,
      code: key,
      keyCode: KEYCODE[key] ?? 0,
      bubbles: true,
      cancelable: true,
      ...mods,
    }));

  /** A fresh note. Not an edit — a note arriving from Swift is not something you can undo. */
  const reset = () => {
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "" } });
    view.dispatch({ selection: { anchor: 0 } });
  };

  /** A note that already existed, as if opened. Same reason: not an edit. */
  const load = (text) => {
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: text } });
    view.dispatch({ selection: { anchor: 0 } });
  };

  const at = (needle, offset = 0) => {
    const index = view.state.doc.toString().indexOf(needle);
    if (index < 0) throw new Error(`no ${JSON.stringify(needle)} in the document`);
    view.dispatch({ selection: { anchor: index + offset } });
  };

  const text = () => view.state.doc.toString();

  return { type, press, reset, load, at, text, content };
}

/** A recorder that counts what passed and keeps what did not, with the keystrokes that got there. */
function recorder(section) {
  const failures = [];
  let checked = 0;
  return {
    get checked() { return checked; },
    failures,
    check(name, want, got, keys) {
      checked += 1;
      if (Object.is(want, got)) return true;
      failures.push({
        case: `${section} · ${name}${keys ? `  [${keys}]` : ""}`,
        want: show(want),
        got: show(got),
      });
      return false;
    },
  };
}

/** Newlines and spaces are the subject here, so they are printed rather than left invisible. */
function show(value) {
  if (typeof value !== "string") return String(value);
  return value.replace(/\n/g, "⏎").replace(/ /g, "·");
}

// ------------------------------------------------------------------------------------------------
// Reading the rendering
// ------------------------------------------------------------------------------------------------

/** Half a pixel matters here — the list lead-in is 6.5 — so these round to a tenth, not to a whole. */
const round = (value) => Math.round(value * 10) / 10;

function inspector(view, doc) {
  const lineEl = (n) => {
    const at = view.domAtPos(view.state.doc.line(n).from);
    const node = at.node.nodeType === 1 ? at.node : at.node.parentElement;
    return node.closest(".cm-line");
  };

  /** Every `pane-line-li-N` class on the line, in the order the DOM carries them. */
  const depthClasses = (n) => {
    const el = lineEl(n);
    if (!el) return [];
    return [...el.classList].filter((c) => /^pane-line-li-\d$/.test(c)).map((c) => Number(c.slice(-1)));
  };

  /**
   * The level the line is actually indented to.
   *
   * The **max**, not the first, and that is a finding rather than a detail: a nested line carries
   * its own class *and* every ancestor item's, because a `ListItem`'s range covers the list beneath
   * it. The four rules are equal specificity, so which one wins is decided by their order in
   * `markdown.css` — deepest last, so deepest wins, and the rendering is right for a reason nobody
   * wrote down. Reordering that block would silently un-indent every nested list in the app.
   */
  const renderedDepth = (n) => {
    const levels = depthClasses(n);
    return levels.length ? Math.max(...levels) : 0;
  };

  /** What the reader sees standing in for the marker: a glyph, a number, a checkbox, or the raw text. */
  const marker = (n) => {
    const el = lineEl(n);
    if (!el) return null;
    // A bullet is a drawn shape rather than a character now (decision 122), so what identifies it
    // is which shape was asked for. The three names stand in for the three glyphs that used to be
    // set here, so the cases below still read as "level two draws a ring".
    const bullet = el.querySelector(".pane-list-marker");
    if (bullet) {
      const depth = [...bullet.classList].find((c) => c.startsWith("pane-bullet-"));
      return { "pane-bullet-1": "•", "pane-bullet-2": "◦", "pane-bullet-3": "▪" }[depth] ?? "?";
    }
    const number = el.querySelector(".pane-list-number");
    if (number) return number.textContent.trim();
    const task = el.querySelector(".pane-task");
    if (task) return task.className.includes("--done") ? "[x]" : "[ ]";
    // The marker and its space are two boxes (decision 145); this reader is asked for both.
    const raw = el.querySelector(".pane-syntax-listmark");
    if (raw) return `raw:${raw.textContent}${el.querySelector(".pane-syntax-listgap")?.textContent ?? ""}`;
    return "";
  };

  /** Left edge of the first painted thing on the line — the marker when there is one. */
  const leftEdge = (n) => {
    const el = lineEl(n);
    if (!el) return null;
    const range = doc.createRange();
    range.selectNodeContents(el);
    const rects = [...range.getClientRects()].filter((r) => r.width > 0);
    return rects.length ? round(rects[0].left) : null;
  };

  /** Left edge of the item's *text*, which is what has to line up down a level. */
  const textEdge = (n) => {
    const el = lineEl(n);
    if (!el) return null;
    const skip = new Set(["pane-list-marker", "pane-list-number", "pane-list-gap", "pane-task", "pane-syntax-listmark", "pane-syntax-listgap"]);
    for (const node of el.childNodes) {
      if (node.nodeType === 1 && [...node.classList].some((c) => skip.has(c))) continue;
      const range = doc.createRange();
      range.selectNodeContents(node.nodeType === 1 ? node : el);
      if (node.nodeType !== 1) range.setStart(node, 0), range.setEnd(node, node.length);
      const rect = [...range.getClientRects()].filter((r) => r.width > 0)[0];
      if (rect) return round(rect.left);
    }
    return null;
  };

  const height = (n) => Math.round(lineEl(n).getBoundingClientRect().height);

  /** Where the editor's text column starts, so an indent can be measured from its own origin. */
  const contentOrigin = () => {
    const el = doc.querySelector(".cm-content");
    return round(el.getBoundingClientRect().left + parseFloat(getComputedStyle(el).paddingLeft));
  };

  /** The left edge of a marker's **ink**, not of the box it is centred in — decision 122.
   *
   * `leftEdge` returns the first painted rect, and an `inline-block` marker paints its whole box,
   * so it answers "where does the slot start" and not "where is the dot". Those were the same
   * number while markers were left-aligned in the slot, and the reference's 6.5 is the second one. */
  const markerInk = (n) => {
    const el = lineEl(n);
    const marker = el?.querySelector(".pane-list-marker, .pane-list-number, .pane-task");
    if (!marker) return null;
    const rect = (() => {
      if (marker.classList.contains("pane-task")) return marker.getBoundingClientRect();
      // A drawn bullet has no text to measure, and its shape is centred in the box by the
      // stylesheet, so the box's centre *is* the ink's centre. Width is the shape's, not the box's.
      // The drawn shape is a real element precisely so it can be measured here.
      const shape = marker.querySelector("i");
      if (shape) return shape.getBoundingClientRect();
      const walker = doc.createTreeWalker(marker, NodeFilter.SHOW_TEXT);
      let node;
      while ((node = walker.nextNode())) {
        if (!node.textContent.replace(/\s/g, "").length) continue;
        const range = doc.createRange();
        range.selectNodeContents(node);
        return range.getBoundingClientRect();
      }
      return null;
    })();
    if (!rect) return null;
    return { left: round(rect.left), right: round(rect.right),
             centre: round((rect.left + rect.right) / 2),
             middle: round((rect.top + rect.bottom) / 2) };
  };

  /** The vertical middle of the line's own text, to check a marker against — decision 122.
   *
   * Every geometry case in this file measured horizontal positions, so a marker painted near the
   * bottom of its line passed all of them. Reported on sight: "why are the two dots much lower". */
  const textMiddle = (n) => {
    const el = lineEl(n);
    const skip = ["pane-list-marker","pane-list-number","pane-list-gap","pane-task","pane-syntax-listmark","pane-syntax-listgap",
                  "pane-syntax-taskmark"];
    const walker = doc.createTreeWalker(el, NodeFilter.SHOW_TEXT);
    let node;
    while ((node = walker.nextNode())) {
      let p = node.parentElement, inside = false;
      while (p && p !== el) { if (skip.some((c) => p.classList.contains(c))) { inside = true; break; } p = p.parentElement; }
      if (inside || !node.textContent.trim().length) continue;
      const range = doc.createRange();
      range.selectNodeContents(node);
      const r = range.getBoundingClientRect();
      return round((r.top + r.bottom) / 2);
    }
    return null;
  };

  /** Where a given word is actually painted on the line — decision 122.
   *
   * `textEdge` answers where the line's first non-marker *node* starts, and that was not enough:
   * a task's `[ ] ` was literal text at the head of that same node, so the node began in the right
   * place while every word after it sat 24px right. The question a reader asks is where the words
   * are, so this finds the word. */
  const wordEdge = (n, word) => {
    const el = lineEl(n);
    if (!el) return null;
    const walker = doc.createTreeWalker(el, NodeFilter.SHOW_TEXT);
    let node;
    while ((node = walker.nextNode())) {
      const at = node.textContent.indexOf(word);
      if (at < 0) continue;
      const range = doc.createRange();
      range.setStart(node, at);
      range.setEnd(node, at + word.length);
      const rect = [...range.getClientRects()].filter((r) => r.width > 0)[0];
      if (rect) return round(rect.left);
    }
    return null;
  };

  /** Every decoration class on the line, so a construct can say what it rendered as. */
  // Not the ones that say where in a block the line stands or how much air it has (250, 251).
  const classes = (n) => [...lineEl(n).classList]
    .filter((c) => c.startsWith("pane-") && !/-(first|last|gap-item|gap-after|blank-after)$/.test(c)).sort().join(" ");

  /** Everything the line actually puts on screen. `hide` is a replace decoration, so hidden source
   * is not in the DOM at all and `textContent` is already the truth. */
  const visibleText = (n) => lineEl(n).textContent;

  return { lineEl, renderedDepth, depthClasses, marker, leftEdge, textEdge, height, classes,
           visibleText, contentOrigin, markerInk, wordEdge, textMiddle };
}

// ------------------------------------------------------------------------------------------------
// A. Lists, built the way a person builds them
// ------------------------------------------------------------------------------------------------

/**
 * Every case here is a keystroke script, and every expectation is what Typora and Obsidian both do
 * unless a locked decision says otherwise. Where our editor disagrees the case is red, which is the
 * point of the file.
 */
export function runTypedLists(view, doc) {
  const r = recorder("typed lists");
  const d = driver(view, doc);
  const i = inspector(view, doc);

  // --- one level, each kind ---------------------------------------------------------------------

  d.reset();
  d.type("- alpha");
  d.press("Enter");
  d.type("bravo");
  r.check("Enter continues a bulleted list", "- alpha\n- bravo", d.text(), "- alpha ⏎ bravo");

  d.reset();
  d.type("1. alpha");
  d.press("Enter");
  d.type("bravo");
  r.check("Enter continues a numbered list", "1. alpha\n2. bravo", d.text(), "1. alpha ⏎ bravo");

  d.reset();
  d.type("[] alpha");
  r.check("[] becomes a checkbox as you type", "- [ ] alpha", d.text(), "[] alpha");

  d.reset();
  d.type("[] alpha");
  d.press("Enter");
  d.type("bravo");
  r.check("Enter continues a task list", "- [ ] alpha\n- [ ] bravo", d.text(), "[] alpha ⏎ bravo");

  // Decision 59: a new bullet takes the marker the list above it is using.
  d.reset();
  d.type("* alpha");
  d.press("Enter");
  d.type("bravo");
  r.check("a starred list stays starred", "* alpha\n* bravo", d.text(), "* alpha ⏎ bravo");

  d.reset();
  d.type("+ alpha");
  d.press("Enter");
  d.type("bravo");
  r.check("a plus list stays plus", "+ alpha\n+ bravo", d.text(), "+ alpha ⏎ bravo");

  // `1)` is CommonMark's other ordered delimiter, and a file can arrive carrying it.
  d.reset();
  d.type("1) alpha");
  d.press("Enter");
  d.type("bravo");
  r.check("a paren-delimited list continues as itself", "1) alpha\n2) bravo", d.text(),
    "1) alpha ⏎ bravo");

  // --- going down: Tab ---------------------------------------------------------------------------

  // A nested item has to be indented to where its parent's *text* starts, or the file means
  // something else everywhere but here: 2 under `- `, 3 under `1. `. CommonMark decides this, and
  // Typora and Obsidian both indent to the content column.
  d.reset();
  d.type("- alpha");
  d.press("Enter");
  d.press("Tab");
  d.type("bravo");
  r.check("Tab nests under a bullet", "- alpha\n  - bravo", d.text(), "- alpha ⏎ ⇥ bravo");

  d.reset();
  d.type("1. alpha");
  d.press("Enter");
  d.press("Tab");
  d.type("bravo");
  r.check("Tab nests under a number", "1. alpha\n   1. bravo", d.text(), "1. alpha ⏎ ⇥ bravo");

  d.reset();
  d.type("[] alpha");
  d.press("Enter");
  d.press("Tab");
  d.type("bravo");
  r.check("Tab nests under a task", "- [ ] alpha\n  - [ ] bravo", d.text(),
    "[] alpha ⏎ ⇥ bravo");

  // Three levels, which is where a per-level indent that is wrong compounds.
  d.reset();
  d.type("- one");
  d.press("Enter"); d.press("Tab"); d.type("two");
  d.press("Enter"); d.press("Tab"); d.type("three");
  r.check("three bulleted levels", "- one\n  - two\n    - three", d.text(),
    "- one ⏎ ⇥ two ⏎ ⇥ three");

  d.reset();
  d.type("1. one");
  d.press("Enter"); d.press("Tab"); d.type("two");
  d.press("Enter"); d.press("Tab"); d.type("three");
  r.check("three numbered levels", "1. one\n   1. two\n      1. three", d.text(),
    "1. one ⏎ ⇥ two ⏎ ⇥ three");

  // Four, because `pane-line-li-4` exists and something has to reach it.
  d.reset();
  d.type("- one");
  d.press("Enter"); d.press("Tab"); d.type("two");
  d.press("Enter"); d.press("Tab"); d.type("three");
  d.press("Enter"); d.press("Tab"); d.type("four");
  r.check("four bulleted levels", "- one\n  - two\n    - three\n      - four", d.text(),
    "- one ⏎⇥ two ⏎⇥ three ⏎⇥ four");

  // Tab in the middle of an item's text indents the item, it does not insert a tab stop.
  d.reset();
  d.type("- alpha");
  d.press("Enter");
  d.type("bravo");
  d.at("bravo", 2);
  d.press("Tab");
  r.check("Tab with the caret inside the text still indents the item", "- alpha\n  - bravo",
    d.text(), "caret mid-word, ⇥");

  // The first item of a list has nothing to be a child of. Pressing Tab there used to fall through
  // to CodeMirror's generic `indentMore`, which put two spaces in front of the marker and then four
  // — and four spaces under a blank line is an indented code block to pandoc, not a list at all.
  // Refusing has to mean the key is *consumed*, not handed on.
  d.reset();
  d.type("- one");
  d.press("Tab");
  r.check("Tab on the first item of a list does nothing", "- one", d.text(), "- one ⇥");

  d.reset();
  d.type("- one");
  d.press("Tab");
  d.press("Tab");
  r.check("Tab on the first item does nothing twice either", "- one", d.text(), "- one ⇥ ⇥");

  d.reset();
  d.type("1. one");
  d.press("Tab");
  r.check("Tab on the first item of a numbered list does nothing", "1. one", d.text(), "1. one ⇥");

  // The same guard on the second level: an item that is already the first child of its parent has
  // no sibling above it to nest under either.
  d.reset();
  d.type("- one");
  d.press("Enter"); d.press("Tab"); d.type("two");
  d.press("Tab");
  r.check("Tab on the first item of a nested list does nothing", "- one\n  - two", d.text(),
    "- one ⏎ ⇥ two ⇥");

  // --- coming back up: Shift-Tab -----------------------------------------------------------------

  d.reset();
  d.type("- one");
  d.press("Enter"); d.press("Tab"); d.type("two");
  d.press("Enter"); d.press("Tab"); d.type("three");
  d.press("Tab", { shiftKey: true });
  r.check("Shift-Tab outdents one level", "- one\n  - two\n  - three", d.text(),
    "⇧⇥ on the third level");

  d.reset();
  d.type("- one");
  d.press("Enter"); d.press("Tab"); d.type("two");
  d.press("Tab", { shiftKey: true });
  d.press("Tab", { shiftKey: true });
  r.check("Shift-Tab at the top level does nothing", "- one\n- two", d.text(),
    "⇧⇥ twice from level two");

  // --- leaving: Enter on an empty marker ---------------------------------------------------------

  // One level at a time, which is what every notes editor does and what decision 43 says for quotes.
  // Straight to a paragraph from three levels down loses two levels of structure on one keystroke.
  d.reset();
  d.type("- one");
  d.press("Enter"); d.press("Tab"); d.type("two");
  d.press("Enter"); d.press("Tab"); d.type("three");
  d.press("Enter");
  d.press("Enter");
  d.type("back");
  r.check("Enter on an empty third-level item comes back one level",
    "- one\n  - two\n    - three\n  - back", d.text(), "⏎ ⏎ back");

  d.reset();
  d.type("- one");
  d.press("Enter");
  d.press("Enter");
  d.type("para");
  r.check("Enter on an empty top-level item leaves the list", "- one\n\npara", d.text(),
    "- one ⏎ ⏎ para");

  d.reset();
  d.type("1. one");
  d.press("Enter");
  d.press("Enter");
  d.type("para");
  r.check("and the same for a numbered list", "1. one\n\npara", d.text(),
    "1. one ⏎ ⏎ para");

  d.reset();
  d.type("[] one");
  d.press("Enter");
  d.press("Enter");
  d.type("para");
  r.check("and for a task list", "- [ ] one\n\npara", d.text(), "[] one ⏎ ⏎ para");

  // --- mixed kinds ------------------------------------------------------------------------------

  // Enter has already put a marker on the new line, so nobody types `1. ` after it — they press
  // the key for the kind they want. ⇧⌘7/8/9 are the sanctioned path and are what the format bar's
  // buttons run (decision 100).
  const convert = (digit) => d.press(digit, {
    metaKey: true, shiftKey: true, code: `Digit${digit}`, keyCode: digit.charCodeAt(0),
  });

  d.reset();
  d.type("- alpha");
  d.press("Enter"); d.press("Tab"); convert("7"); d.type("one");
  d.press("Enter"); d.type("two");
  r.check("a numbered list nested under a bullet", "- alpha\n  1. one\n  2. two", d.text(),
    "- alpha ⏎⇥ ⇧⌘7 one ⏎ two");

  d.reset();
  d.type("1. alpha");
  d.press("Enter"); d.press("Tab"); convert("8"); d.type("one");
  d.press("Enter"); d.type("two");
  r.check("a bulleted list nested under a number", "1. alpha\n   - one\n   - two", d.text(),
    "1. alpha ⏎⇥ ⇧⌘8 one ⏎ two");

  d.reset();
  d.type("- alpha");
  d.press("Enter"); d.press("Tab"); convert("9"); d.type("one");
  d.press("Enter"); d.type("two");
  r.check("a task list nested under a bullet", "- alpha\n  - [ ] one\n  - [ ] two", d.text(),
    "- alpha ⏎⇥ ⇧⌘9 one ⏎ two");

  // 216: Switching an empty nested item's list kind stays nested at level 2 immediately,
  // before any text is typed, and a second switch never corrupts the parent item.
  d.reset();
  d.type("1. alpha");
  d.press("Enter"); d.press("Tab"); convert("8");
  r.check("(216) empty nested bullet under number: bytes", "1. alpha\n   - ", d.text());
  r.check("(216) empty nested bullet stays at level 2", true, i.lineEl(2).classList.contains("pane-line-li-2"), i.lineEl(2).className);
  r.check("(216) empty nested bullet draws a level-2 bullet widget", 1, i.lineEl(2).querySelectorAll(".pane-bullet-2").length);
  convert("7");
  r.check("(216) switching empty nested bullet back to number keeps parent intact", "1. alpha\n   1. ", d.text());

  d.reset();
  d.type("- alpha");
  d.press("Enter"); d.press("Tab"); convert("7");
  r.check("(216) empty nested number under bullet: bytes", "- alpha\n  1. ", d.text());
  r.check("(216) empty nested number stays at level 2", true, i.lineEl(2).classList.contains("pane-line-li-2"), i.lineEl(2).className);
  r.check("(216) empty nested number draws a number mark", 1, i.lineEl(2).querySelectorAll(".pane-list-number").length);
  convert("8");
  r.check("(216) switching empty nested number back to bullet keeps parent intact", "- alpha\n  - ", d.text());

  // 220: Pure-typing nested list type switch via ⌫: 1st ⌫ drops only the nested marker, keeping
  // the indent so typing `- ` / `1. ` / `[] ` starts the new kind at level 2; 2nd ⌫ exits to parent.
  d.reset();
  d.type("1. alpha");
  d.press("Enter"); d.press("Tab");
  const childHeight = () => i.lineEl(2).getBoundingClientRect().height;
  const nestedHeight = childHeight();
  d.press("Backspace");
  r.check("(235) marker change holds child height", nestedHeight, childHeight());
  r.check("(220) 1st ⌫ on empty nested number keeps the indent", "1. alpha\n   ", d.text());
  d.type("-");
  r.check("(235) partial replacement holds child height", nestedHeight, childHeight());
  d.type(" beta");
  r.check("(235) completed bullet keeps child height", nestedHeight, childHeight());
  r.check("(220) typing `- ` after ⌫ makes a level-2 bullet", "1. alpha\n   - beta", d.text());
  r.check("(220) …rendered at level 2 with a ring bullet", true,
    i.lineEl(2).classList.contains("pane-line-li-2") && i.lineEl(2).querySelectorAll(".pane-bullet-2").length === 1);
  d.reset();
  d.type("1. alpha");
  d.press("Enter"); d.press("Tab"); d.press("Backspace"); d.press("Backspace");
  r.check("(220) 2nd ⌫ deletes the indented line back to parent", "1. alpha", d.text());

  d.reset();
  d.type("1. alpha");
  d.press("Enter", { shiftKey: true });
  r.check("(235) soft return still has no block gap", "0px", getComputedStyle(i.lineEl(2)).paddingTop);

  // --- a marker typed into an item is text (decisions 135, 158) ----------------------------------
  //
  // `1. 1. three` is a nested list to CommonMark, which is never what anybody means by it — a
  // nested list is made with ⇥. 135 wrote a backslash to say so; since 158 Pane's parser reads a
  // second marker on an item's line as text, and the bytes are exactly what was typed.

  const typedAsText = (name, keys, want, n = 1) => {
    d.reset();
    keys();
    r.check(name, want, d.text(), show(want));
    r.check(`${name}: one marker is drawn`, 1,
      i.lineEl(n).querySelectorAll(".pane-list-marker, .pane-list-number, .pane-task").length);
  };
  typedAsText("(158) a number typed into an item is text", () => d.type("1. 1. 3 dollars"), "1. 1. 3 dollars");
  typedAsText("(158) and a number with no space after it too", () => d.type("1. 1.3 dollars"), "1. 1.3 dollars");
  typedAsText("(158) a bullet of another kind typed into an item is text", () => d.type("- * hello"), "- * hello");
  typedAsText("(158) and one of the same kind", () => d.type("- - hello"), "- - hello");
  typedAsText("(158) a number typed after `1)`", () => d.type("1) 2. three"), "1) 2. three");
  typedAsText("(158) a marker after the item's text", () => d.type("1. a 1. b"), "1. a 1. b");
  typedAsText("(158) and one after a checkbox", () => d.type("[] x - y"), "- [ ] x - y");
  typedAsText("(158) a marker typed into a nested item", () => {
    d.type("- a"); d.press("Enter"); d.press("Tab"); d.type("* b");
  }, "- a\n  - * b", 2);

  // A quote is not a list, and `> - x` is how a list inside one is written.
  d.reset();
  d.type("> - quoted");
  r.check("a bullet typed into a quote is a bullet", "> - quoted", d.text(), "> - quoted");
  r.check("…and draws one", "•", i.marker(1));

  // --- one line, one list item (decisions 155, 158) ----------------------------------------------
  //
  // A list item holds text. A block marker typed after an item's marker — a rule, a quote, a
  // heading, a fence, a checkbox after a number — is text, and the file holds exactly what was
  // typed: Pane's parser reads it that way (158), where 155 wrote a backslash. Reported from use:
  // `- --` became a rule and ate the bullet, `- >` a quote, `1. ---` a rule inside the item, and
  // spaces after `- ` an indented code block.

  const oneItem = (name, keys, want, forbidden, n = null) => {
    d.reset();
    keys();
    r.check(name, want, d.text(), show(want));
    const line = n ?? view.state.doc.lineAt(view.state.selection.main.head).number;
    r.check(`${name}: the line is still an item`, true,
      !!i.lineEl(line).querySelector(".pane-list-marker, .pane-list-number, .pane-task"), i.lineEl(line).className);
    if (!forbidden) return;
    const hit = [...doc.querySelectorAll(".cm-line")].find((el) => el.classList.contains(forbidden));
    r.check(`${name}: nothing draws as ${forbidden}`, false, !!hit, hit ? hit.className : "");
  };

  oneItem("(158) `- --` is a bullet holding dashes", () => d.type("- --"), "- --", "pane-rule");
  oneItem("(158) and `- ---` too, with the caret left on its line", () => d.type("- ---x"), "- ---x", "pane-rule");
  oneItem("(158) `---` on a continued bullet", () => { d.type("- a"); d.press("Enter"); d.type("---"); },
    "- a\n- ---", "pane-rule");
  oneItem("(158) …and it is the same list, not a second one", () => { d.type("- a"); d.press("Enter"); d.type("---"); },
    "- a\n- ---", null);
  r.check("(158) one list, not two", 1, (() => {
    let lists = 0;
    for (const v of view.state.values) if (v && v.tree && typeof v.tree.iterate === "function") {
      v.tree.iterate({ enter: (node) => { if (node.name === "BulletList") lists += 1; } });
      break;
    }
    return lists;
  })());
  oneItem("(158) `---` on a numbered item", () => { d.type("1. a"); d.press("Enter"); d.type("---"); },
    "1. a\n2. ---", "pane-rule");
  oneItem("(158) `---` on a nested item", () => { d.type("- a"); d.press("Enter"); d.press("Tab"); d.type("---"); },
    "- a\n  - ---", "pane-rule");
  oneItem("(158) `***` on a bullet", () => d.type("- ***"), "- ***", "pane-rule");
  oneItem("(158) `>` on a bullet", () => d.type("- > x"), "- > x", "pane-line-quote");
  oneItem("(158) `>` on a numbered item", () => d.type("1. > x"), "1. > x", "pane-line-quote");
  oneItem("(158) `#` on a bullet", () => d.type("- # x"), "- # x", "pane-line-h1");
  oneItem("(158) a fence on a bullet", () => d.type("- ```"), "- ```", "pane-line-code");
  oneItem("(158) `[] ` on a bullet stays text", () => d.type("- [] x"), "- [] x", null);
  oneItem("(158) `[] ` on a numbered item stays text", () => d.type("1. [] x"), "1. [] x", null);
  oneItem("(158) `[x] ` on a numbered item is text, not a box", () => d.type("1. [x] x"), "1. [x] x", "pane-task", 1);
  r.check("(158) …no box is drawn", 0, doc.querySelectorAll(".pane-task").length);
  oneItem("(158) a setext underline under an item's text", () => {
    d.type("- a"); d.press("Enter", { shiftKey: true }); d.type("---");
  }, "- a\n  ---", "pane-line-h2", 1);
  oneItem("(158) spaces after `- ` stay spaces, not code", () => d.type("-      x"), "-      x", "pane-line-code");
  oneItem("(158) nor after `1. `", () => d.type("1.      x"), "1.      x", "pane-line-code");
  // What it leaves alone.
  oneItem("(158) `[] ` on an empty line still makes a task", () => d.type("[] x"), "- [ ] x", null);
  oneItem("(158) `- [ ] ` typed by hand is a to-do: those are its bytes", () => d.type("- [ ] x"), "- [ ] x", null);
  r.check("(158) …and draws its box", 1, doc.querySelectorAll(".pane-task").length);
  oneItem("(158) bold at an item's start is inline", () => d.type("- **b** x"), "- **b** x", null);
  oneItem("(158) a link at an item's start is untouched", () => d.type("- [a](b) x"), "- [a](b) x", null);

  // --- a block marker waits for its space (158) ---------------------------------------------------
  //
  // Reported from use: `#` alone drew an empty heading 31px tall with the hash hidden, `-` a bullet,
  // `1.` a number and `>` a quote bar — before the space that says the marker is meant. Each is text
  // until the space arrives, the way `[] ` already was. Typed at the note's start and under a
  // paragraph, because those are different paths through the parser.
  const BLOCK = /pane-line-h\d|pane-line-quote|pane-line-li|pane-line-code|pane-rule/;
  for (const lone of ["#", "##", "###", "-", "*", "+", "1.", "1)", ">", ">>"]) {
    for (const [where, keys, n] of [["alone", () => {}, 1], ["under a paragraph", () => { d.type("para"); d.press("Enter"); }, 3]]) {
      d.reset(); keys(); d.type(lone);
      r.check(`(158) \`${lone}\` ${where} is text`, lone, i.visibleText(n), i.classes(n));
      r.check(`(158) \`${lone}\` ${where} draws no block`, false, BLOCK.test(i.classes(n)), i.classes(n));
      r.check(`(158) \`${lone}\` ${where} draws no marker`, 0,
        i.lineEl(n).querySelectorAll(".pane-list-marker, .pane-list-number, .pane-task").length);
    }
  }
  for (const [typed, cls] of [["# x", "pane-line-h1"], ["## x", "pane-line-h2"], ["- x", "pane-line-li"],
                              ["1. x", "pane-line-li"], ["> x", "pane-line-quote"], [">> x", "pane-line-quote"]]) {
    d.reset(); d.type(typed);
    r.check(`(158) with its space \`${typed}\` is the block`, true, i.classes(1).includes(cls), i.classes(1));
  }
  for (const typed of ["#x", "-x", ">x", "1.x"]) {
    d.reset(); d.type(typed);
    r.check(`(158) \`${typed}\` is text`, false, BLOCK.test(i.classes(1)), i.classes(1));
  }

  // --- a quote holds lists (158) -----------------------------------------------------------------------
  for (const [typed, forbidden] of [["> # x", "pane-line-h1"], ["> ---", "pane-rule"], ["> ```", "pane-line-code"]]) {
    d.reset(); d.type(typed);
    r.check(`(158) \`${typed}\` is a quote holding text`, true, i.classes(1).includes("pane-line-quote"), i.classes(1));
    r.check(`(158) …not ${forbidden}`, false, i.classes(1).includes(forbidden), i.classes(1));
  }
  d.reset(); d.type("> - x");
  r.check("(158) `> - x` is a list in a quote", "•", i.marker(1));

  // --- numbering --------------------------------------------------------------------------------

  d.reset();
  d.type("1. one");
  d.press("Enter"); d.type("two");
  d.press("Enter"); d.type("three");
  r.check("a numbered list counts up", "1. one\n2. two\n3. three", d.text(), "three items");

  d.reset();
  d.type("1. one");
  d.press("Enter"); d.press("Tab"); d.type("a");
  d.press("Enter"); d.type("b");
  d.press("Enter"); d.press("Tab", { shiftKey: true }); d.type("two");
  r.check("coming back up resumes the outer count",
    "1. one\n   1. a\n   2. b\n2. two", d.text(), "1. one ⏎⇥ a ⏎ b ⏎⇧⇥ two");

  // An author's own start number is theirs (decision 85) — but the item after it still follows on.
  d.reset();
  d.type("5. five");
  d.press("Enter"); d.type("six");
  r.check("a list that starts at five continues at six", "5. five\n6. six", d.text(),
    "5. five ⏎ six");

  // Decision 156: `2. 2.` is, for one keystroke, an empty list nested in item two. It is new, not
  // demoted, so it keeps the number typed — and a moment later `2.3` is text anyway.
  d.reset();
  d.type("1. a");
  d.press("Enter"); d.type("2.3 dollars");
  r.check("(156) a decimal typed into the second item keeps its digits", "1. a\n2. 2.3 dollars", d.text(),
    "1. a ⏎ 2.3 dollars");

  d.reset();
  d.type("1. a");
  d.press("Enter"); d.type("b");
  d.press("Enter"); d.type("5.5");
  r.check("(156) and into the third", "1. a\n2. b\n3. 5.5", d.text(), "1. a ⏎ b ⏎ 5.5");

  // --- a soft break inside an item ---------------------------------------------------------------

  d.reset();
  d.type("- alpha");
  d.press("Enter", { shiftKey: true });
  d.type("continued");
  r.check("Shift-Enter continues the item under its own text", "- alpha\n  continued", d.text(),
    "- alpha ⇧⏎ continued");

  d.reset();
  d.type("- one");
  d.press("Enter"); d.press("Tab"); d.type("two");
  d.press("Enter", { shiftKey: true });
  d.type("continued");
  r.check("a soft break inside a nested item keeps the item's indent",
    "- one\n  - two\n    continued", d.text(), "nested, ⇧⏎ continued");

  d.press("Enter");
  r.check("(237) nested continuation makes a nested sibling",
    "- one\n  - two\n    continued\n  - ", d.text());

  for (const viaMarker of [false, true]) {
    d.reset();
    d.type("1. first");
    if (viaMarker) {
      d.press("Enter"); d.press("Tab"); d.press("Backspace");
    } else {
      d.press("Enter", { shiftKey: true });
    }
    d.type("second");
    d.press("Enter");
    d.type("third");
    r.check("(237) resume numbering after " + (viaMarker ? "removing the child marker" : "soft return"),
      "1. first\n   second\n2. third", d.text());
  }

  d.reset();
  d.type("[] first");
  d.press("Enter", { shiftKey: true }); d.type("second");
  d.press("Enter", { shiftKey: true }); d.type("third");
  d.press("Enter");
  r.check("(237) two task continuations then a new task", "- [ ] first\n  second\n  third\n- [ ] ", d.text());

  d.reset();
  d.type("1. first");
  d.press("Enter"); d.type("last");
  d.at("first", 5);
  d.press("Enter", { shiftKey: true }); d.type("continued");
  d.press("Enter"); d.type("middle");
  r.check("(237) insertion after a continuation renumbers the following sibling",
    "1. first\n   continued\n2. middle\n3. last", d.text());

  // --- Backspace at the front of an item ---------------------------------------------------------

  d.reset();
  d.type("- one");
  d.press("Enter"); d.press("Tab"); d.type("two");
  d.at("two", 0);
  d.press("Backspace");
  r.check("Backspace at the start of a nested item makes it a paragraph of its parent (196)", "- one\n\n  two", d.text(),
    "caret before `two`, ⌫");

  d.reset();
  d.type("- one");
  d.press("Enter"); d.type("two");
  d.at("two", 0);
  d.press("Backspace");
  // A blank line, for `exitListToParagraph`'s reason: without it the text that has just stopped
  // being an item is a lazy continuation of the item above, which is the same bug in a new place.
  r.check("Backspace at the start of a second item makes it a paragraph of the first (196)", "- one\n\n  two",
    d.text(), "caret before `two`, ⌫");

  return { checked: r.checked, failures: r.failures };
}


// ------------------------------------------------------------------------------------------------
// B. What the reader sees
// ------------------------------------------------------------------------------------------------

/**
 * Bytes are half the claim. These load documents another markdown tool would have written and ask
 * what Pane draws: which level each line is indented to, what stands in for its marker, and whether
 * the source that should be hidden is hidden.
 *
 * The severe case is the last one. If a document whose bytes are flat renders as nested, then what
 * you see in Pane is not what the file says, and the file is what you own (decision 1).
 */
export function runListStructure(view, doc) {
  const r = recorder("list rendering");
  const d = driver(view, doc);
  const i = inspector(view, doc);

  // Live preview renders the whole document flat while the editor is unfocused (decision 53), and
  // the probe's window can never become key. Only that gate is stubbed, as `runLayout` does.
  Object.defineProperty(view, "hasFocus", { get: () => true, configurable: true });

  const away = () => view.dispatch({ selection: { anchor: view.state.doc.length } });

  const BULLETS = "- one\n  - two\n    - three\n      - four\n\npara\n";
  d.load(BULLETS);
  d.at("para");
  for (const [line, depth] of [[1, 1], [2, 2], [3, 3], [4, 4]]) {
    r.check(`a bullet at level ${depth} is indented to level ${depth}`, depth, i.renderedDepth(line));
  }
  r.check("a paragraph after a list is indented to no level", 0, i.renderedDepth(6));
  for (const [line, glyph] of [[1, "•"], [2, "◦"], [3, "▪"], [4, "▪"]]) {
    r.check(`level ${line} draws ${glyph}`, glyph, i.marker(line));
  }
  r.check("the source of a bullet is hidden", "one", i.visibleText(1).replace("•", ""));
  r.check("the indent of a nested bullet is hidden too", "three",
    i.visibleText(3).replace("▪", ""));

  const NUMBERS = "1. one\n   1. two\n      1. three\n\npara\n";
  d.load(NUMBERS);
  d.at("para");
  for (const [line, depth] of [[1, 1], [2, 2], [3, 3]]) {
    r.check(`a number at level ${depth} is indented to level ${depth}`, depth, i.renderedDepth(line));
  }
  r.check("a nested number restarts its own count", "1.", i.marker(2));
  r.check("and so does the level below it", "1.", i.marker(3));

  const TASKS = "- [ ] one\n  - [x] two\n    - [ ] three\n\npara\n";
  d.load(TASKS);
  d.at("para");
  for (const [line, depth] of [[1, 1], [2, 2], [3, 3]]) {
    r.check(`a task at level ${depth} is indented to level ${depth}`, depth, i.renderedDepth(line));
  }
  r.check("an unticked box draws unticked", "[ ]", i.marker(1));
  r.check("a ticked box draws ticked", "[x]", i.marker(2));
  r.check("a ticked item's text is struck", true,
    !!i.lineEl(2).querySelector(".pane-task-done-text"));

  const MIXED = "- one\n  1. two\n  2. three\n     - four\n\npara\n";
  d.load(MIXED);
  d.at("para");
  r.check("a numbered list inside a bulleted one is level two", 2, i.renderedDepth(2));
  r.check("and its numbers are its own", "1.", i.marker(2));
  r.check("the second one counts on", "2.", i.marker(3));
  r.check("a bullet under that is level three", 3, i.renderedDepth(4));
  r.check("and takes level three's glyph", "▪", i.marker(4));

  // A quote is a container, not a kind (decision 100), so it stacks.
  d.load("> - one\n> - two\n\npara\n");
  d.at("para");
  r.check("a list inside a quote is still a list", 1, i.renderedDepth(1));
  r.check("and the line is still a quote", true, i.classes(1).includes("pane-line-quote"));

  // --- two markers on one line, and a numbered to-do (decision 135) ------------------------------
  //
  // Both of these are documents another tool can hand us, so they are loaded rather than typed —
  // the input rule above stops Pane writing the first one, and cannot stop it arriving.

  // A line has one marker slot, so a one-line nesting draws the **outer** marker in it and leaves
  // the inner one literal. Both boxed paint on top of each other — measured, both at x=46 — and
  // boxing the inner one instead inverts them, because a box pulls into the gutter and text does
  // not: `1. 1.` came out as `1.1.` with the inner marker in front.
  const boxed = (n, sel) => i.lineEl(n).querySelectorAll(sel).length;

  d.load("1. 1. three\n\npara\n");
  d.at("para");
  r.check("a list nested on one line reads as its own characters", "1. 1. three", i.visibleText(1));
  r.check("and boxes one marker, not two", 1, boxed(1, ".pane-list-number"));

  d.load("- * three\n\npara\n");
  d.at("para");
  r.check("the bullet equivalent keeps its inner marker as text", "* three",
    i.visibleText(1).replace("•", ""));
  r.check("and boxes one bullet, not two", 1, boxed(1, ".pane-list-marker"));

  // A checkbox stands in for a bullet, which says only "an item". A number also says which item.
  //
  // **Measured, not counted.** The first draft of this asserted that both elements were present,
  // found them, and passed — while they were painting on top of each other at 24..40 and 25..39.
  // The number holds the line's one slot and the box stands in the flow after it.
  const rect = (n, sel) => {
    const el = i.lineEl(n).querySelector(sel);
    if (!el) return null;
    const b = el.getBoundingClientRect();
    return { left: Math.round(b.left), right: Math.round(b.right) };
  };

  // Since 158 a to-do is a bullet's: `1. [ ]` is a numbered item whose text starts with brackets.
  d.load("1. [ ] one\n2. [x] two\n\npara\n");
  d.at("para");
  r.check("(158) a numbered line with brackets keeps its number", "1.",
    i.lineEl(1).querySelector(".pane-list-number")?.textContent.trim());
  r.check("(158) …and draws no box", 0, doc.querySelectorAll(".pane-task").length);
  r.check("(158) …its brackets are text", "[ ] one", i.visibleText(1).replace(/^1\.\s*/, ""));

  // The bullet's to-do: the box *is* the item's marker, so it keeps the slot.
  d.load("- [ ] one\n- two\n\npara\n");
  d.at("para");
  r.check("a bulleted to-do draws no bullet beside its box", 0,
    i.lineEl(1).querySelectorAll(".pane-list-marker").length);
  r.check("and its box is in the marker slot", true,
    Math.abs(rect(1, ".pane-task").left - rect(2, ".pane-list-marker").left) < 12);

  // --- the caret's line looks like every other (151) ---------------------------------------------

  d.load(BULLETS);
  d.at("three", 1);
  r.check("the caret's own marker stays rendered (151)", "▪", i.marker(3));
  r.check("and the line above keeps its glyph", "◦", i.marker(2));
  r.check("the caret's line shows no marker and no indent as text", "three", i.visibleText(3));

  // --- what a flat document must not look like -----------------------------------------------------
  //
  // `  2. bravo` under `1. alpha` is indented two spaces where the parent's content starts at three,
  // so every markdown tool reads the two lines as siblings of one list. If Pane draws the second one
  // indented, the pane and the file disagree — which is the one failure decision 1 cannot absorb.
  d.load("1. alpha\n  2. bravo\n\npara\n");
  d.at("para");
  r.check("two spaces under `1. ` is not a nested list", 1, i.renderedDepth(2));

  // The bullet equivalent, which *is* a real nesting, as the control for the case above.
  d.load("- alpha\n  - bravo\n\npara\n");
  d.at("para");
  r.check("two spaces under `- ` is a nested list", 2, i.renderedDepth(2));

  // Which class a nested line ends up obeying is decided by stylesheet order, not by nesting. It
  // comes out right today; it is one reordered block away from not.
  d.load("- one\n  - two\n    - three\n\npara\n");
  d.at("para");
  r.check("a nested line carries only its own depth class", "3", i.depthClasses(3).join(","));

  // A line typed straight after a list item or a quote with no blank line between them is a **lazy
  // continuation** of that block, not a new paragraph. Every markdown tool reads it that way, so
  // Pane has to draw it that way — and the fact that it does is what makes leaving a block without
  // a blank line a correctness problem rather than a formatting preference.
  d.load("- one\npara\n");
  d.at("one", 1);
  r.check("a line after a list item renders as part of the item", 1, i.renderedDepth(2));

  d.load("> quoted\nout\n");
  d.at("quoted", 2);
  r.check("a line after a quote renders as part of the quote", true,
    i.classes(2).includes("pane-line-quote"));

  return { checked: r.checked, failures: r.failures };
}

// ------------------------------------------------------------------------------------------------
// C. Where the indent actually lands
// ------------------------------------------------------------------------------------------------

/**
 * Indentation is a pixel claim, and this is the only place it gets checked as one.
 *
 * Everything here is asserted as a **relation** rather than as a literal — the step between two
 * levels, the gap between a marker and its text, one kind against another at the same level.
 * Decision 82: a number derived from another number is derived, not written down, or the next text
 * size invalidates the whole file.
 */
export function runListGeometry(view, doc) {
  const r = recorder("list geometry");
  const d = driver(view, doc);
  const i = inspector(view, doc);
  Object.defineProperty(view, "hasFocus", { get: () => true, configurable: true });

  d.load("- one\n  - two\n    - three\n      - four\npara\n");
  d.at("para");

  const markers = [1, 2, 3, 4].map((n) => i.leftEdge(n));
  const texts = [1, 2, 3, 4].map((n) => i.textEdge(n));

  const step = markers[1] - markers[0];
  for (let level = 2; level <= 4; level++) {
    r.check(`level ${level} steps in by the same amount level 2 did`,
      step, markers[level - 1] - markers[level - 2]);
  }
  r.check("the step is the 22px the design draws and the reference measures", 22, step);

  // The marker box plus the gap after it — decision 122. It was the box alone, because the box
  // abutted the text and the only space any marker had was whatever its own glyph left inside the
  // box: 9.2px after a bullet and 1.4px after a number, both measured, neither intended.
  for (let level = 1; level <= 4; level++) {
    r.check(`level ${level}'s text sits one marker box and gap right of its marker`,
      21.5, texts[level - 1] - markers[level - 1]);
  }

  // Decision 154: a line is indented to the level of the marker it draws. A second marker on the
  // same line is not indentation — the outer one keeps the single marker slot (135) and the inner
  // stays literal text — so the line must not take the inner item's depth. Reported as the line
  // "shifting right a little bit" when a `*` follows `1. `, which is what a half-deleted `**`
  // leaves behind: the number moved with it, and nothing on screen said why.
  //
  // Measured against the same line without the second marker, so the case is about *movement*
  // rather than about a pixel constant.
  d.load("1. a\n\npara\n"); d.at("para");
  const plainItem = { marker: i.leftEdge(1), depth: i.renderedDepth(1) };
  for (const text of ["1. *", "1. -", "1. * b", "1. 1. three", "- *", "- -"]) {
    d.load(`${text}\n\npara\n`); d.at("para");
    r.check(`\`${text}\`: the line does not move`, plainItem.marker, i.leftEdge(1), text);
    r.check(`\`${text}\`: …and is one level deep, not two`, plainItem.depth, i.renderedDepth(1), `${text}: ${i.depthClasses(1)}`);
  }
  // …while a marker that *does* own its line still indents, which is the case this must not break.
  d.load("- a\n  - b\n\npara\n"); d.at("para");
  r.check("a real nested item still steps in by one level", 2, i.renderedDepth(2));
  r.check("…by the same 22px", 22, i.leftEdge(2) - i.leftEdge(1));

  // A list line's marker is where a paragraph's text is, plus the level's indent. The first level is
  // the one the typography pass found pushed 12pt too far right, so it is worth its own case.
  // Measured from the text column's own origin, which is the only origin these numbers are about.
  d.load("- one\n\npara\n");
  d.at("para");
  const origin = i.contentOrigin();
  
  // (250) Everything on a line starts at one edge, the one plain text starts at. A marker is drawn
  // where it was typed, so nothing moves sideways when the space makes it one. It was centred in a
  // 16px box that began 5px left of the text (122), and `1.` jumped left as the list appeared.
  d.load("para\n");
  const edge = i.wordEdge(1, "para");
  const at = (text, n = 1) => { d.load(text + "\n\npara\n"); d.at("para"); return i.markerInk(n); };
  r.check("(250) a first-level marker box starts where text does", edge, i.leftEdge((d.load("- one\n\npara\n"), d.at("para"), 1)));
  r.check("(250) so does a checkbox", edge, at("- [ ] one").left);
  const rootSize = doc.documentElement.style.getPropertyValue("--text-size");
  for (const size of [15, 32]) {
    doc.documentElement.style.setProperty("--text-size", `${size}px`);
    for (const [where, lead] of [["", []], ["nested ", ["- one", "Enter", "Tab"]], ["quoted ", ["> "]]]) {
      for (const marker of ["1.", "1)", "10.", "-"]) {
        d.reset();
        for (const step of lead) ["Enter", "Tab"].includes(step) ? d.press(step) : d.type(step);
        const n = view.state.doc.lineAt(view.state.selection.main.head).number;
        if (where === "nested ") d.press("Backspace"); // the marker ⏎ wrote, so ours is typed
        const row = view.state.doc.lineAt(view.state.selection.main.head);
        if (where === "nested ") view.dispatch({ changes: { from: row.from, to: row.to, insert: "  " }, selection: { anchor: row.from + 2 } });
        d.type(marker);
        const typed = (() => {
          const range = doc.createRange();
          const walker = doc.createTreeWalker(i.lineEl(n), NodeFilter.SHOW_TEXT);
          let node;
          while ((node = walker.nextNode())) {
            const k = node.textContent.indexOf(marker);
            if (k < 0) continue;
            range.setStart(node, k); range.setEnd(node, k + marker.length);
            return range.getBoundingClientRect();
          }
          return null;
        })();
        d.type(" ");
        const drawn = i.markerInk(n);
        if (where === "nested ") continue; // its indentation is hidden as it becomes a list; see the box below
        const was = !typed ? null : marker === "-" ? typed.left + typed.width / 2 : typed.left;
        const is = !drawn ? null : marker === "-" ? drawn.centre : drawn.left;
        r.check(`(250) ${where}\`${marker}\` does not move as its space is typed, at ${size}px`, "within 0.6px",
          was !== null && is !== null && Math.abs(was - is) <= 0.6 ? "within 0.6px" : `${was} then ${is}`);
      }
    }
  }
  if (rootSize) doc.documentElement.style.setProperty("--text-size", rootSize);
  else doc.documentElement.style.removeProperty("--text-size");

  // The drawn parts have no element to measure, so these read the style that places them.
  const box = (n) => i.lineEl(n).getBoundingClientRect();
  d.load("para\n\n> quote\n\n```\ncode\n```\n\n---\n\n> - item\n\nend\n"); d.at("end");
  const inset = edge - box(1).left;
  r.check("(250) a quote's bar stands on that edge", `${inset}px`,
    getComputedStyle(i.lineEl(3)).backgroundPositionX);
  const fill = getComputedStyle(i.lineEl(6), "::after");
  r.check("(250) so does the code fill", `${inset}px`, fill.left);
  r.check("(250) …and it is painted", true, fill.content !== "none" && fill.backgroundColor !== "rgba(0, 0, 0, 0)", fill.backgroundColor);
  r.check("(250) the code block's corners are round at its ends only", "6px|0px|6px",
    [getComputedStyle(i.lineEl(5), "::after").borderTopLeftRadius, fill.borderTopLeftRadius, getComputedStyle(i.lineEl(7), "::after").borderBottomLeftRadius].join("|"));
  r.check("(250) a quoted list's marker starts where quoted text does", i.wordEdge(3, "quote"), i.leftEdge(11));

  // A marker never wraps inside its own box — decision 122, and reported on sight the moment the
  // box became a fixed width. An `inline-block` with a fixed width is a block container, so a
  // marker wider than the box breaks onto a second line *inside* it and the item is drawn two
  // lines tall with its number stranded above its text. Every geometry case above stayed green,
  // because they all measure horizontal positions and this fault is vertical.
  //
  // Both the widths that can exceed the box: a revealed `2. ` (real text, and wider than the
  // rendered `2.` it replaces) and a two-digit marker.
  const oneLineTall = (doc_, line, where) => {
    d.load(doc_);
    d.at(where);
    return i.height(line);
  };
  const prose = oneLineTall("para\n", 1, "para");
  r.check("a numbered item with the caret on it is one line tall",
    prose, oneLineTall("1. one\n", 1, "one"));
  r.check("a two-digit numbered item is one line tall",
    prose, oneLineTall("10. ten\n", 1, "ten"));
  r.check("a two-digit numbered item is one line tall with the caret away",
    prose, oneLineTall("10. ten\npara\n", 1, "para"));
  // The reported reproduction exactly: a second item, caret in it, marker revealed. `2. ` is a
  // hair over the box where `1. ` is a hair under, which is why one digit was not enough to see it.
  //
  // Compared against *itself* with the caret away, not against prose: a second list item carries
  // decision 55's 8px block gap and is legitimately taller than a paragraph. What must not change
  // is the item's height when its marker is revealed.
  r.check("revealing the second item's marker does not change its height",
    oneLineTall("1. one\n2. two\npara\n", 2, "para"),
    oneLineTall("1. one\n2. two\npara\n", 2, "two"));

  // Revealing a marker never moves the item's words — decision 122, and a task was the one kind
  // that did. A bullet's and a number's source is drawn inside the box the widget was occupying,
  // so the advance is unchanged; a task's `[ ] ` was literal text *after* that box, so putting the
  // caret on a to-do pushed every word of it right by the width of the brackets.
  const wordsOf = (doc_, where) => {
    d.load(doc_);
    d.at(where);
    return i.wordEdge(1, "task");
  };
  for (const [name, src] of [["an unticked", "- [ ] task one"], ["a ticked", "- [x] task one"]]) {
    r.check(`revealing ${name} task's marker does not move its words`,
      wordsOf(src + "\npara\n", "para"), wordsOf(src + "\npara\n", "task"));
  }

  // A marker sits at the middle of its line, not at the bottom of it — decision 122.
  //
  // The bullet is a drawn shape inside the marker span, so it is centred by the span rather than
  // by the line, and the first version of that centring left both dots sitting a half-line low.
  // Nothing here saw it: every other geometry case in this file asks where something is from the
  // left. Two pixels of tolerance, because a glyph's optical middle and its box's middle are not
  // the same thing and the number is set in the body font.
  for (const [name, src] of [["a bullet", "- one"], ["a number", "1. one"], ["a checkbox", "- [ ] one"]]) {
    d.load(src + "\npara\n");
    d.at("para");
    const ink = i.markerInk(1);
    r.check(`${name} sits at the vertical middle of its line`, true,
      Math.abs(ink.middle - i.textMiddle(1)) <= 2,
      `marker ${ink.middle} against text ${i.textMiddle(1)}`);
  }

  // The rendered marker box must never declare a fixed `width` — decision 122, and this is a guard
  // on a rule rather than on behaviour because the fault is not reachable from here: given a fixed
  // width the space in the box lands in its slack, WebKit refuses to place a caret after it, and the
  // next character typed goes in front of it, turning `- ` + `a` into `-a`. Found by typing into the
  // built app. The raw marker box this first guarded is gone with decision 151, so the guard moves
  // to the rendered one, which now holds the caret's line too.
  const numberRule = [...doc.styleSheets]
    .flatMap((sheet) => { try { return [...sheet.cssRules]; } catch { return []; } })
    .find((rule) => (rule.selectorText ?? "").replace(/\s+/g, " ") === ".pane-list-marker, .pane-list-number");
  r.check("the rendered marker box is declared", true, !!numberRule);
  r.check("the rendered marker box sets no fixed width",
    "", numberRule ? numberRule.style.getPropertyValue("width") : "?");
  r.check("the rendered marker box sets a min-width instead",
    true, !!numberRule && numberRule.style.getPropertyValue("min-width") !== "");

  // Every kind puts its text in the same place, or a list that mixes kinds looks ragged.
  const textEdgeOf = (text) => {
    d.load(text + "\npara\n");
    d.at("para");
    return i.textEdge(1);
  };
  const bullet = textEdgeOf("- one\n");
  r.check("a number's text starts where a bullet's does", bullet, textEdgeOf("1. one\n"));
  r.check("a task's text starts where a bullet's does", bullet, textEdgeOf("- [ ] one\n"));

  // And the same at depth, where the three kinds carry different marker widths.
  const nestedTextEdge = (second) => {
    d.load("- one\n" + second + "\npara\n");
    d.at("para");
    return i.textEdge(2);
  };
  const nestedBullet = nestedTextEdge("  - two\n");
  r.check("a nested number's text starts where a nested bullet's does",
    nestedBullet, nestedTextEdge("  1. two\n"));
  r.check("a nested task's text starts where a nested bullet's does",
    nestedBullet, nestedTextEdge("  - [ ] two\n"));

  // A revealed marker must not move the line. This is `runLayout`'s case, taken down a level, where
  // `min-width: 16px` on the raw mark meets a marker that is wider than 16.
  d.load("1. one\n   10. ten\n\npara\n");
  d.at("para");
  const before = i.textEdge(2);
  d.at("ten", 1);
  r.check("revealing a wide marker does not move the text", before, i.textEdge(2));

  // A soft-wrapped item lines up under its own text rather than back under its marker.
  const LONG = "- " + "word ".repeat(60) + "\n\npara\n";
  d.load(LONG);
  d.at("para");
  const el = i.lineEl(1);
  const rects = [...el.getClientRects()];
  r.check("a long item wraps onto more than one visual line", true,
    Math.round(el.getBoundingClientRect().height) > 25);
  {
    const range = doc.createRange();
    range.selectNodeContents(el);
    const lines = [...range.getClientRects()].filter((rect) => rect.width > 1);
    const first = lines[0];
    const second = lines.find((rect) => Math.round(rect.top) > Math.round(first.top) + 4);
    r.check("and its second line hangs under its text, not under its marker",
      Math.round(i.textEdge(1)), second ? Math.round(second.left) : null);
  }

  // A continuation line made with ⇧⏎ belongs to the item and sits under its text.
  d.load("- one\n  continued\n\npara\n");
  d.at("para");
  r.check("a ⇧⏎ continuation sits under the item's text", i.textEdge(1), i.leftEdge(2));

  // Decision 144, from the report: "the caret keeps flashing at a position not aligned with the
  // third list item". The case above loaded a continuation that already had text; nothing had ever
  // looked at the caret in the moment between ⇧⏎ and the first character, which is the moment a
  // person sees. Measured on the debug build through the accessibility API, 2026-09-17: caret at
  // 580 against text at 627, then 626 once `x` was typed — 47px left, and a jump.
  const caretX = () => round(view.coordsAtPos(view.state.selection.main.head).left);
  const softBreaks = [
    ["a top-level bullet", () => d.type("- one"), 1],
    ["a numbered item", () => d.type("1. one"), 1],
    ["a third-level bullet", () => {
      d.type("- one"); d.press("Enter"); d.press("Tab"); d.type("two");
      d.press("Enter"); d.press("Tab"); d.type("three");
    }, 3],
  ];
  for (const [name, setup, line] of softBreaks) {
    d.reset(); setup();
    const text = i.textEdge(line);
    d.press("Enter", { shiftKey: true });
    const waiting = caretX();
    r.check(`⇧⏎ in ${name}: the caret waits under the item's text`, text, waiting, "⇧⏎");
    d.type("x");
    r.check(`⇧⏎ in ${name}: the first character lands where the caret was`, waiting, i.wordEdge(line + 1, "x"), "⇧⏎ x");
    d.press("Enter", { shiftKey: true });
    r.check(`⇧⏎ in ${name}: a second ⇧⏎ waits there too`, text, caretX(), "⇧⏎ x ⇧⏎");
  }

  // Decision 145, the same report's second half: type `1. ` and stop. The caret waited at the end of
  // the marker's space, inside the marker box, one gap short of where the first character landed —
  // measured 39.3 against 47.5 for `1. `, 37.4 for `- `. The checkbox was already right.
  const markerOnly = [
    ["`1. `", () => d.type("1. "), 1],
    ["`- `", () => d.type("- "), 1],
    // Typed as `[] `: after a marker it is text (155).
    ["`- [ ] `", () => d.type("[] "), 1],
    ["`2. ` made by ⏎", () => { d.type("1. one"); d.press("Enter"); }, 2],
    ["`1. ` under a paragraph", () => { d.type("para"); d.press("Enter"); d.type("1. "); }, 3],
    ["a nested `- ` made by ⏎ ⇥", () => { d.type("- one"); d.press("Enter"); d.press("Tab"); }, 2],
  ];
  for (const [name, setup, line] of markerOnly) {
    d.reset(); setup();
    const waiting = caretX();
    d.type("x");
    r.check(`${name} alone: the caret waits where the first character lands`, waiting, i.wordEdge(line, "x"), `${name} x`);
  }

  return { checked: r.checked, failures: r.failures };
}


// ------------------------------------------------------------------------------------------------
// D. Line breaks, everywhere a break can be pressed
// ------------------------------------------------------------------------------------------------

/**
 * Decision 63: ⏎ starts a new paragraph and ⇧⏎ stays in the one you are in — and the two wrote the
 * same single newline for four releases without anyone noticing, which took decision 55's whole
 * rhythm with it. `runBackspace` covers the pair around a paragraph. This covers the pair around
 * everything else: headings, quotes, fences, and the ends of a document.
 */
/**
 * Decisions 147, 148 and 149 — one report with four parts, all about a block that did not look
 * like the text around it: a heading 3–4px right of the paragraph under it, ⇧⌘S on an empty line
 * drawing a code block, `\`\`\`a` typed on a closing fence drawn across the block's edge, and ⇧⏎
 * out of a fence landing on a squashed caret.
 */
export function runBlockEdges(view, doc) {
  const r = recorder("block edges");
  const d = driver(view, doc);
  const i = inspector(view, doc);
  Object.defineProperty(view, "hasFocus", { get: () => true, configurable: true });
  const key = (k, mods) => d.content.dispatchEvent(new KeyboardEvent("keydown", {
    key: k, code: "Key" + k.toUpperCase(), keyCode: k.toUpperCase().charCodeAt(0), bubbles: true, cancelable: true, ...mods,
  }));
  const head = () => view.state.selection.main.head;

  // 149: a heading's first letter sits where a paragraph's does.
  d.load("# title\n\n## title\n\n### title\n\ntext\n\nPARA\n"); d.at("PARA");
  for (const [n, level] of [[1, 1], [3, 2], [5, 3]]) {
    r.check(`an h${level} starts where the paragraph does (149)`, i.wordEdge(7, "text"), i.wordEdge(n, "title"));
  }

  // 166: a heading has twice the block gap above it, and none as the note's first line. Measured as
  // line heights, since the space is padding: after a blank line it adds one gap to the line (the
  // blank line is the other), after text it adds both.
  d.load("## title\n\npara\n\n## title\npara\n## title\n\nPARA\n"); d.at("PARA");
  const afterBlank = i.height(5) - i.height(1);
  const afterText = i.height(7) - i.height(1);
  r.check("a heading after a blank line gets one more gap than a first-line one (166)", true, afterBlank > 0, `+${afterBlank}px`);
  r.check("…and one straight after text gets two", afterBlank * 2, afterText);

  // (251) Items stand close, and what follows a list, quote or code block stands clear of it.
  const plain = (d.load("one\n\nPARA\n"), d.at("PARA"), i.height(1));
  const top = (n) => round(i.lineEl(n).getBoundingClientRect().top);
  d.load("- a\n- b\n\npara\n\npara\n\nPARA\n"); d.at("PARA");
  r.check("(275) the next item stands a quarter line below the last", 27.5, round(i.lineEl(2).getBoundingClientRect().height));
  r.check("(275) a blank line below a list is half a line", 11, i.height(3));
  r.check("(275) and so is one between paragraphs", 11, i.height(5));
  d.load("- a\n\n## h\n\nPARA\n"); d.at("PARA");
  r.check("(275) and one above a heading", 11, i.height(2));
  d.load("- a\n> q\npara\n\nPARA\n"); d.at("PARA");
  r.check("(275) a quote straight under a list stands half a line below it", plain + 11, i.height(2));

  // (275) A line above a heading, a quarter below one, half below the note's title, and half inside a quote.
  const between = (n, m) => round(i.lineEl(m).getBoundingClientRect().top + parseFloat(getComputedStyle(i.lineEl(m)).paddingTop) - i.lineEl(n).getBoundingClientRect().bottom);
  for (const [name, doc, n, m, want] of [
    ["above a heading", "para\n\n## h\n\nx\n", 1, 3, 22], ["above one with no blank line", "para\n## h\n\nx\n", 1, 2, 22],
    ["below an h2", "## h\n\nx\n", 1, 3, 5.5], ["below an h2 with no blank line", "## h\nx\n", 1, 2, 5.5],
    ["below an h3", "### h\n\nx\n", 1, 3, 5.5], ["below an h1", "# h\n\nx\n", 1, 3, 11],
    ["between two headings", "## h\n\n### i\n\nx\n", 1, 3, 22], ["between a list and a heading", "- a\n\n## h\n\nx\n", 1, 3, 22],
    ["between two paragraphs of a quote", "> a\n>\n> b\n\nx\n", 1, 3, 11], ["…of a quote in a quote", "> > a\n> >\n> > b\n\nx\n", 1, 3, 11],
    ["below a quote", "> a\n\nx\n", 1, 3, 11], ["below a code block", "```\na\n```\n\nx\n", 3, 5, 11],
  ]) {
    d.load(doc + "\nPARA\n"); d.at("PARA");
    r.check(`(275) ${name}: ${want / 22} of a line`, want, between(n, m));
  }
  d.load("> a\n>\n> b\n\nPARA\n"); d.at("PARA");
  r.check("(275) a quote's bar runs on past its blank line", "0px 100%", `${getComputedStyle(i.lineEl(2)).backgroundPositionY} ${getComputedStyle(i.lineEl(2)).backgroundSize.split(" ")[1]}`);

  // (274) One line of text is 22 px, and every size is set against it.
  const set = (n) => { const s = getComputedStyle(i.lineEl(n)); return [s.fontSize, s.lineHeight, s.fontWeight].map(parseFloat).join(" "); };
  d.load("# a\n\n## b\n\n### c\n\n#### d\n\ntext `code`\n\n> quote\n\n```\ncode\n```\n\nPARA\n"); d.at("PARA");
  const serif = (n) => /serif/.test(getComputedStyle(i.lineEl(n)).fontFamily.replace(/sans-serif/g, ""));
  for (const [name, n, want, isSerif] of [["body", 9, "15 22 400", false], ["h1", 1, "27 33 600", true], ["h2", 3, "21 22 600", true], ["h3", 5, "15 22 600", false],
    ["h4", 7, "15 22 600", false], ["a quote", 11, "17 22 400", true], ["code", 14, "13 19.25 400", false]]) {
    r.check(`(274) ${name}`, want, set(n));
    r.check(`(274) ${name} is ${isSerif ? "" : "not "}serif`, isSerif, serif(n));
  }
  r.check("(274) inline code does not make its line taller", 22, i.height(9));
  r.check("(274) a quote is in the text colour", getComputedStyle(i.lineEl(9)).color, getComputedStyle(i.lineEl(11)).color);

  // A list is typed: nothing moves up or down as the space makes the marker one.
  for (const [where, lead] of [["after a break", "para\n\n"], ["after a break below a list", "- a\n\n"], ["below a code block", "```\nx\n```\n\n"]]) {
    for (const marker of ["1.", "10.", "-"]) {
      d.load(lead);
      view.dispatch({ selection: { anchor: lead.length } });
      d.type(marker);
      const n = view.state.doc.lines;
      const was = top(n);
      d.type(" ");
      r.check(`(251) \`${marker}\` ${where} keeps its place as its space is typed`, was, top(n));
    }
  }

  // The bar and the fill begin below the gap, and the bar runs on between a quote's own items.
  const bar = (n) => getComputedStyle(i.lineEl(n)).backgroundPositionY;
  d.load("para\n> - a\n> - b\n\npara\n```\ncode\n```\n\nPARA\n"); d.at("PARA");
  r.check("(251) a quote's bar starts below its gap", "11px", bar(2));
  r.check("(251) …and has no break between two quoted items", "0px", bar(3));
  r.check("(251) a code block's fill starts below its gap", "11px", getComputedStyle(i.lineEl(6), "::after").top);

  // 147: an unclosed block's last line is code, not a collapsed fence.
  d.load("```\ncode\n```a\n\nPARA\n"); d.at("PARA");
  r.check("a closing fence somebody typed on is a code line at code height (147)", i.height(2), i.height(3));
  r.check("…and carries no fence class", false, i.classes(3).includes("pane-line-fence"));
  d.at("```a", 4); d.press("Enter", { shiftKey: true }); d.type("out");
  r.check("⇧⏎ from it closes the block and lands outside it (147)", "```\ncode\n```a\n```\n\nout\n\nPARA\n", d.text(), "```a ⇧⏎ out");

  // 147: ⇧⏎ out of a closed fence lands on a line at full height, not the collapsed blank one.
  d.load("```\ncode\n```\n\nafter\n"); d.at("code", 4);
  d.press("Enter", { shiftKey: true });
  const landed = view.state.doc.lineAt(head()).number;
  r.check("⇧⏎ out of a fence lands on a line at full height (147)", true, i.height(landed) >= 20, `height ${i.height(landed)}`);
  d.type("x");
  r.check("…and what is typed there is its own paragraph", "```\ncode\n```\n\nx\n\nafter\n", d.text(), "⇧⏎ x");

  // 148: an inline toggle at a line start inserts nothing until the first character.
  const pending = [
    ["⇧⌘S", () => key("s", { metaKey: true, shiftKey: true }), "~~a~~"],
    ["⌘B", () => key("b", { metaKey: true }), "**a**"],
    ["⌘I", () => key("i", { metaKey: true }), "*a*"],
    ["⇧⌘M", () => key("m", { metaKey: true, shiftKey: true }), "==a=="],
    ["⌘E", () => key("e", { metaKey: true }), "`a`"],
    ["⌘U", () => key("u", { metaKey: true }), "<u>a</u>"],
  ];
  const pendingDrawn = () => [...i.lineEl(3).querySelectorAll(".pane-pending-mark")].map((el) => el.textContent).join("");
  for (const [name, press, want] of pending) {
    d.reset(); d.type("x"); d.press("Enter"); press();
    r.check(`${name} on an empty line writes nothing (148)`, "x\n\n", d.text(), name);
    // …but it is not invisible: the pair is drawn either side of the caret, in the buffer nowhere.
    const open = want.slice(0, want.indexOf("a"));
    r.check(`…and the waiting pair is drawn beside the caret`, want.replace("a", ""), pendingDrawn(), name);
    r.check(`…drawn, not written`, "x\n\n", d.text(), `${name} (${open})`);
    r.check(`…and the line is not a block`, false, /pane-line-code|pane-rule|pane-line-h/.test(i.classes(3)), `${name}: ${i.classes(3)}`);
    d.type("a");
    r.check(`…the first character arrives wrapped`, `x\n\n${want}`, d.text(), `${name} a`);
    r.check(`…with the caret before the closing marker`, 3 + want.length - (want.length - 1 - want.indexOf("a")), head(), `${name} a`);
  }
  // …and after a block marker, which is a line start too (148, amended). `1. ****` is a thematic
  // break *inside* the item — the same fault one marker over, and the one that was reported.
  // A task is typed as `[] `: after a marker it is text (155).
  for (const marker of ["1. ", "- ", "> ", "- [ ] "]) {
    d.reset(); d.type("x"); d.press("Enter"); d.type(marker === "- [ ] " ? "[] " : marker); key("b", { metaKey: true });
    r.check(`⌘B after \`${marker}\` writes nothing (148)`, `x\n\n${marker}`, d.text(), `${marker}⌘B`);
    r.check(`…and the line is still the item, not a rule`, false, i.classes(3).includes("pane-rule"), `${marker}: ${i.classes(3)}`);
    d.type("a");
    r.check(`…the first character arrives wrapped`, `x\n\n${marker}**a**`, d.text(), `${marker}⌘B a`);
  }

  // What this asks is that nothing was *written* — which column ↑ lands in is CodeMirror's, and
  // the drawn markers shift the caret's pixel x, so the offset differs with the font.
  d.reset(); d.type("x"); d.press("Enter"); key("s", { metaKey: true, shiftKey: true }); d.press("ArrowUp"); d.type("y");
  r.check("a caret move forgets the waiting pair", false, d.text().includes("~~"), "⇧⌘S ↑ y");
  r.check("…and the character typed is all that went in", 4, d.text().length, "⇧⌘S ↑ y");
  d.reset(); d.type("ab"); key("b", { metaKey: true });
  r.check("mid-line the empty pair still goes in at once", "ab****", d.text(), "ab ⌘B");
  r.check("…caret between the markers", 4, head(), "ab ⌘B");

  // 152: a rule is finished the moment it is typed. The caret cannot stay on it — a 1px line is no
  // place (151) — so it steps to the first place under it, and the line keeps a block gap either side.
  d.reset(); d.type("text"); d.press("Enter"); d.type("---");
  r.check("typing --- makes a rule (152)", "text\n\n---\n", d.text(), "text ⏎ ---");
  r.check("…and the caret is under it, not on it", 4, view.state.doc.lineAt(head()).number, "text ⏎ ---");
  d.type("after");
  r.check("…so the next thing typed lands under the rule", "text\n\n---\nafter", d.text(), "text ⏎ --- after");

  // Nothing below to land on: the rule takes the last line, so the caret gets one of its own.
  d.load("a\n\n"); view.dispatch({ selection: { anchor: view.state.doc.length } });
  d.type("---");
  r.check("a rule at the end of the note gets a line under it (152)", "a\n\n---\n", d.text(), "--- at the end");
  r.check("…and the caret is on it", view.state.doc.lines, view.state.doc.lineAt(head()).number, "--- at the end");

  // 219: No Setext headings — `---` directly under text is a horizontal rule (not H2), and `===`
  // stays plain text.
  d.reset(); d.type("Title"); d.press("Enter", { shiftKey: true }); d.type("---");
  r.check("(219) `---` under a line is a horizontal rule, not a Setext heading", "Title\n---\n", d.text(), "Title ⇧⏎ ---");
  r.check("(219) …line 1 stays a plain paragraph (not H2)", false, i.classes(1).includes("pane-line-h2"), i.classes(1));
  r.check("(219) …line 2 draws as a rule", true, i.classes(2).includes("pane-rule"), i.classes(2));
  r.check("(219) …and the caret steps below the rule", 3, view.state.doc.lineAt(head()).number, "Title ⇧⏎ ---");
  d.reset(); d.type("Title"); d.press("Enter", { shiftKey: true }); d.type("===");
  r.check("(219) `===` under a line stays plain text (not H1)", false, i.classes(1).includes("pane-line-h1"), i.classes(1));

  // 159: a note's first line is never a rule. It separates nothing, `---` there is how front matter
  // is typed, and the caret had nowhere to go — it sat on the 0px line, drawn under it, and ⌫ took one
  // dash and turned the rule back into text.
  for (const rule of ["---", "***", "___"]) {
    d.reset(); d.type(rule);
    r.check(`(159) \`${rule}\` as the note's first line is text`, false, i.classes(1).includes("pane-rule"), i.classes(1));
    r.check(`(159) …and reads as typed`, rule, i.visibleText(1));
  }
  d.load("a\n"); view.dispatch({ selection: { anchor: 0 } });
  d.type("---\n");
  r.check("(159) a rule pushed onto the first line by a later edit is text too", false, i.classes(1).includes("pane-rule"), i.classes(1));

  // 160: the backtick that makes a fence completes the block — a closing fence and one empty code
  // line, the caret on it — so a new block is never an 8px strip holding the caret.
  const fenceCaret = () => view.state.doc.lineAt(head()).number;
  d.reset(); d.type("a"); d.press("Enter"); d.type("```");
  r.check("(160) ``` completes a code block", "a\n\n```\n\n```", d.text(), "a ⏎ ```");
  r.check("(160) …with the caret on its code line", 4, fenceCaret());
  r.check("(160) …which is a full line tall", true, view.state.doc.lines >= 4 && i.height(4) >= 16,
    view.state.doc.lines >= 4 ? `${i.height(4)}px` : "no line 4");
  d.type("x");
  r.check("(160) …and what is typed lands in the code", "a\n\n```\nx\n```", d.text(), "a ⏎ ``` x");
  d.reset(); d.type("```");
  r.check("(160) the same at the note's start", "```\n\n```", d.text(), "```");
  r.check("(160) …caret on line two", 2, fenceCaret());
  d.reset(); d.type("~~~");
  r.check("(160) a tilde fence completes with a tilde fence", "~~~\n\n~~~", d.text(), "~~~");
  // Closing an open block is not opening one.
  d.load("```\ncode\n"); view.dispatch({ selection: { anchor: view.state.doc.length } });
  d.type("```");
  // Only that it opens nothing: the backtick pairing already makes a hand-typed closer four long,
  // which closes the block just the same.
  r.check("(160) ``` that closes an open block opens no new one", 3, view.state.doc.lines, show(d.text()));
  // A list item holds text (158), so there is no block to complete.
  d.reset(); d.type("- ```");
  r.check("(160) ``` in a list item is text", "- ```", d.text(), "- ```");
  // ⌫ on the new empty code line takes the whole block (151).
  d.reset(); d.type("a"); d.press("Enter"); d.type("```"); d.press("Backspace");
  r.check("(160) ⌫ on the empty code line takes the block", false, d.text().includes("```"), show(d.text()));

  // 161, as reported: a block, ⇧⏎ out of it, then ⌫. The caret goes back to the end of the code,
  // never onto the closing fence, and the fence is untouched however many times ⌫ is pressed after.
  d.reset(); d.type("x"); d.press("Enter"); d.type("```"); d.type("a"); d.press("Enter"); d.type("a");
  d.press("Enter", { shiftKey: true }); d.press("Backspace");
  r.check("(161) ⌫ after ⇧⏎ out of a block goes back to its last line", "x\n\n```\na\na|\n```",
    (() => { const t = d.text(); const h = head(); return t.slice(0, h) + "|" + t.slice(h); })(), "``` a ⏎ a ⇧⏎ ⌫");
  d.press("Backspace");
  r.check("(161) …and the next ⌫ is ordinary, inside the code", "x\n\n```\na\n\n```", d.text(), "… ⌫ ⌫");

  // 162: ⌘A in a code block takes the code, not its fences. A selection that ended on the closing
  // fence left its end on that 8px strip, painted as a bar on a line that does not exist.
  const cmdA = () => d.content.dispatchEvent(new KeyboardEvent("keydown",
    { key: "a", code: "KeyA", keyCode: 65, metaKey: true, bubbles: true, cancelable: true }));
  const selected = () => view.state.sliceDoc(view.state.selection.main.from, view.state.selection.main.to);
  d.load("a\n\n```\nHi\nHi\n```\n\nb\n"); d.at("Hi", 1); cmdA();
  r.check("(162) ⌘A in a code block selects its code only", "Hi\nHi", selected(), "⌘A in ``` Hi Hi ```");
  cmdA();
  r.check("(162) …and ⌘A again takes the note", view.state.doc.length, selected().length, "⌘A ⌘A");
  d.load("```python\none\n```\n"); d.at("one", 1); cmdA();
  r.check("(162) a block with a language, the same", "one", selected(), "⌘A in ```python");
  d.load("```\nopen\nstill\n"); d.at("open", 1); cmdA();
  r.check("(162) an unclosed block takes every line after its fence", "open\nstill", selected().replace(/\n$/, ""), "⌘A unclosed");

  // The space either side, derived: `--block-gap` and `--blank-line-height` are the same number, so
  // a rule is exactly two blank lines tall — enough that it separates rather than underlining the
  // paragraph above it.
  d.load("a\n\n---\n\nb\n");
  r.check("a rule has a block gap above and below it (152)", 2 * i.height(2), i.height(3), `rule ${i.height(3)}, blank ${i.height(2)}`);

  // 151: a block marker never shows its source, so the caret's line is drawn like every other. The
  // no-jump sweep measures that nothing *moves*; this reads what is actually drawn.
  const DRAWN = [
    ["a bullet", "- item word", "•"],
    ["a nested bullet", "- a\n  - item word", "◦"],
    ["a numbered item", "1. item word", "1."],
    ["a task", "- [ ] item word", "[ ]"],
    ["a done task", "- [x] item word", "[x]"],
    ["a quoted bullet", "> - item word", "•"],
  ];
  for (const [name, text, drawn] of DRAWN) {
    d.load(`${text}\n\nPARA\n`);
    const n = text.split("\n").length;
    d.at("PARA");
    r.check(`${name}: drawn with the caret away`, drawn, i.marker(n));
    d.at("word");
    r.check(`${name}: still drawn with the caret on it (151)`, drawn, i.marker(n));
  }
  d.load("# Title\n\n> quoted\n\nPARA\n");
  d.at("Title");
  r.check("a heading's hashes never show (151)", "Title", i.visibleText(1));
  d.at("quoted");
  r.check("a quote's `>` never shows (151)", "quoted", i.visibleText(3));
  d.load("```js\ncode\n```\n\nPARA\n");
  d.at("PARA");
  const strip = i.height(1);
  d.at("code");
  r.check("a fence stays a strip with the caret in the block (151)", strip, i.height(1));
  r.check("…and its language never shows", "code", i.visibleText(2));

  for (const mark of ["# ", "## ", "### ", "> "]) {
    const tall = (words) => { d.load(`PAD\n\n${mark}${words}\n\nPARA\n`); d.at("PARA"); return i.height(3); };
    r.check(`(275) inline code makes no taller line after ${mark.trim()}`, tall("one two"), tall("one `two`"));
  }
  // A theme sets the four gaps on the editor, and each reaches the line it is about.
  window.paneHost.applySettings({ themeCSS: ".cm-editor { --block-gap: 11px; --blank-line-height: 12px; --item-gap: 6px; --after-gap: 18px; --list-step: 30px }" });
  d.load("para\n- a\n- b\n  - c\n\npara\n\nPARA\n"); d.at("PARA");
  r.check("(251) a theme's gaps are the ones drawn", "11 6 18 12",
    [i.height(2) - plain, i.height(3) - plain, i.height(5), i.height(7)].join(" "));
  r.check("(251) and its list step", 30, i.leftEdge(4) - i.leftEdge(3));
  window.paneHost.applySettings({ themeCSS: "" });

  // Every item keeps its gap wherever the page is cut: the first line drawn has no neighbour there.
  d.load(Array.from({ length: 200 }, (_, k) => `- item ${k}`).join("\n") + "\n\nPARA\n");
  view.measure();
  view.scrollDOM.scrollTop = 2000; view.measure();
  const cut = view.contentDOM.querySelector(".cm-gap");
  const drawn = [...view.contentDOM.children].slice([...view.contentDOM.children].indexOf(cut) + 1).slice(0, 6);
  r.check("(251) the page is cut inside the list", true, !!cut && drawn.length === 6);
  r.check("(251) the first items drawn are as tall as any other", `${plain + 5.5}`,
    [...new Set(drawn.map((el) => round(el.getBoundingClientRect().height)))].join(","));
  view.scrollDOM.scrollTop = 0;
  d.load("PARA\n"); view.measure();

  return { checked: r.checked, failures: r.failures };
}

export function runLineBreaks(view, doc) {
  const r = recorder("line breaks");
  const d = driver(view, doc);
  // Decision 146: ↑ and ↓ step over the paragraph break, which is not a place. Before, ↑ from the
  // line ⏎ had just made stopped on the break for a press, a squashed caret three pixels under the
  // text above (132), and a second press was needed to reach the line.
  //
  // **The line, never the offset.** Which line the caret lands on is the rule; the column it keeps
  // is CodeMirror's pixel arithmetic, and it differs with the font — on CI, whose fonts are not
  // these, a single `cursorLineDown` sometimes clears a collapsed 8px line that it does not clear
  // here, landing a column over. Five red CI runs said so while this suite was green.
  const line = () => view.state.doc.lineAt(view.state.selection.main.head).number;
  d.reset(); d.type("line 1"); d.press("Enter");
  r.check("⏎ then ↑: the caret is on the line above, not on the break", 1, (d.press("ArrowUp"), line()), "line 1 ⏎ ↑");
  r.check("…and ↓ brings it back to its own empty line", 3, (d.press("ArrowDown"), line()), "line 1 ⏎ ↑ ↓");
  d.load("alpha\n\nbravo\n"); d.at("bravo", 2);
  r.check("↑ from a paragraph lands in the one above, not on the break", 1, (d.press("ArrowUp"), line()), "↑");
  r.check("↓ from there lands back in the one below", 3, (d.press("ArrowDown"), line()), "↓");
  d.load("alpha\n\n\nbravo\n"); d.at("alpha", 5);
  r.check("↓ over a break onto the second of two blank lines stops there: that one is a place", 3, (d.press("ArrowDown"), line()), "↓ into a run");
  d.load("```\na\n\nb\n```\n"); d.at("b");
  r.check("↑ inside a fence stops on the blank line: it is content", 3, (d.press("ArrowUp"), line()), "↑ in a fence");

  d.reset();
  d.type("one");
  d.press("Enter");
  d.type("two");
  r.check("Enter between two paragraphs writes a blank line", "one\n\ntwo", d.text(),
    "one ⏎ two");

  d.reset();
  d.type("one");
  d.press("Enter", { shiftKey: true });
  d.type("two");
  r.check("Shift-Enter writes one newline", "one\ntwo", d.text(), "one ⇧⏎ two");

  // A heading is one line. The line after it is prose.
  d.reset();
  d.type("# Title");
  d.press("Enter");
  d.type("body");
  r.check("Enter after a heading starts a paragraph, not another heading", "# Title\n\nbody",
    d.text(), "# Title ⏎ body");

  d.reset();
  d.type("### Deep");
  d.press("Enter");
  d.type("body");
  r.check("and the same at level three", "### Deep\n\nbody", d.text(), "### Deep ⏎ body");

  // Quotes continue, and come off one level at a time keeping the typed style (decision 43).
  d.reset();
  d.type("> quoted");
  d.press("Enter");
  d.type("still");
  r.check("Enter continues a quote", "> quoted\n> still", d.text(), "> quoted ⏎ still");

  d.reset();
  d.type(">>> deep");
  d.press("Enter");
  d.press("Enter");
  d.type("still");
  r.check("an empty quote line comes off one level, keeping the typed style",
    ">>> deep\n>> still", d.text(), ">>> deep ⏎ ⏎ still");

  d.reset();
  d.type("> quoted");
  d.press("Enter");
  d.press("Enter");
  d.type("out");
  r.check("and the last level leaves the quote", "> quoted\n\nout", d.text(),
    "> quoted ⏎ ⏎ out");

  // Inside a fence every Enter is a newline in the code, and ⇧⏎ is the way out.
  d.load("```js\nconst a = 1;\n```\n");
  d.at("const a = 1;", 12);
  d.press("Enter");
  d.type("const b = 2;");
  r.check("Enter inside a fence is one newline in the code, not a paragraph break",
    "```js\nconst a = 1;\nconst b = 2;\n```\n", d.text(), "caret at the end of the code, ⏎ code");

  d.load("```\ncode\n```\n");
  d.at("code", 4);
  d.press("Enter", { shiftKey: true });
  d.type("after");
  r.check("Shift-Enter leaves a closed fence, a blank line between (147)", "```\ncode\n```\n\nafter\n", d.text(),
    "caret after `code`, ⇧⏎ after");

  // A hard break is two spaces at the end of a line, and it is the one place trailing whitespace
  // means something. Nothing may trim it.
  d.reset();
  d.type("one  ");
  d.press("Enter", { shiftKey: true });
  d.type("two");
  r.check("a hard break's two trailing spaces survive", "one  \ntwo", d.text(),
    "one·· ⇧⏎ two");

  // Backspace against Enter, at the two places `runBackspace` does not go.
  d.reset();
  d.type("# Title");
  d.press("Enter");
  d.press("Backspace");
  r.check("Backspace undoes the break after a heading", "# Title", d.text(), "# Title ⏎ ⌫");

  d.reset();
  d.type("> quoted");
  d.press("Enter");
  d.press("Backspace");
  r.check("Backspace undoes the break after a quote line", "> quoted", d.text(),
    "> quoted ⏎ ⌫");

  // A bullet typed under a paragraph is text until something makes it a list. Backspace there is
  // an ordinary Backspace — it takes one character — and must not reach back past the marker into
  // the break above it.
  d.reset();
  d.type("hello");
  d.press("Enter");
  d.type("- ");
  d.press("Backspace");
  r.check("Backspace after a bullet typed under a paragraph deletes one character",
    "hello\n\n-", d.text(), "hello ⏎ '- ' ⌫");

  // A second Enter adds **one** line, not another paragraph break.
  //
  // ⏎ from a line with text writes `\n\n`; ⏎ from a line that is already blank writes one `\n`.
  // So holding the key stacks blank lines at one a press rather than two, which is decision 89's
  // argument — the gap between two paragraphs is not a place — without taking away the writer's
  // ability to put deliberate space in a note. Locked rather than left as the shape the code
  // happened to have.
  d.reset();
  d.type("one");
  d.press("Enter");
  d.press("Enter");
  d.type("two");
  r.check("a second Enter adds one line, not a second paragraph break", "one\n\n\ntwo",
    d.text(), "one ⏎ ⏎ two");

  d.reset();
  d.type("one");
  d.press("Enter");
  d.press("Enter");
  d.press("Enter");
  d.type("two");
  r.check("and a third adds one more", "one\n\n\n\ntwo", d.text(), "one ⏎ ⏎ ⏎ two");

  return { checked: r.checked, failures: r.failures };
}

// ------------------------------------------------------------------------------------------------
// E. Every construct the app says it supports
// ------------------------------------------------------------------------------------------------

/**
 * One honest pass over the whole format: type it, check the bytes are what was typed, check it
 * rendered as the thing it is, and check the source comes back under the caret and goes away again
 * (decision 57 — the caret owns raw source, not the line it sits on).
 */
export function runConstructs(view, doc) {
  const r = recorder("constructs");
  const d = driver(view, doc);
  const i = inspector(view, doc);
  Object.defineProperty(view, "hasFocus", { get: () => true, configurable: true });

  const line1 = (name, typed, wantBytes, wantClass, exits = 1) => {
    d.reset();
    d.type(typed);
    for (let n = 0; n < exits; n++) d.press("Enter");
    d.type("elsewhere");
    const bytes = view.state.doc.toString();
    r.check(`${name} writes what was typed`, wantBytes + "\n\nelsewhere", bytes, typed);
    if (wantClass !== undefined) {
      r.check(`${name} renders as ${wantClass || "plain text"}`, wantClass, i.classes(1));
    }
  };

  // --- headings ---------------------------------------------------------------------------------

  line1("an H1", "# One", "# One", "pane-line-h1");
  line1("an H2", "## Two", "## Two", "pane-line-h2");
  line1("an H3", "### Three", "### Three", "pane-line-h3");
  // Four, five and six are real CommonMark and the design draws three heading levels, so they
  // render at level three **on purpose** — a decision, not a gap. The bytes keep all six hashes,
  // which is the half that matters: the file keeps its levels for whatever opens it next, and Pane
  // simply has no fourth size to show them at.
  line1("an H4 keeps its hashes and renders at level three", "#### Four", "#### Four",
    "pane-line-h3");
  line1("an H5 does the same", "##### Five", "##### Five", "pane-line-h3");
  line1("an H6 does the same", "###### Six", "###### Six", "pane-line-h3");
  // `#Title` with no space is not a heading in CommonMark, and must not draw as one.
  line1("a hash with no space is not a heading", "#Title", "#Title", "");

  // --- rules ------------------------------------------------------------------------------------

  // Under a paragraph: a note's first line is never a rule (159), which its own rows cover.
  for (const [name, rule] of [["a dashed rule", "---"], ["a starred rule", "***"], ["an underscored rule", "___"]]) {
    d.reset(); d.type("a"); d.press("Enter"); d.type(rule);
    r.check(`${name} writes what was typed`, `a\n\n${rule}\n`, d.text(), rule);
    r.check(`${name} renders as pane-rule`, true, i.classes(3).includes("pane-rule"), i.classes(3));
  }

  // --- quotes -----------------------------------------------------------------------------------

  line1("a quote", "> quoted", "> quoted", "pane-line-quote", 2);
  line1("a nested quote", ">> deeper", ">> deeper", "pane-line-quote", 3);

  // --- inline -----------------------------------------------------------------------------------

  // `before` and `after` are there so the construct is not the whole line: decision 57 says raw
  // source follows the caret *into the construct*, so a case has to have somewhere on the line to
  // put the caret that is outside it.
  const inline = (name, typed, wantClass) => {
    const whole = `before ${typed} after`;
    d.reset();
    d.type(whole);
    d.press("Enter");
    d.type("elsewhere");
    r.check(`${name} writes what was typed`, `${whole}\n\nelsewhere`,
      view.state.doc.toString(), whole);
    const drawn = () => !!i.lineEl(1).querySelector(`.${wantClass}`);
    d.at("elsewhere");
    r.check(`${name} renders with the caret on another line`, true, drawn());
    d.at("before", 0);
    r.check(`${name} still renders with the caret on the line but outside it`, true, drawn());
    d.at(typed, Math.max(1, Math.floor(typed.length / 2)));
    r.check(`${name} goes raw with the caret inside it`, false, drawn());
  };

  inline("bold", "**bold**", "pane-strong");
  inline("italic", "*italic*", "pane-em");
  inline("bold-italic", "***both***", "pane-strong");
  inline("strikethrough", "~~gone~~", "pane-strike");
  inline("inline code", "`code`", "pane-code");
  inline("underline", "<u>under</u>", "pane-underline");
  inline("highlight", "==marked==", "pane-mark");
  inline("a link", "[text](http://x.com)", "pane-link");

  // --- links you can still read (decision 121, issue #1) -----------------------------------------
  //
  // `inline` above asks whether the class landed, and it cannot see a construct rendered as
  // *nothing*: an empty `.pane-link` span satisfies it exactly as a full one does. The report was
  // that a pasted URL's line goes blank the moment the caret leaves it — the class was there the
  // whole time. So the question a link has to answer is what the **line says**, which is the one
  // thing a reader of the note cares about.
  //
  // Three forms, and they are three different node shapes rather than one with variations:
  // GFM's bare autolink is a `URL` with no `Link` around it at all; CommonMark's angle form is a
  // `Link` whose entire content is the URL; and the labelled form is a `Link` whose content is a
  // label the URL is not part of. Only the third may hide its URL.
  const linkReads = (name, typed, wantVisible, wantHidden, wantClass = "pane-link") => {
    const whole = `before ${typed} after`;
    d.reset();
    d.type(whole);
    d.press("Enter");
    d.type("elsewhere");
    d.at("elsewhere");
    const shown = i.visibleText(1);
    r.check(`${name} is readable with the caret off its line`, true,
      shown.includes(wantVisible), `${whole} → "${shown}"`);
    if (wantHidden) {
      r.check(`${name} hides its target with the caret off its line`, false,
        shown.includes(wantHidden), `${whole} → "${shown}"`);
    }
    if (wantClass) {
      r.check(`${name} carries the link class`, true,
        !!i.lineEl(1).querySelector(`.${wantClass}`), whole);
    }
  };

  linkReads("a bare URL", "https://x.com/a/b", "x.com/…/b", "https"); // folded (278)
  linkReads("an angle autolink", "<http://x.com>", "x.com", "<");
  linkReads("a labelled link", "[text](http://x.com)", "text", "http://x.com");

  // GFM autolinks the reporter did not mention and the tree found: all three parse as a bare `URL`
  // exactly as a pasted `https://` one does, so all three were invisible for the same reason.
  // Words with brackets in them, as a footnote copied off a web page has (265).
  linkReads("(265) a footnote's link", "[[4]](http://x.com/a#n-4)", "before [4] after", "x.com");
  linkReads("(265) an address as its words", "[www.x.com](https://y.com/)", "before www.x.com after", "y.com");
  linkReads("(265) an address and a tag", "[https://x.com/abs [cs.CL]](https://y.com)", "before https://x.com/abs [cs.CL] after", "y.com");
  linkReads("(265) a title with a tag in it", "[Attention [cs.CL]](http://x.com)", "before Attention [cs.CL] after", "x.com");
  {
    const links = (doc) => {
      d.load(`${doc}\n\nPARA\n`);
      d.at("PARA");
      return `${i.visibleText(1)} · ${[...i.lineEl(1).querySelectorAll(".pane-link")].map((el) => el.textContent).join("|")}`;
    };
    r.check("(265) Chinese straight after it is not part of it, and the next link is a link",
      "文档。[4]这种语言有电子邮件。 · [4]|电子邮件", links("文档。[[4]](http://x.com/1)这种语言有[电子邮件](http://x.com/2)。"));
    r.check("(265) two side by side", "a[4][5] b · [4]|[5]", links("a[[4]](http://x.com/4)[[5]](http://x.com/5) b"));
    r.check("(265) bold in its words", "see note [4] · note [4]", links("see [**note** [4]](http://x.com)"));
    r.check("(265) a link in a link is the inner one", "[a b c](x.com/2) · b|x.com/2", links("[a [b](http://x.com/1) c](http://x.com/2)"));
    r.check("(265) with no address they are what they were", "[Some Note] (x) · Some Note", links("[[Some Note]] (x)"));
    r.check("(265) nor when what follows is not one", "[4](see below, or not) · 4", links("[[4]](see below, or not)"));
  }
  linkReads("a bare www address", "www.x.com/page", "x.com/page");
  linkReads("a bare email address", "someone@example.com", "someone@example.com");
  linkReads("a bare URL with a query", "https://x.com/a?b=1&c=2", "x.com/a");

  // Images are out of scope, so an image renders as its own source rather than as a rendering of
  // something Pane has decided not to render. Both halves matter: `![alt](…)` used to draw the
  // bare word `alt` with its target invisible, and `![](…)` — no alt text — used to draw nothing
  // at all, which is this decision's own fault in the one construct nobody reported.
  // No class assertion: an `Image` is not in `INLINE_STYLE` and its source is plain text.
  linkReads("an image", "![alt](http://x.com/a.png)", "![alt](http://x.com/a.png)", null, null);
  linkReads("an image with no alt text", "![](http://x.com/a.png)", "![](http://x.com/a.png)",
    null, null);

  // Underscore emphasis is the other half of CommonMark and a file can arrive carrying it.
  // Footnotes (245): a raised number in the text, `[1]` on the note's own line, the source under
  // the caret, and never a link.
  {
    const drawn = (doc, n, selector) => {
      d.load(`${doc}\n\nPARA\n`);
      d.at("PARA");
      return [i.lineEl(n).innerText, [...i.lineEl(n).querySelectorAll(selector)].map((el) => el.textContent).join("|"),
              !!i.lineEl(n).querySelector(".pane-link")].join(" · ");
    };
    const ref = ".pane-footnote", label = ".pane-footnote-label";
    r.check("(245) a reference reads as its number", "Text1 more · 1 · false", drawn("Text[^1] more", 1, ref));
    r.check("(245) two in a row are two", "a12 b · 1|2 · false", drawn("a[^1][^2] b", 1, ref));
    r.check("(245) a named one shows its name", "Textnote. · note · false", drawn("Text[^note].", 1, ref));
    r.check("(245) a note of one word is labelled", "[1] word · [1] · false", drawn("x\n\n[^1]: word", 3, label));
    r.check("(245) and of two", "[1] two words · [1] · false", drawn("x\n\n[^1]: two words", 3, label));
    r.check("(245) and of an address", "[1] ", drawn("x\n\n[^1]: https://x.com", 3, label).slice(0, 4));
    r.check("(245) a footnote mark in code is code", "a [^1] b ·  · false", drawn("a `[^1]` b", 1, ref));
    r.check("(245) a link whose words start with a caret stays a link", true, drawn("a [^1](https://x.com) b", 1, ".pane-link").endsWith("true"));

    d.load("Text here\n\nPARA\n"); d.at("PARA");
    const plain = i.height(1);
    d.load("Text[^1] here\n\nPARA\n"); d.at("PARA");
    r.check("(245) the raised number does not change the line's height", plain, i.height(1));
    d.at("[^1]", 2);
    r.check("(245) the source shows with the caret in it", "Text[^1] here", i.lineEl(1).innerText);
    r.check("(245) at the same height", plain, i.height(1));
    d.load("x\n\n[^1]: word\n\nPARA\n"); d.at("[^1]", 2);
    r.check("(245) and so does the label's", "[^1]: word", i.lineEl(3).innerText);

    // (283) ⌘-click goes to the note, and from the note back to where it was read.
    const at = () => { const head = view.state.selection.main.head; const line = view.state.doc.lineAt(head); return `${line.number}:${head - line.from}`; };
    const click = (n, selector, nth = 0, keys = { metaKey: true }) => {
      const el = i.lineEl(n).querySelectorAll(selector)[nth] ?? i.lineEl(n);
      const box = el.getBoundingClientRect();
      el.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0, clientX: box.left + box.width / 2, clientY: box.top + box.height / 2, ...keys }));
      window.dispatchEvent(new MouseEvent("mouseup", { bubbles: true }));
      return at();
    };
    const open = (text) => { d.load(`${text}\n\nPARA\n`); d.at("PARA"); };
    open("one[^1] two[^b] again[^1]\n\n[^1]: first\n[^B]: *second*");
    r.check("(283) ⌘-click on a number goes to its note", "3:6", click(1, ref, 0));
    r.check("(283) and back", "1:7", click(3, label));
    d.at("PARA");
    r.check("(283) from the second of two", "3:6", click(1, ref, 2));
    r.check("(283) it goes back to the second", "1:25", click(3, label));
    d.at("PARA");
    r.check("(283) capitals do not matter", "4:6", click(1, ref, 1));
    d.at("PARA");
    r.check("(283) a note nobody came from goes to the first number", "1:7", click(3, label));
    open("one[^1] `[^1]` two[^9]\n\n```\n[^9]: code\n```\n\n[^2]: unread");
    r.check("(283) a number with no note only takes the caret", "1", click(1, ref, 1).split(":")[0]);
    r.check("(283) and so does a note with no number", "7", click(7, label).split(":")[0]);
    open("x[^1]\n\n" + "line\n\n".repeat(60) + "[^1]: far");
    view.scrollDOM.scrollTop = 0; view.measure();
    click(1, ref); view.measure();
    const far = view.coordsAtPos(view.state.selection.main.head), page = view.scrollDOM.getBoundingClientRect();
    r.check("(283) the note is brought into sight", "true true", `${view.scrollDOM.scrollTop > 100} ${far.bottom <= page.bottom && far.top >= page.top}`);
    open("one[^1]\n\n[^1]: first");
    r.check("(283) a plain click does not jump", true, click(1, ref, 0, {}) !== "3:6");
  }
  inline("underscore italic", "_italic_", "pane-em");
  inline("underscore bold", "__bold__", "pane-strong");

  // --- code blocks ------------------------------------------------------------------------------

  // Opening a fence has to close it. Typora and Obsidian both write the closing ``` the moment you
  // press Enter on the opening one, and the reason is not convenience: an unclosed fence swallows
  // the entire rest of the note, so everything typed afterwards is code — in the file as well as on
  // screen.
  // Since 160 the third backtick closes it, before ⏎: no language is typed, and Pane shows none.
  d.reset();
  d.type("```");
  d.type("x = 1");
  r.check("opening a fence closes it", "```\nx = 1\n```",
    view.state.doc.toString(), "``` x = 1");

  // And with a fence that *is* closed, ⇧⏎ is the way out of it.
  d.load("```python\nx = 1\ny = 2\n```\n");
  d.at("y = 2", 5);
  d.press("Enter", { shiftKey: true });
  d.type("after");
  r.check("Shift-Enter leaves a closed fence, a blank line between (147)", "```python\nx = 1\ny = 2\n```\n\nafter\n",
    view.state.doc.toString(), "caret at the end of the code, ⇧⏎ after");

  d.load("```python\nx = 1\ny = 2\n```\n\nafter\n");
  d.at("after");
  r.check("a closed fence collapses to a strip", true, i.height(1) < 15);
  r.check("every line inside the block is the same height", i.height(2), i.height(3));

  // A four-space indented code block is CommonMark's other code form. Live preview draws no rule
  // for it, so the question is only whether the source survives.
  d.reset();
  d.type("para");
  d.press("Enter");
  d.type("    indented code");
  r.check("an indented code block keeps its four spaces", "para\n\n    indented code",
    view.state.doc.toString(), "para ⏎ ····indented code");

  // --- an escape --------------------------------------------------------------------------------

  d.reset();
  d.type("\\*not bold\\*");
  d.press("Enter");
  d.type("elsewhere");
  r.check("an escaped asterisk stays escaped", "\\*not bold\\*\n\nelsewhere",
    view.state.doc.toString(), "\\*not bold\\*");
  d.at("elsewhere");
  r.check("and does not render as emphasis", false, !!i.lineEl(1).querySelector(".pane-em"));

  // The backslash itself is chrome (decision 135). It has to be, because an escape is the only way
  // markdown can write a literal `1. ` at the start of an item — and the caret rule rather than the
  // line rule, or writing one would leave a backslash on screen for the rest of the sentence.
  d.load("1. 1\\. 3 dollars\n\npara\n");
  d.at("para");
  r.check("an escape's backslash is hidden", "1. 1. 3 dollars", i.visibleText(1));
  d.at("\\. 3", 1);
  r.check("and shows with the caret inside it", "1. 1\\. 3 dollars", i.visibleText(1));
  d.at("dollars");
  r.check("but not from elsewhere on the line", "1. 1. 3 dollars", i.visibleText(1));

  return { checked: r.checked, failures: r.failures };
}

// ------------------------------------------------------------------------------------------------
// F. What happens to what we do not support
// ------------------------------------------------------------------------------------------------

/**
 * Tables, images and raw HTML are all out of scope and none of them is going to render.
 * That is fine. What is not fine is any of them being *changed* — a construct we do not draw is
 * still somebody's text, and the promise is that the file holds what was typed (decision 5).
 *
 * So there is exactly one question here, asked of each: are the bytes still what was typed. The
 * auto-closing brackets are part of the answer, not an exception to it — typing `[` inserts a pair
 * and typing `]` types over it, so a person who types the whole construct gets the whole construct.
 */
export function runDegradation(view, doc) {
  const r = recorder("degradation");
  const d = driver(view, doc);

  const survives = (name, typed, want = typed) => {
    d.reset();
    try {
      d.type(typed);
    } catch (error) {
      r.check(name, want, `threw: ${String(error).slice(0, 200)}`, typed);
      return;
    }
    r.check(name, want, view.state.doc.toString(), typed);
  };

  survives("an image", "![alt](http://x.com/a.png)");
  survives("a reference link", "[text][ref]");
  survives("a link definition", "[ref]: http://x.com");
  survives("a footnote reference", "Text[^1]");
  survives("a footnote definition", "[^1]: the note");
  survives("an autolink", "<http://x.com>");
  survives("raw HTML", "<div class=\"x\">body</div>");
  survives("an HTML comment", "<!-- hidden -->");
  survives("an entity", "caf&eacute;");
  survives("a YAML frontmatter fence", "---\ntitle: x\n---");
  // Typed the way it types since 160: the third tilde writes the block.
  survives("a tilde fence", "~~~code", "~~~\ncode\n~~~");
  survives("a math block", "$$\nx = 1\n$$");
  survives("a wiki link", "[[Some Note]]");
  survives("a tag", "#tag and #another");
  survives("emoji and CJK", "写作 🙂 déjà vu");
  survives("a windows path", "C:\\Users\\x\\notes");

  // A table typed row by row, which is the shape most likely to meet a list or renumber filter.
  d.reset();
  d.type("| a | b |");
  d.press("Enter", { shiftKey: true });
  d.type("| - | - |");
  d.press("Enter", { shiftKey: true });
  d.type("| 1 | 2 |");
  r.check("a table survives being typed", "| a | b |\n| - | - |\n| 1 | 2 |",
    view.state.doc.toString(), "three table rows with ⇧⏎");

  // A setext heading is a heading whose marker is on the *next* line, which is the one construct
  // where pressing Enter could plausibly rewrite the line above it.
  d.reset();
  d.type("Title");
  d.press("Enter", { shiftKey: true });
  d.type("=====");
  r.check("a setext heading survives", "Title\n=====", view.state.doc.toString(),
    "Title ⇧⏎ =====");

  // Numbers at the start of lines that are not lists, which the renumbering filter must not touch.
  d.reset();
  d.type("2026 was a year");
  d.press("Enter");
  d.type("1984 was another");
  r.check("a year at the start of a line is not a list", "2026 was a year\n\n1984 was another",
    view.state.doc.toString(), "two lines starting with numbers");

  // A long line, because wrapping is where measurement goes wrong.
  const long = "word ".repeat(400).trim();
  d.reset();
  d.type(long);
  r.check("a 400-word line is kept whole", long.length, view.state.doc.length, "400 words");

  return { checked: r.checked, failures: r.failures };
}

// ------------------------------------------------------------------------------------------------
// What a selection reveals, and what it draws
// ------------------------------------------------------------------------------------------------

/**
 * Decision 77 settled the sentence and applied it to half the problem: *"a range selection is not a
 * place you are standing, it is a thing you have marked."* Everything that was not height-changing
 * kept following whatever a selection *touched*, so ⌘A turned the whole note back into its source —
 * the heading's hashes, the `**`, the backticks, the quote's `>` and every list marker at once.
 *
 * It was also three visible defects in one. A revealed list marker is an `inline-block`, because it
 * has to hold the marker column; an `inline-block` is an atomic inline box, so the selection crossing
 * it paints a rectangle at its `line-height` rather than at the font's painted height. Measured off
 * the shipped build's pixels: the marker's rectangle 20pt tall against the text's 15pt, sharing a
 * bottom edge, with the marker's own `margin-right` unpainted between them — two and three
 * mismatched rectangles a line where the reference draws one. That is decision 101's mechanism one
 * construct over: 101 stepped the *rendered* markers out of the selection and said in so many words
 * that the raw one "is real text with no rule here", which stopped being true at decision 122.
 *
 * So the reveal follows a range only while that range stays inside one line. This section is the
 * gate on it, plus the two declarations no harness here can reach.
 */
export function runSelectionReveal(view, doc) {
  const r = recorder("selection reveal");
  const d = driver(view, doc);
  const i = inspector(view, doc);
  // The probe's window is never key, and `activeLines` correctly reports nothing while unfocused —
  // which would make every case below pass for the wrong reason.
  Object.defineProperty(view, "hasFocus", { get: () => true, configurable: true });

  const ES = view.state.selection.constructor;
  const select = (from, to) => view.dispatch({ selection: { anchor: from, head: to } });
  const selectAll = () => select(0, view.state.doc.length);
  const at = (needle, offset = 0) => view.state.doc.toString().indexOf(needle) + offset;
  const lines = () =>
    [...doc.querySelectorAll(".cm-line")].map((el) => el.textContent).join("⏎");

  const NOTE = [
    "# Heading one",
    "",
    "Some **bold** and `code` and *em* here.",
    "",
    "> quoted line",
    "",
    "1. numbered todo",
    "- * two bullets",
    "",
  ].join("\n");

  // --- a selection that spans lines renders, it does not reveal ----------------------------------

  d.load(NOTE);
  selectAll();
  // The hashes' own space stays, exactly as it does with the pane blurred: `HeadingMark` hides the
  // marker and not the space after it, which is the rendering this has always had.
  // The task's `[ ]` is a widget, so it contributes no text; the hashes' own space stays, exactly
  // as it does with the pane blurred — `HeadingMark` hides the marker and not the space after it.
  r.check("⌘A leaves the note rendered",
    "Heading one⏎⏎Some bold and code and em here.⏎⏎quoted line⏎⏎1. numbered todo⏎* two bullets⏎",
    lines());

  r.check("⌘A reveals no raw list marker", 0, doc.querySelectorAll(".pane-syntax-listmark").length);
  r.check("⌘A reveals no raw task marker", 0, doc.querySelectorAll(".pane-syntax-taskmark").length);
  // The other half of the same claim: the markers are still *there*, drawn. A rule that hid them
  // outright would satisfy the two above and be a different bug.
  r.check("⌘A still draws the numbered item's number", "1.", i.marker(7));
  // A to-do is a bullet's since 158, so it gets a note of its own.
  d.load("- [ ] a todo\n\npara\n");
  selectAll();
  r.check("⌘A still draws a to-do's checkbox", true, !!i.lineEl(1).querySelector(".pane-task"));
  r.check("…and reveals no raw task marker", 0, doc.querySelectorAll(".pane-syntax-taskmark").length);
  d.load(NOTE);
  selectAll();
  r.check("⌘A still draws the bullet", "•", i.marker(8));

  // A selection that merely reaches into a second line is the same case, and this is the one a
  // person makes by dragging rather than by pressing a key.
  d.load(NOTE);
  select(at("numbered"), at("two bullets"));
  r.check("a drag into the next line stops revealing too", "1.", i.marker(7));

  // --- a block marker follows the caret, an inline construct follows the line --------------------

  // The first ⌘A takes the *block* (decision 65), which is usually one line — so a rule that read
  // "a selection inside one line still reveals" brought the raw markers, and their mismatched
  // rectangles, straight back on the press before the one this section is named after.
  d.load(NOTE);
  select(at("numbered"), at("numbered") + 8);
  r.check("a selection inside one line does not reveal its marker either", "1.", i.marker(7));
  r.check("nor its task marker", false,
    !!i.lineEl(7).querySelector(".pane-syntax-taskmark"));

  // **An inline construct is the exception, and it is measured rather than argued.** Revealing
  // `**bold**` is wider than not revealing it, so a caret-only rule would move the text sideways the
  // instant a drag starting inside a bold run went non-empty — under the pointer, mid-gesture. A
  // block marker costs nothing to drop because it keeps its box either way. Both halves below.
  d.load(NOTE);
  select(at("bold"), at("bold") + 4);
  r.check("an inline construct still reveals inside one line", true,
    i.lineEl(3).textContent.includes("**bold**"));
  r.check("and its neighbours on the same line stay rendered", false,
    i.lineEl(3).textContent.includes("`code`"));

  // Nothing moves under the pointer on either side of the split, which is what the split buys. The
  // inline construct stays revealed across the caret→selection step so its line cannot reflow; the
  // block marker stops being revealed and its line still cannot, because raw or rendered it occupies
  // the same fixed box. The figure behind the first half — 26px, the width `**` adds to that line —
  // is in the brief: it is the cost of the caret-only rule that was measured and then not taken, and
  // there is nothing left in the code to assert it against.
  d.load(NOTE);
  d.at("bold");
  const inlineCaret = i.wordEdge(3, "here");
  select(at("bold"), at("bold") + 4);
  r.check("selecting inside an inline construct moves nothing after it", inlineCaret,
    i.wordEdge(3, "here"));
  d.load(NOTE);
  d.at("numbered");
  const blockCaret = i.wordEdge(7, "numbered");
  select(at("numbered"), at("numbered") + 8);
  r.check("and dropping a block marker moves nothing after it", blockCaret,
    i.wordEdge(7, "numbered"));

  // --- the caret is untouched --------------------------------------------------------------------

  d.load(NOTE);
  d.at("numbered");
  r.check("a caret keeps its marker rendered (151)", "1.", i.marker(7));

  // --- and nothing moves when the reveal drops ---------------------------------------------------

  // The payoff of the raw marker sitting in the rendered marker's own box (decision 108): a drag
  // that crosses out of the line changes what the marker is drawn as and must not move the item's
  // words. Measured rather than argued, because this is the shape of fault decision 122 shipped.
  //
  // `wordEdge`, not `textEdge`: decision 122's lesson, and it would have read as a pass here too.
  // `textEdge` answers where the line's first non-marker *node* begins, and it does not skip the
  // revealed task marker — so it reports the marker box in one state and the words in the other,
  // which is 48 against 69 and looks like a 21px jump that is not there.
  d.load(NOTE);
  select(at("numbered"), at("numbered") + 3);
  const revealed = i.wordEdge(7, "numbered");
  select(at("numbered"), at("two bullets"));
  r.check("the item's words do not move when the reveal drops", revealed, i.wordEdge(7, "numbered"));

  // --- no caret while text is selected ------------------------------------------------------------

  d.load(NOTE);
  d.at("numbered");
  r.check("a caret carries no data-ranged", false, view.dom.hasAttribute("data-ranged"));
  select(at("numbered"), at("numbered") + 8);
  r.check("a range carries data-ranged", true, view.dom.hasAttribute("data-ranged"));
  selectAll();
  r.check("⌘A carries data-ranged", true, view.dom.hasAttribute("data-ranged"));
  // The source writes this as `every range is non-empty` rather than `the main range is`, so that a
  // mixed multi-range would keep the carets belonging to its empty ranges — which is what AppKit
  // does. **That branch is unreachable in Pane and this is the proof**: `allowMultipleSelections` is
  // never enabled, so a second range does not survive being dispatched. Asserted rather than left
  // implied, because `every` reads like a tested distinction and is not one.
  view.dispatch({ selection: ES.create([ES.range(0, 5), ES.cursor(20)]) });
  r.check("a second range does not survive — Pane has no multi-cursor", 1,
    view.state.selection.ranges.length);
  d.at("numbered");

  // --- no caret while text is selected, computed (139, amended 163) --------------------------------
  //
  // The declaration below was pinned and never once applied while the pane had focus: CodeMirror's
  // `.cm-focused > .cm-scroller > .cm-cursorLayer .cm-cursor { display: block }` outranks it, so ⌘A
  // left an amber bar at the selection's end — reported where that end was a closing fence. Read
  // off the computed style of a focused editor, which is the only state it matters in.
  view.focus();
  const caretShown = () => [...doc.querySelectorAll(".cm-cursor")].some((c) => getComputedStyle(c).display !== "none");
  d.load("clear\n\n```\na\na\n```"); d.at("clear", 1);
  r.check("(163) a focused caret is drawn", true, caretShown());
  selectAll();
  r.check("(163) …and not while the note is selected", false, caretShown(),
    [...doc.querySelectorAll(".cm-cursor")].map((c) => getComputedStyle(c).display).join(","));
  d.load("one two\n"); select(0, 3);
  r.check("(163) …nor while a word is", false, caretShown());
  d.at("two");
  r.check("(163) …and it is back once the selection collapses", true, caretShown());

  // --- two declarations this harness cannot reach --------------------------------------------------

  const rules = [...doc.styleSheets]
    .flatMap((sheet) => { try { return [...sheet.cssRules]; } catch { return []; } });

  // A guard on the declaration, decision 122's shape, because the paint is out of reach from here.
  // `.cm-cursor` is drawn by `drawSelection`'s cursor layer, which draws one per range head whether
  // the range is empty or not and offers no option — so the only lever is CSS, and CSS cannot see
  // the selection, which is what `data-ranged` above is for.
  const caretRule = rules.find((rule) => (rule.selectorText ?? "").startsWith(".cm-editor[data-ranged] .cm-cursor"));
  r.check("no caret is drawn while text is selected", "none",
    caretRule ? caretRule.style.getPropertyValue("display") : "no rule");

  // The selection here is the **browser's**, not CodeMirror's (see the note in markdown.css), and on
  // blur only the *window* resigns key: the content element keeps DOM focus, so the DOM selection
  // survives and `::selection` keeps painting a note you have clicked away from. No harness can see
  // it — a real `contentDOM.blur()` clears the DOM selection and nothing paints, so the state only
  // exists in a window that has lost key with its editor still focused. Reproduced by hand against
  // the shipped build; pinned here as the rule that fixes it.
  const blurRule = rules.find(
    (rule) => rule.selectorText === ".cm-editor:not(.cm-focused) .cm-line ::selection, " +
                                   ".cm-editor:not(.cm-focused) .cm-line::selection, " +
                                   ".cm-editor:not(.cm-focused) .cm-content ::selection"
  );
  r.check("an unfocused pane paints no selection", "transparent",
    blurRule ? blurRule.style.getPropertyValue("background-color") : "no rule");

  // Third declaration, same reason. A blank line's `line-height: 8px` sets the line box and not the
  // inline box's content area, which stays the font's em box and overflows about 5px each way — so
  // WebKit started the *next* line's selection below that overflow and painted it 14pt against the
  // 18pt of a line with no blank above it. Measured off the shipped build's pixels; `getClientRects`
  // reports 18 for every one of them, so nothing in this harness can see the difference.
  const blankRule = rules.find((rule) => rule.selectorText === ".cm-line.pane-line-blank");
  r.check("a blank line clips, so it does not shorten the line below it", "hidden",
    blankRule ? blankRule.style.getPropertyValue("overflow") : "no rule");
  // Same fault, same fix, one construct over: a collapsed fence overflows its 8px box too.
  const fenceRule = rules.find((rule) => rule.selectorText === ".cm-line.pane-line-fence");
  r.check("and so does a collapsed fence", "hidden",
    fenceRule ? fenceRule.style.getPropertyValue("overflow") : "no rule");

  // Decision 157: a line whose markers are all hidden has no text to select, so it paints none — a
  // fence line and a rule. The browser painted each as a full-width bar (a fence) or a 16pt band
  // wider than the 1px line (a rule), measured off the running build's pixels.
  const hiddenLineRule = rules.find((rule) => (rule.selectorText ?? "").includes(".pane-line-fence::selection"));
  r.check("(157) a fence line paints no selection", "transparent",
    hiddenLineRule ? hiddenLineRule.style.getPropertyValue("background-color") : "no rule");
  r.check("(157) …and a rule is the same rule", true,
    !!hiddenLineRule && hiddenLineRule.selectorText.includes(".pane-rule::selection"),
    hiddenLineRule ? hiddenLineRule.selectorText : "no rule");

  // Decision 101's own rule, one box short. The number's gap box holds the space after `1.` and is
  // an `inline-block` a `line-height` tall, so a selected numbered item painted that rectangle where
  // a bullet — whose space is hidden — painted nothing: reported as the highlight on a numbered list
  // being longer than the one under it (101's amendment). Out of reach here for the usual reason.
  const gapRule = rules.find((rule) => rule.selectorText?.includes(".pane-list-gap::selection"));
  r.check("a number's gap box takes no selection highlight either (101)", "transparent",
    gapRule ? gapRule.style.getPropertyValue("background-color") : "no rule");
  r.check("…and it is the same rule the rendered number takes", true,
    !!gapRule && gapRule.selectorText.includes(".pane-list-number::selection"),
    gapRule ? gapRule.selectorText : "no rule");

  // Fourth declaration. WebKit paints a selection over the union of the inline boxes on the line, so
  // a line of plain text painted 18.0pt (the font's height) while a bulleted one painted 20.5 — four
  // heights down one note, each correct on its own. They are matched upward onto the line box, which
  // is the one number every line already has; `1lh` so a heading uses the heading's. Measured free:
  // every line height and `view.contentHeight` identical with the strut and without it. Out of reach
  // here for the usual reason — the probe's window is never key, so nothing paints.
  const strutRule = rules.find((rule) => rule.selectorText === ".cm-line::before");
  r.check("every line carries a strut to its own line box", "1lh",
    strutRule ? strutRule.style.getPropertyValue("height") : "no rule");
  r.check("and the strut takes no width", "0px",
    strutRule ? strutRule.style.getPropertyValue("width") : "no rule");

  delete view.hasFocus;
  return { checked: r.checked, failures: r.failures };
}

// ------------------------------------------------------------------------------------------------
// No jump: a reveal must not move the words or change the line's height
// ------------------------------------------------------------------------------------------------

/**
 * The invariant behind decisions 108, 122, 135 and 139, as a sweep rather than four cases.
 *
 * Every one of those was a line whose words moved, or whose height changed, the moment the caret
 * landed on it — and every one was reported by eye, because the suite measured the construct it
 * had been written for and no other. This measures all of them, in two classes:
 *
 * - **Boxed markers** — a bullet, a number, a checkbox, alone or under a quote — reveal inside the
 *   fixed box the rendered marker occupied (`rawListMark`, decision 122), so the item's words do
 *   not move at all. Asserted as *identical*.
 * - **Inline constructs** reveal their markers as text, so what follows them moves right — by no
 *   more than the width the revealed markers paint, derived from the `.pane-syntax` spans rather
 *   than written down (decision 82) — and what precedes them does not move. A heading's `#` and a quote's `>` are the
 *   same shape and are covered by the height half only: their marks stand at the line start with a
 *   space the reveal also uncovers, so there is no word before them to hold still.
 *
 * Height is asserted for every kind, except the three that change it on purpose: a blank line
 * (44), a fence line (42) and a horizontal rule (42).
 */
export function runNoJump(view, doc) {
  const r = recorder("no jump");
  const d = driver(view, doc);
  const i = inspector(view, doc);
  Object.defineProperty(view, "hasFocus", { get: () => true, configurable: true });

  const away = () => d.at("PARA");
  const revealedMarkerWidth = (n, beforeX) => {
    let width = 0;
    for (const el of i.lineEl(n).querySelectorAll(".pane-syntax")) {
      const rect = el.getBoundingClientRect();
      if (rect.width > 0 && rect.left < beforeX) width += rect.width;
    }
    return width;
  };

  // --- boxed markers: identical ------------------------------------------------------------------
  const BOXED = [
    ["bullet", "- item word"],
    ["nested bullet", "- outer\n  - item word"],
    ["third-level bullet", "- a\n  - b\n    - item word"],
    ["numbered", "1. item word"],
    ["nested numbered", "1. a\n   1. item word"],
    ["two-digit numbered", "9. a\n10. item word"],
    ["task", "- [ ] item word"],
    ["done task", "- [x] item word"],
    ["numbered task", "1. [ ] item word"],
    ["quoted bullet", "> - item word"],
    ["escaped marker in an item", "1. 1\\. item word"],
  ];
  for (const [name, text] of BOXED) {
    d.load(`${text}\n\nPARA\n`);
    const n = text.split("\n").length;
    away();
    const hiddenX = i.wordEdge(n, "word");
    const hiddenH = i.height(n);
    d.at("word");
    r.check(`${name}: the word does not move when its line reveals`, hiddenX, i.wordEdge(n, "word"), `${hiddenX} → ${i.wordEdge(n, "word")}`);
    r.check(`${name}: the line does not change height when it reveals`, hiddenH, i.height(n));
  }

  // --- inline constructs: before holds, after moves by the markers' painted width -----------------
  const INLINE = [
    ["bold", "**bold**"],
    ["emphasis", "*em*"],
    ["strikethrough", "~~gone~~"],
    ["inline code", "`code`"],
    ["link", "[label](https://x.example)"],
    ["autolink", "<https://x.example>"],
    ["bare url", "https://x.example"],
    ["highlight", "==mark=="],
    ["underline", "<u>under</u>"],
  ];
  for (const [name, construct] of INLINE) {
    d.load(`before ${construct} after\n\nPARA\n`);
    away();
    const beforeX = i.wordEdge(1, "before");
    const afterX = i.wordEdge(1, "after");
    const hiddenH = i.height(1);
    const inner = construct.replace(/^[^A-Za-z]+/, "").replace(/[^A-Za-z]+$/, "").split(/[^A-Za-z]/)[0];
    d.at(inner);
    const shift = i.wordEdge(1, "after") - afterX;
    const markers = revealedMarkerWidth(1, i.wordEdge(1, "after"));
    r.check(`${name}: the word before does not move when the construct reveals`, beforeX, i.wordEdge(1, "before"));
    // Not "by exactly the markers' width": the run between them changes width too when its style
    // drops — bold is 2.4px wider than the same word in regular, code 4.5px narrower with its font
    // and padding — so the shift is the markers less that change, measured here as 25.0 against
    // 27.4 for bold. What is asserted is the direction and the bound: a reveal never pulls the
    // words after it left, and never pushes them further than the markers it painted.
    r.check(`${name}: the word after moves right, and by no more than the revealed markers' width`, true,
      shift >= 0 && shift <= markers + 1, `shift ${shift.toFixed(1)}, markers ${markers.toFixed(1)}`);
    r.check(`${name}: the line does not change height when it reveals`, hiddenH, i.height(1));
  }

  // --- height only: marks at the line start, and lines with no marks ------------------------------
  const HEIGHT_ONLY = [
    ["h1", "# Title word"],
    ["h2", "## Title word"],
    ["h3", "### Title word"],
    ["quote", "> item word"],
    ["nested quote", ">> item word"],
    ["paragraph", "item word"],
    ["code line inside a fence", "```\nitem word\n```"],
  ];
  for (const [name, text] of HEIGHT_ONLY) {
    d.load(`${text}\n\nPARA\n`);
    const n = text.split("\n").findIndex((l) => l.includes("word")) + 1;
    away();
    const hiddenH = i.height(n);
    d.at("word");
    r.check(`${name}: the line does not change height when it reveals`, hiddenH, i.height(n));
  }

  return r;
}

/**
 * Caret and selection gestures, from the 2026-09-30 sweep against Typora (`compare/gestures.md`).
 * Each row is a cell the sweep measured wrong, written before its fix.
 */
export function runGestures(view, doc) {
  const r = recorder("gestures");
  const d = driver(view, doc);
  Object.defineProperty(view, "hasFocus", { get: () => true, configurable: true });
  const head = () => view.state.selection.main.head;
  const sel = () => view.state.selection.main;

  // 168: a styled word the caret is away from is not one atom. ↓ and ↑ from a plain line into the
  // middle of it, and a click on its middle, land inside it rather than at an edge.
  const STYLED = [
    ["bold", "**", "**", "bold"], ["italic", "*", "*", "slant"], ["strike", "~~", "~~", "gone"],
    ["underline", "<u>", "</u>", "under"], ["highlight", "==", "==", "mark"], ["code", "`", "`", "code"],
    ["link", "[", "](https://x.com)", "link"],
  ];
  for (const [name, open, close, word] of STYLED) {
    const construct = `${open}${word} words${close}`;
    const inside = (at) => {
      const from = d.text().indexOf(construct);
      return at > from + open.length && at < from + construct.length - close.length;
    };
    d.load(`top\n\naa ${word} words zz plain\n\naa ${construct} zz\n\nPARA\n`);
    d.at(`${word} words zz plain`, 2);
    d.press("ArrowDown");
    r.check(`${name}: ↓ from a plain line lands inside the styled word (168)`, true, inside(head()), `head ${head()}`);
  }
  for (const [name, open, close, word] of [STYLED[0], STYLED[6]]) {
    const construct = `${open}${word} words${close}`;
    d.load(`aa ${construct} zz\n\nPARA\n`);
    d.at("PARA");
    const from = d.text().indexOf(construct);
    const target = from + open.length + 2;
    const box = view.coordsAtPos(target);
    d.content.dispatchEvent(new MouseEvent("mousedown", {
      bubbles: true, cancelable: true, detail: 1, button: 0,
      clientX: Math.round(box.left + 1), clientY: Math.round((box.top + box.bottom) / 2),
    }));
    document.dispatchEvent(new MouseEvent("mouseup", { bubbles: true, cancelable: true, detail: 1, button: 0 }));
    const landed = head();
    r.check(`${name}: a click in the middle of the styled word lands inside it (168)`, true,
      landed > from + open.length && landed < from + construct.length - close.length, `head ${landed}, aimed at ${target}`);
    r.check(`${name}: …and selects nothing`, true, sel().empty);
  }


  // 169: a selection's ends rest where a caret may. Typing over one never deletes a hidden marker
  // on its own, a fence line on its own, or half of a paragraph break.
  const shift = (key) => d.press(key, { shiftKey: true });
  const lineOf = (pos) => view.state.doc.lineAt(pos).number;
  const selected = () => view.state.sliceDoc(sel().from, sel().to);
  const overtype = () => { d.type("Q"); return d.text(); };

  for (const [name, block] of [["heading", "## Head words"], ["bullet", "- Head words"], ["task", "- [ ] Head words"], ["quote", "> Head words"]]) {
    d.load(`top\n\n${block}\n\nPARA\n`);
    d.at("Head");
    shift("ArrowLeft");
    r.check(`${name}: ⇧← at the text start reaches the end of the line above (169)`, "top".length, sel().head);
    d.at("Head");
    shift("ArrowUp");
    r.check(`${name}: ⇧↑ from the text start does not end inside a marker`, false,
      sel().head > view.state.doc.line(lineOf(sel().head)).from && sel().head < d.text().indexOf("Head") && lineOf(sel().head) === 3);
  }
  d.load("- item one\n- Item words\n\nPARA\n");
  d.at("Item words");
  shift("ArrowUp");
  r.check("⇧↑ from an item's text start does not land inside the item above's marker (169)", true, sel().head >= 2, `head ${sel().head}`);
  r.check("…so typing over it keeps the first item a list item", true, overtype().startsWith("- "));
  d.load("## Head words\n\nPARA\n");
  d.at("Head");
  shift("ArrowUp");
  r.check("⇧↑ on a heading that starts the note selects nothing (169)", true, sel().empty);
  r.check("…and typing keeps the heading", "## QHead words", overtype().split("\n")[0]);

  // 206: a double- or triple-click acts on where the first click landed, though that click's reveal
  // moved the text; and a triple-click takes the line's text, not its break. Aimed, like a hand,
  // before the first click, and every click of the series at the same point.
  const clicks = (pos, count) => {
    const box = view.coordsAtPos(pos);
    const at = { clientX: Math.round(box.left + 1), clientY: Math.round((box.top + box.bottom) / 2) };
    for (let detail = 1; detail <= count; detail++) {
      d.content.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true, detail, button: 0, ...at }));
      document.dispatchEvent(new MouseEvent("mouseup", { bubbles: true, cancelable: true, detail, button: 0, ...at }));
    }
  };
  for (const [name, open, close, word] of STYLED) {
    for (const [target, aim] of [[word, 2], ["words", 2]]) {
      d.load(`aa ${open}${word} words${close} zz\n\nPARA\n`);
      d.at("PARA");
      clicks(d.text().indexOf(`${target}${target === word ? " words" : close}`) + aim, 2);
      r.check(`${name}: a double-click on \`${target}\` selects it (206)`, target, selected());
    }
  }
  for (const [name, line, text] of [
    ["paragraph", "Para words here", "Para words here"], ["heading", "## Head words", "Head words"],
    ["bullet", "- Item words", "Item words"], ["numbered", "2. Item words", "Item words"],
    ["task", "- [ ] Item words", "Item words"], ["quote", "> Aside words", "Aside words"],
  ]) {
    d.load(`top\n\n${line}\n\nend line\n`);
    d.at("top");
    clicks(d.text().indexOf(text) + text.length - 3, 3);
    r.check(`${name}: a triple-click selects the line's text (206)`, text, selected());
    r.check(`${name}: …and typing over it keeps the next paragraph`, `${line.slice(0, line.length - text.length)}Q\n\nend line`,
      overtype().split("\n").slice(2, 5).join("\n"));
  }
  d.load("- item one\n- Item words\n- item three\n");
  d.at("item one");
  clicks(d.text().indexOf("Item words") + 6, 3);
  r.check("a triple-click in a list item takes none of the next item (206)", "Item words", selected());

  // 207: nothing reveals or hides while the button is down, so a drag ends on the letter it was
  // aimed at. Both ends aimed before the press, as a hand aims them; the reveal comes on release.
  const point = (pos) => {
    const box = view.coordsAtPos(pos);
    return { clientX: Math.round(box.left + 1), clientY: Math.round((box.top + box.bottom) / 2) };
  };
  const mouse = (type, at, buttons) =>
    (type === "mousedown" ? d.content : document).dispatchEvent(
      new MouseEvent(type, { bubbles: true, cancelable: true, detail: 1, button: 0, buttons, ...at }));
  for (const [name, open, close, word] of STYLED) {
    const text = `aa ${open}${word} words${close} zz`;
    const inWord = text.indexOf(word) + 2;
    const zz = text.lastIndexOf("zz") + 1;
    for (const [what, from, to] of [["into", 1, inWord], ["out of", inWord, zz]]) {
      d.load(`${text}\n\nPARA\n`);
      d.at("PARA");
      const aimFrom = point(from);
      const aimTo = point(to);
      const zzLeft = view.coordsAtPos(zz).left;
      mouse("mousedown", aimFrom, 1);
      mouse("mousemove", aimTo, 1);
      r.check(`${name}: a drag ${what} it selects what it was aimed over (207)`, text.slice(from, to), selected());
      r.check(`${name}: …and nothing on the line moved while the button was down`, zzLeft, view.coordsAtPos(zz).left);
      mouse("mouseup", aimTo, 0);
      r.check(`${name}: …and on release the selection is kept`, text.slice(from, to), selected());
    }
  }
  {
    const text = "aa **bold words** zz";
    d.load(`${text}\n\nPARA\n`);
    d.at("PARA");
    const zz = text.lastIndexOf("zz");
    const zzLeft = view.coordsAtPos(zz).left;
    const aim = point(text.indexOf("bold") + 2);
    mouse("mousedown", aim, 1);
    r.check("a press inside bold reveals nothing yet (207)", zzLeft, view.coordsAtPos(zz).left);
    mouse("mouseup", aim, 0);
    r.check("…the release reveals it", true, view.coordsAtPos(zz).left > zzLeft);
    r.check("…with the caret where the press landed", text.indexOf("bold") + 2, head());
  }

  const FENCE = "top\n\n```\nfirst code\nlast code\n```\n\nPARA\n";
  d.load(FENCE); d.at("first code");
  shift("ArrowUp");
  r.check("⇧↑ from the first code line does not select the opening fence (169)", false, selected().includes("```"));
  d.load(FENCE); d.at("last code", "last code".length);
  shift("ArrowDown");
  r.check("⇧↓ from the last code line does not select the closing fence (169)", false, selected().includes("```"));
  d.load(FENCE); d.at("top", 3);
  shift("ArrowDown"); shift("ArrowDown");
  r.check("a selection into a code block from above takes the block whole or not at all (169)", true,
    (selected().match(/```/g) ?? []).length !== 1, JSON.stringify(selected()));

  d.load("top\n\n```\nfirst code\nlast code\n```"); d.at("last code");
  shift("ArrowDown");
  r.check("⇧↓ on the last code line of a block that ends the note selects to the line's end (169)", "last code", selected());
  d.load("```\nfirst code\nlast code\n```\n\nPARA\n"); d.at("first code", 10);
  shift("ArrowUp");
  r.check("⇧↑ on the first code line of a block that starts the note selects to its start (169)", "first code", selected());

  const PARAS = "top\n\nfirst para words\n\nsecond para words\n\nPARA\n";
  d.load(PARAS); d.at("second para words", "second para words".length);
  shift("ArrowUp");
  r.check("one ⇧↑ across a paragraph break reaches the paragraph above (169)", 3, lineOf(sel().head));
  d.load(PARAS); d.at("second");
  shift("ArrowLeft");
  r.check("⇧← at a paragraph's start reaches the end of the one above (169)", d.text().indexOf("first para words") + 16, sel().head);
  d.load(PARAS); d.at("first para words", 16);
  shift("ArrowRight");
  r.check("⇧→ at a paragraph's end reaches the start of the one below (169)", d.text().indexOf("second"), sel().head);
  d.load(PARAS); d.at("second para words", "second para words".length);
  shift("ArrowDown");
  r.check("⇧↓ across a paragraph break reaches the paragraph below (169)", 7, lineOf(sel().head));

  d.load("- first item words\n- second item words\n\nPARA\n");
  d.load("top\n\n## Head words\n\nPARA\n"); d.at("Head");
  view.dispatch({ selection: { anchor: 0, head: view.state.doc.length } });
  r.check("⌘A's whole note is left alone, markers and all (169)", view.state.doc.length, sel().to - sel().from);

  // 170: a line's edges are its text's edges — outside an inline construct, after a block marker.
  const cmd = (key, extra = {}) => d.press(key, { metaKey: true, ...extra });
  const typedLine = (n) => { d.type("Q"); return view.state.doc.line(n).text; };
  for (const [name, open, close, word] of STYLED) {
    const construct = `${open}${word} words${close}`;
    d.load(`top\n\naa ${construct}\n\nPARA\n`); d.at("PARA"); d.at("aa ");
    cmd("ArrowRight");
    r.check(`${name}: ⌘→ on a line ending in it lands after it (170)`, `aa ${construct}Q`, typedLine(3));
    d.load(`top\n\n${construct} zz\n\nPARA\n`); d.at(" zz", 3);
    cmd("ArrowLeft");
    r.check(`${name}: ⌘← on a line starting with it lands before it (170)`, `Q${construct} zz`, typedLine(3));
  }
  d.load("top\n\n**bold words** zz\n\nPARA\n"); d.at("bold", 2);
  cmd("ArrowLeft");
  r.check("⌘← from inside a construct that starts the line lands before it (170)", "Q**bold words** zz", typedLine(3));
  d.load("top\n\naa **bold words**\n\nPARA\n"); d.at("aa ");
  cmd("ArrowRight"); d.press("Enter");
  r.check("⌘→ then ⏎ on a line ending in bold leaves the bold whole (170)", "aa **bold words**", view.state.doc.line(3).text);

  for (const [name, block] of [["heading", "## Head words"], ["bullet", "- Head words"], ["task", "- [ ] Head words"], ["quote", "> Head words"]]) {
    const marker = block.slice(0, block.indexOf("Head"));
    d.load(`top\n\n${block}\n\nPARA\n`); d.at("Head");
    cmd("ArrowLeft");
    r.check(`${name}: ⌘← at the text start stays there (170)`, d.text().indexOf("Head"), head());
    d.load(`top\n\n${block}\n\nPARA\n`); d.at("words", 2);
    cmd("ArrowLeft", { shiftKey: true });
    r.check(`${name}: ⇧⌘← from the middle selects the text only (170)`, "Head wo", selected());
    d.load(`top\n\n${block}\n\nPARA\n`); d.at("words", 2);
    cmd("Backspace");
    r.check(`${name}: ⌘⌫ from the middle deletes the text only (170)`, `${marker}rds`, view.state.doc.line(3).text);
    d.load(`top\n\n${block}\n\nPARA\n`); d.at("Head");
    cmd("Backspace");
    const viaBackspace = (() => { const t = d.text(); d.load(`top\n\n${block}\n\nPARA\n`); d.at("Head"); d.press("Backspace"); return [t, d.text()]; })();
    r.check(`${name}: ⌘⌫ at the text start is ⌫ (170)`, viaBackspace[1], viaBackspace[0]);
  }
  d.load(FENCE); d.at("first code");
  d.press("Backspace", { altKey: true });
  r.check("⌥⌫ at the first code line leaves the fence alone (170)", FENCE, d.text());
  d.load(FENCE); d.at("first code");
  cmd("Backspace");
  r.check("⌘⌫ at the first code line leaves the fence alone (170)", FENCE, d.text());
  d.load(PARAS); d.at("second");
  d.press("Backspace", { altKey: true });
  r.check("⌥⌫ at a paragraph's start joins it to the one above, as ⌫ does (170)", "first para wordssecond para words", view.state.doc.line(3).text);

  // 187: on a wrapped line, ⌘← and ⌘→ keep to the visual row the caret is drawn on, in the layout
  // that is on screen once the move's reveal has redrawn the line. Read off the drawn caret and the
  // letters beside it: after ⌘→ no letter of the line follows it on its row, after ⌘← none precedes.
  {
    const W = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november oscar papa quebec romeo sierra tango uniform victor whiskey";
    const alternate = (open, close) => W.split(" ").map((w, n) => (n % 3 === 1 ? `${open}${w}${close}` : w)).join(" ");
    const ROWS = [
      ["paragraph", W], ["bold run", `alpha bravo charlie **delta echo foxtrot golf hotel india juliet kilo lima mike** november oscar papa quebec romeo sierra tango`],
      ["code run", "alpha bravo charlie `delta echo foxtrot golf hotel india juliet kilo lima mike` november oscar papa quebec romeo sierra tango"],
      ["bold words", alternate("**", "**")], ["code words", alternate("`", "`")], ["italic words", alternate("*", "*")],
      ["bullet", `- ${W}`], ["task", `- [ ] ${W}`], ["ordered", `1. ${W}`], ["quote", `> ${W}`], ["heading", `## ${W}`],
      ["soft break", `${W}\n${W}`],
    ];
    const letter = (p) => /[a-z]/.test(view.state.sliceDoc(p, p + 1));
    const caret = () => view.coordsAtPos(sel().head, sel().assoc || 1);
    const onRow = (rect, row) => rect && rect.top < (row.top + row.bottom) / 2 && rect.bottom > (row.top + row.bottom) / 2;
    const atRowEdge = (forward) => {
      const row = caret(), h = head(), line = view.state.doc.lineAt(h);
      if (forward) {
        for (let q = h; q < line.to; q++) if (letter(q)) return !onRow(view.coordsAtPos(q, 1), row);
      } else {
        for (let p = h - 1; p >= line.from; p--) if (letter(p)) return !onRow(view.coordsAtPos(p + 1, -1), row);
      }
      return true;
    };
    {
      const SOURCE = `top\n\n${W}\n\nPARA\n`;
      d.load(SOURCE); d.at("charlie");
      cmd("ArrowRight");
      const end = head();
      cmd("Backspace");
      r.check("paragraph: ⌘→ then ⌘⌫ deletes its first row and nothing below it (187)", SOURCE.slice(0, 5) + SOURCE.slice(end), d.text());
    }
    for (const [name, text] of ROWS) {
      const SOURCE = `top\n\n${text}\n\nPARA\n`;
      d.load(SOURCE);
      const from = SOURCE.indexOf(text), to = from + text.length;
      d.at("PARA");
      r.check(`${name}: the fixture wraps (187)`, true, view.coordsAtPos(to, -1).top - view.coordsAtPos(from, 1).top > 30);
      for (const keys of [["ArrowRight"], ["ArrowLeft"], ["ArrowRight", "ArrowLeft"], ["ArrowLeft", "ArrowRight"], ["⇧ArrowRight"], ["⇧ArrowLeft"]]) {
        const misses = [];
        for (let s = from + 1; s < to; s += 2) {
          if (!letter(s - 1) || !letter(s)) continue;
          d.load(SOURCE);
          view.dispatch({ selection: { anchor: s } });
          let row = null;
          for (const key of keys) { cmd(key.replace("⇧", ""), { shiftKey: key.startsWith("⇧") }); if (!row) row = caret(); }
          const last = keys[keys.length - 1].endsWith("ArrowRight");
          const sameRow = keys.length === 1 || onRow(caret(), row);
          if (!atRowEdge(last) || !sameRow) misses.push(`${s}→${head()}`);
        }
        r.check(`${name}: ${keys.map((k) => `${k.startsWith("⇧") ? "⇧" : ""}⌘${k.endsWith("ArrowRight") ? "→" : "←"}`).join(" ")} ends at its row's edge from every start (187)`,
          0, misses.length, misses.slice(0, 4).join(" "));
      }
    }
  }

  // 188: a caret at a wrap point is drawn at the start of the lower row (as Typora draws one an
  // arrow lands there), and ↑ ↓ move from the row it is drawn on. A caret with no side, as AX or
  // the DOM leaves one, is drawn below but CodeMirror measured it from above, so ↑ skipped a row.
  {
    const W = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november oscar papa quebec romeo sierra tango uniform victor whiskey";
    const SOURCE = `top\n\n${W}\n\nPARA\n`;
    const from = SOURCE.indexOf(W), to = from + W.length;
    d.load(SOURCE);
    let wrap = from + 1;
    while (wrap < to && !(view.coordsAtPos(wrap, 1).top > view.coordsAtPos(from, 1).top + 5)) wrap++;
    const rowTop = (p, side) => Math.round(view.coordsAtPos(p, side).top);
    const lowerRow = rowTop(wrap, 1), upperRow = rowTop(from, 1);
    const drawn = () => rowTop(head(), sel().assoc || 1);
    const upStaysInLine = () => { d.press("ArrowUp"); return head() >= from && head() < wrap; };
    const arrive = (how) => {
      d.load(SOURCE);
      if (how === "→") { view.dispatch({ selection: { anchor: wrap - 1 } }); d.press("ArrowRight"); }
      if (how === "←") { view.dispatch({ selection: { anchor: wrap + 1 } }); d.press("ArrowLeft"); }
      if (how === "no side") view.dispatch({ selection: { anchor: wrap } });
    };
    for (const how of ["→", "←", "no side"]) {
      arrive(how);
      r.check(`a caret brought to a wrap point by ${how} is there (188)`, wrap, head());
      r.check(`…drawn at the start of the lower row (188)`, lowerRow, drawn());
      r.check(`…and ↑ from it goes to the upper row of the same line, not the line above (188)`, true, upStaysInLine(), `${head()}`);
      arrive(how);
      d.press("ArrowDown");
      r.check(`…and ↓ from it leaves the lower row (188)`, true, rowTop(head(), 1) > lowerRow, `${head()}`);
    }
    r.check("the fixture wraps (188)", true, lowerRow > upperRow);
  }

  // 189: the emacs keys macOS gives every text view are Pane's own keys under another name. ⌃F ⌃B
  // ⌃N ⌃P ⌃H ⌃D end exactly where → ← ↓ ↑ ⌫ ⌦ do, from every other place in every kind of line; ⌃A and
  // ⌃E go to the line's text edges as ⌘← and ⌘→ do on an unwrapped line, and stay there; ⌃K
  // deletes to the line's end, keeping pairs, and at the end is ⌦.
  {
    const LONG = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november oscar papa quebec romeo";
    const FIXTURES = ["aa **bold words** zz", "**bold words** zz", "aa `code words` zz", "aa [link words](https://x.com) zz",
      "## Head words", "> Aside words", "- item one\n- Item words", "- [ ] item one\n- [ ] Item words",
      "```\nfirst code\nlast code\n```", "para above\n\n---\n\npara below", `${LONG} **${LONG}** ${LONG}`];
    const TWINS = [["f", "ArrowRight"], ["b", "ArrowLeft"], ["n", "ArrowDown"], ["p", "ArrowUp"], ["h", "Backspace"], ["d", "Delete"]];
    const outcome = (source, at, key, mods) => {
      d.load(source); view.dispatch({ selection: { anchor: at } });
      d.press(key, mods);
      const m = view.state.selection.main;
      return `${d.text()}|${m.anchor}|${m.head}`;
    };
    for (const [letter, twin] of TWINS) {
      for (const shift of letter === "h" || letter === "d" ? [false] : [false, true]) {
        const misses = [];
        for (const text of FIXTURES) {
          const source = `top\n\n${text}\n\nend\n`;
          for (let at = 5; at <= 5 + text.length; at += text.length > 60 ? 9 : 2) {
            // As a keyboard sends it: ⇧ makes the letter a capital, and the key code is the letter's.
            const a = outcome(source, at, shift ? letter.toUpperCase() : letter, { ctrlKey: true, shiftKey: shift, keyCode: letter.toUpperCase().charCodeAt(0) });
            const b = outcome(source, at, twin, { shiftKey: shift });
            if (a !== b) misses.push(`${JSON.stringify(text.slice(0, 12))}@${at - 5}`);
          }
        }
        r.check(`${shift ? "⇧" : ""}⌃${letter.toUpperCase()} ends where ${shift ? "⇧" : ""}${twin} does, from every other place (189)`, 0, misses.length, misses.slice(0, 4).join(" "));
      }
    }
    const caretAfter = (text, at, keys) => {
      d.load(`top\n\n${text}\n\nend\n`); view.dispatch({ selection: { anchor: 5 + at } });
      for (const k of keys) d.press(k, { ctrlKey: true });
      d.type("Q");
      return view.state.doc.line(3).text;
    };
    r.check("⌃A goes to a heading's text start (189)", "## QHead words", caretAfter("## Head words", 8, ["a"]));
    r.check("…and a second ⌃A stays there (189)", "## QHead words", caretAfter("## Head words", 8, ["a", "a"]));
    r.check("⌃A on a line that opens with bold goes before it, as ⌘← does (189, 170)", "Q**bold words** zz", caretAfter("**bold words** zz", 6, ["a"]));
    r.check("⌃E goes past a construct that ends the line (189, 170)", "aa **bold words**Q", caretAfter("aa **bold words**", 7, ["e"]));
    r.check("⌃A on a wrapped line goes to the line's start, not the row's (189)", `Q${LONG}`, caretAfter(LONG, 80, ["a"]));
    r.check("⌃K deletes to the line's end and keeps the pair (189, 177)", "aa **boQ**", caretAfter("aa **bold words** zz", 7, ["k"]));
    r.check("⌃K at a line's end is ⌦: the break goes whole (189, 172)", "aa words zzQend", caretAfter("aa words zz", 11, ["k"]));
    r.check("⌃H at a heading's text start is ⌫: it unwraps the heading (189)", "QHead words", caretAfter("## Head words", 3, ["h"]));
  }

  // 190: ⌃T swaps the letters either side of the caret, or at a line's end the two before it, as
  // macOS and Typora do; never a marker, hidden or shown, and never across a line's edge.
  {
    const transpose = (text, at) => {
      d.load(`top\n\n${text}\n\nend\n`); view.dispatch({ selection: { anchor: 5 + at } });
      d.press("t", { ctrlKey: true, keyCode: 84 });
      d.type("Q");
      return view.state.doc.toString().split("\n").slice(2, -3).join("⏎");
    };
    const T = [
      ["mid-word: the two letters swap and the caret goes past them", "abcd zz", 2, "acbQd zz"],
      ["at a line's end: the two letters before it", "aa words", 8, "aa worsdQ"],
      ["…on the note's last line too", "Head words", 10, "Head worsdQ"],
      ["at a line's start: nothing", "aa words", 0, "Qaa words"],
      ["next to a bold's opening marker: nothing", "aa **bold** zz", 3, "aa Q**bold** zz"],
      ["at a bold's inner start: nothing", "aa **bold** zz", 5, "aa **Qbold** zz"],
      ["at a bold's inner end: nothing", "aa **bold** zz", 9, "aa **boldQ** zz"],
      ["inside a bold, between letters: they swap", "aa **bold** zz", 7, "aa **bloQd** zz"],
      ["at a heading's text start: nothing (its marker is not a letter)", "## Head words", 3, "## QHead words"],
      ["at an inline code's inner end: nothing", "aa `code` zz", 8, "aa `codeQ` zz"],
      ["at a bold's inner end that ends the line: the two letters before it, as at a line's end", "aa **bold**", 9, "aa **bodlQ**"],
    ];
    for (const [name, text, at, want] of T) r.check(`⌃T ${name} (190)`, want, transpose(text, at));
  }

  // 191: a move crosses at least one character a reader sees, and a selection of nothing but
  // markers is none. Where the caret is between a construct's text and its marker (typing inside
  // it leaves it there), → and ⌥→ used to cross only the marker and stay put on screen, and ⇧←
  // ⇧→ selected the marker alone, so typing deleted it.
  {
    const R = "ArrowRight", L = "ArrowLeft", S = { shiftKey: true }, A = { altKey: true };
    const after = (text, at, keys) => {
      d.load(`top\n\n${text}\n\nend line\n`); view.dispatch({ selection: { anchor: 5 + at } });
      for (const [key, mods] of keys) d.press(key, mods ?? {});
      d.type("Q");
      return d.text().trimEnd().replace(/\n/g, "⏎");
    };
    const C = [
      ["→ at a bold's inner end moves past the space after it", "aa **bold words** zz", 15, [[R]], "top⏎⏎aa **bold words** Qzz⏎⏎end line"],
      ["→ at a bold's inner end at a line's end goes to the next line", "aa **bold words**", 15, [[R]], "top⏎⏎aa **bold words**⏎⏎Qend line"],
      ["← at a bold's inner start at a line's start goes to the line above", "**bold words** zz", 2, [[L]], "topQ⏎⏎**bold words** zz⏎⏎end line"],
      ["⌥→ at a bold's inner end goes to the next word's end", "aa **bold words** zz", 15, [[R, A]], "top⏎⏎aa **bold words** zzQ⏎⏎end line"],
      ["⇧← ⇧→ at a bold's inner end comes back to a caret, and typing stays in the bold", "aa **bold words** zz", 15, [[L, S], [R, S]], "top⏎⏎aa **bold wordsQ** zz⏎⏎end line"],
      ["⇧→ ⇧← at a bold's inner end comes back to a caret too", "aa **bold words** zz", 15, [[R, S], [L, S]], "top⏎⏎aa **bold wordsQ** zz⏎⏎end line"],
      ["⇧⌘→ at inline code's inner end selects nothing, so typing keeps the backtick (the caret moves past it, as Typora's)", "aa `code words`", 14, [[R, { shiftKey: true, metaKey: true }]], "top⏎⏎aa `code words`Q⏎⏎end line"],
      ["⇧⌘← then ⇧⌘→ from inline code's inner start at a line's start takes the whole line, code and all", "`code words` zz", 1, [[L, { shiftKey: true, metaKey: true }], [R, { shiftKey: true, metaKey: true }]], "top⏎⏎Q⏎⏎end line"],
      // `**left***right*` draws as one word, and the ⌥ keys take it as one (amended 2026-10-23).
      ["⌥→ before a bold run straight into an italic goes past both: they draw as one word", "aa **left***right* zz", 3, [[R, A]], "top⏎⏎aa **left***right*Q zz⏎⏎end line"],
      ["⌥→ inside the bold of a bold run into an italic goes past the italic too", "aa **left***right* zz", 7, [[R, A]], "top⏎⏎aa **left***right*Q zz⏎⏎end line"],
      ["⌥→ inside the italic of a bold run into an italic goes to its end", "aa **left***right* zz", 14, [[R, A]], "top⏎⏎aa **left***right*Q zz⏎⏎end line"],
      ["⌥← inside the italic of a bold run into an italic goes before the bold too", "aa **left***right* zz", 14, [[L, A]], "top⏎⏎aa Q**left***right* zz⏎⏎end line"],
      ["⇧⌥→ inside the bold of a bold run into an italic selects to the drawn word's end", "aa **left***right* zz", 7, [[R, { shiftKey: true, altKey: true }]], "top⏎⏎aa **leQ** zz⏎⏎end line"],
      ["⌥⌦ inside the bold of a bold run into an italic deletes to the drawn word's end", "aa **left***right* zz", 7, [["Delete", A]], "top⏎⏎aa **leQ** zz⏎⏎end line"],
    ];
    for (const [name, text, at, keys, want] of C) r.check(`${name} (191)`, want, after(text, at, keys));
  }

  // 192: the edge moves (⇧⌘← ⇧⌘→, ⇧⌘↑ ⇧⌘↓, ⇧⌥↑ ⇧⌥↓) extend a selection from its edge on their
  // side and keep the far one, as macOS does: the second press the other way covers the whole line,
  // note or block. A word or letter move still moves the head back.
  {
    const selected = (text, at, keys) => {
      d.load(`top\n\n${text}\n\nend line\n`); view.dispatch({ selection: { anchor: 5 + at } });
      for (const [key, mods] of keys) d.press(key, { shiftKey: true, ...mods });
      const m = view.state.selection.main;
      return d.text().slice(m.from, m.to);
    };
    const C = [
      ["⇧⌘→ then ⇧⌘← selects the whole line", "aa bold words zz", 5, [["ArrowRight", { metaKey: true }], ["ArrowLeft", { metaKey: true }]], "aa bold words zz"],
      ["⇧⌘← then ⇧⌘→ selects the whole line", "aa bold words zz", 5, [["ArrowLeft", { metaKey: true }], ["ArrowRight", { metaKey: true }]], "aa bold words zz"],
      ["⇧⌘↓ then ⇧⌘↑ selects the whole note", "aa words", 3, [["ArrowDown", { metaKey: true }], ["ArrowUp", { metaKey: true }]], "top\n\naa words\n\nend line\n"],
      ["⇧⌥↓ then ⇧⌥↑ selects the whole paragraph", "aa bold words zz", 5, [["ArrowDown", { altKey: true }], ["ArrowUp", { altKey: true }]], "aa bold words zz"],
      ["one ⇧⌘→ still selects to the line's end", "aa bold words zz", 5, [["ArrowRight", { metaKey: true }]], "ld words zz"],
      ["⇧⌥→ then ⇧⌥← still comes back to a caret", "aa bold words zz", 3, [["ArrowRight", { altKey: true }], ["ArrowLeft", { altKey: true }]], ""],
    ];
    for (const [name, text, at, keys, want] of C) r.check(`${name} (192)`, want, selected(text, at, keys));
  }

  // 193: typing over a selection that empties a construct of its text, from outside it, takes the
  // construct whole; it used to leave its markers, `Q****`. Typing over exactly its text keeps it.
  {
    const typed = (text, from, to, key) => {
      d.load(`top\n\n${text}\n\nend\n`); view.dispatch({ selection: { anchor: 5 + from, head: 5 + to } });
      if (key) d.press(key); else d.type("Q");
      return view.state.doc.line(3).text;
    };
    r.check("from plain text to a bold's inner end: the bold goes whole (193)", "Q zz", typed("aa **bold words** zz", 0, 15));
    r.check("from a bold's inner end back past its start: the same (193)", "Q zz", typed("aa **bold words** zz", 15, 0));
    r.check("over inline code's whole text from before it: the code goes (193)", "aa Q zz", typed("aa `code words` zz", 3, 14));
    r.check("over a link's whole label from before it: the link goes (193)", "aa Q zz", typed("aa [link words](https://x.com) zz", 3, 14));
    r.check("over exactly a bold's text: the bold stays, holding the new text (193)", "aa **Q** zz", typed("aa **bold words** zz", 5, 15));
    r.check("from inline code's inner start to the line's end: the code stays, holding the new text (193)", "aa `Q`", typed("aa `code words` zz", 4, 18));
    r.check("over a bold italic's whole text from before it: both go (201)", "Q zz", typed("aa ***both words*** zz", 16, 0));
    r.check("…and ⌫ there too (201)", " zz", typed("aa ***both words*** zz", 16, 0, "Backspace"));
    r.check("a bold that goes whole leaves its link no leading space (201, 177)", "aa [link](https://x.com) zz", typed("aa [in **bold** link](https://x.com) zz", 4, 13, "Backspace"));
  }

  // 194: typing over (or deleting) a selection that takes whole lines and ends at a block's text
  // start keeps that block: its marker is not a character anyone selected (151). Starting partway
  // into a line, the lines still merge into the first one.
  {
    const typed = (text, from, to, key) => {
      d.load(text); view.dispatch({ selection: { anchor: from, head: to } });
      if (key) d.press(key); else d.type("Q");
      return d.text().trimEnd().replace(/\n/g, "⏎");
    };
    const B = [["## ", "heading"], ["> ", "quote"], ["- ", "list item"], ["- [ ] ", "task"], ["1. ", "numbered item"]];
    for (const [mark, name] of B) {
      const text = `top line\n\n${mark}Head words\n`;
      r.check(`typing over whole lines up to a ${name}'s text start keeps the ${name} (194)`, `${mark}QHead words`, typed(text, 0, 10 + mark.length));
    }
    r.check("…and ⌫ there keeps it too (194)", "## Head words", typed("top line\n\n## Head words\n", 0, 13, "Backspace"));
    r.check("from partway into a line, the lines merge into the first (194)", "top Qitem", typed("top line\n\n- item\n", 4, 12));
    // 199: the list counts from the block that was kept, not from the edit before it was kept.
    r.check("typing over the lines above a numbered item numbers it 1 (199)", "1. Qtwo", typed("para\n\n1. one\n2. two\n", 0, 16));
    r.check("…selected from below too (199)", "1. Qtwo", typed("para\n\n1. one\n2. two\n", 16, 0));
    r.check("…and ⌫ there too (199)", "1. two", typed("para\n\n1. one\n2. two\n", 0, 16, "Backspace"));
  }

  // 195: Home and End are ⌘← and ⌘→ (Cole kept them to the line's edges, 2026-10-18): the row's
  // edge on a wrapped line, outside a construct, after a block's marker, ⇧ forms too.
  {
    const LONG = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november oscar papa quebec romeo";
    const FIXTURES = ["aa **bold words** zz", "**bold words** zz", "aa `code words` zz", "## Head words", "- item one\n- Item words",
      `${LONG} **${LONG}** ${LONG}`];
    const outcome = (source, at, key, mods) => {
      d.load(source); view.dispatch({ selection: { anchor: at } });
      d.press(key, mods);
      const m = view.state.selection.main;
      return `${d.text()}|${m.anchor}|${m.head}`;
    };
    for (const [key, twin] of [["Home", "ArrowLeft"], ["End", "ArrowRight"]]) {
      for (const shift of [false, true]) {
        const misses = [];
        for (const text of FIXTURES) {
          const source = `top\n\n${text}\n\nend\n`;
          for (let at = 5; at <= 5 + text.length; at += text.length > 60 ? 9 : 2) {
            if (outcome(source, at, key, { shiftKey: shift }) !== outcome(source, at, twin, { shiftKey: shift, metaKey: true })) misses.push(`${JSON.stringify(text.slice(0, 12))}@${at - 5}`);
          }
        }
        r.check(`${shift ? "⇧" : ""}${key} ends where ${shift ? "⇧" : ""}⌘${twin === "ArrowLeft" ? "←" : "→"} does, from every other place (195)`, 0, misses.length, misses.slice(0, 4).join(" "));
      }
    }
  }

  // 200: a vertical step over a line that is not a place keeps the goal it started from, so a ⇧↑
  // then a ⇧↓ (and ↑ ↓) comes back to where it began, in a proportional font as well.
  {
    const trip = (source, at, keys) => {
      d.load(source); view.dispatch({ selection: { anchor: at } });
      for (const [key, shiftKey] of keys) d.press(key, { shiftKey });
      const m = view.state.selection.main;
      return `${m.anchor}|${m.head}`;
    };
    const PP = "gesture sweep n77\n\nfirst para words\n\nsecond para words\n\nend line";
    const H2 = "gesture sweep n46\n\n## Head words\n\nend line";
    r.check("⇧↑ ⇧↓ over a paragraph break comes back to a caret where it began (200)", "43|43", trip(PP, 43, [["ArrowUp", true], ["ArrowDown", true]]));
    r.check("…⇧↓ ⇧↑ too (200)", "35|35", trip(PP, 35, [["ArrowDown", true], ["ArrowUp", true]]));
    r.check("…↑ ↓ too (200)", "43|43", trip(PP, 43, [["ArrowUp", false], ["ArrowDown", false]]));
    r.check("…from a heading (200)", "29|29", trip(H2, 29, [["ArrowUp", true], ["ArrowDown", true]]));
    r.check("…and back up to it (200)", "29|29", trip(H2, 29, [["ArrowDown", true], ["ArrowUp", true]]));
    const TAIL = "gesture sweep n2\n\naa **bold words**\n\nend line";
    r.check("…from the start of a line that ends in a bold (200)", "18|18", trip(TAIL, 18, [["ArrowDown", true], ["ArrowUp", true]]));
    const QUOTE = "gesture sweep n52\n\n> Aside words\n\nend line";
    const NEST = "gesture sweep n64\n\n- top item\n  - mid item\n    - low item\n- next top\n\nend line";
    r.check("…through a shorter line, from the longer one's end (200)", "32|32", trip(QUOTE, 32, [["ArrowDown", true], ["ArrowUp", true]]));
    r.check("…through a deeper item, from a list item's text start (200)", "34|34", trip(NEST, 34, [["ArrowDown", true], ["ArrowUp", true]]));
    r.check("…and back down to an outer item (200)", "60|60", trip(NEST, 60, [["ArrowUp", true], ["ArrowDown", true]]));
    const BOLD = "gesture sweep n0\n\naa **bold words** zz\n\nend line";
    r.check("…from inside a bold, revealed on the way out and not on the way back (200)", "25|25", trip(BOLD, 25, [["ArrowUp", true], ["ArrowDown", true]]));
    r.check("…⇧↓ ⇧↑ from inside it too (200)", "25|25", trip(BOLD, 25, [["ArrowDown", true], ["ArrowUp", true]]));
  }

  // 171: ⏎ and ⇧⏎ inside an inline construct close it and open it again on the new line, as
  // Typora does; at its inner edge they step outside it first, so nothing is split.
  const enterIn = (text, needle, offset, keys = {}) => {
    d.load(`top\n\n${text}\n\nPARA\n`); d.at(needle, offset);
    d.press("Enter", keys);
    const lines = d.text().split("\n").slice(2, -3);
    d.type("Q");
    return [lines.join("⏎"), view.state.doc.lineAt(head()).text];
  };
  const SPLITS = [
    ["bold, mid-word", "aa **bold words** zz", "bold", 2, {}, "aa **bo**⏎⏎**ld words** zz", "**Qld words** zz"],
    ["bold, ⇧⏎", "aa **bold words** zz", "bold", 2, { shiftKey: true }, "aa **bo**⏎**ld words** zz", "**Qld words** zz"],
    ["bold, between words: the space goes, so both halves stay bold", "aa **bold words** zz", " words", 0, {}, "aa **bold**⏎⏎**words** zz", "**Qwords** zz"],
    ["bold, at its inner end", "aa **bold words** zz", "words", 5, {}, "aa **bold words**⏎⏎ zz", "Q zz"],
    ["bold, at its inner start at the line start", "**bold words** zz", "bold", 0, {}, "⏎**bold words** zz", "**Qbold words** zz"],
    ["italic", "aa *slant words* zz", "slant", 2, {}, "aa *sl*⏎⏎*ant words* zz", "*Qant words* zz"],
    ["strike", "aa ~~gone words~~ zz", "gone", 2, {}, "aa ~~go~~⏎⏎~~ne words~~ zz", "~~Qne words~~ zz"],
    ["highlight", "aa ==mark words== zz", "mark", 2, {}, "aa ==ma==⏎⏎==rk words== zz", "==Qrk words== zz"],
    ["underline", "aa <u>under words</u> zz", "under", 2, {}, "aa <u>un</u>⏎⏎<u>der words</u> zz", "<u>Qder words</u> zz"],
    ["inline code", "aa `code words` zz", "code", 2, {}, "aa `co`⏎⏎`de words` zz", "`Qde words` zz"],
    ["link label", "aa [link words](https://x.com) zz", "link", 2, {}, "aa [li](https://x.com)⏎⏎[nk words](https://x.com) zz", "[Qnk words](https://x.com) zz"],
    ["italic inside bold", "aa **bold *slant* x** zz", "slant", 2, {}, "aa **bold *sl***⏎⏎***ant* x** zz", "***Qant* x** zz"],
    ["in a list item", "- aa **bold words** zz", "bold", 2, {}, "- aa **bo**⏎- **ld words** zz", "- **Qld words** zz"],
  ];
  for (const [name, text, needle, offset, keys, want, caretLine] of SPLITS) {
    const [got, line] = enterIn(text, needle, offset, keys);
    r.check(`${name}: ⏎ closes and reopens the construct (171)`, want, got);
    r.check(`${name}: …and the caret lands inside the reopened half`, caretLine, line);
  }
  d.load("top\n\naa **bold words** zz\n\nPARA\n"); d.at("bold", 2);
  d.press("Enter");
  d.content.dispatchEvent(new KeyboardEvent("keydown", { key: "z", code: "KeyZ", keyCode: 90, metaKey: true, bubbles: true, cancelable: true }));
  r.check("one ⌘Z takes the whole split back (171)", "top\n\naa **bold words** zz\n\nPARA\n", d.text());
  // 173: the column ↑ and ↓ carry over a break counts what is drawn, not the hidden markers.
  for (const [name, open, close, word] of STYLED) {
    const construct = `${open}${word} words${close}`;
    d.load(`top\n\naa ${construct} zz\n\naa ${word} words zz plain\n\nPARA\n`);
    d.at(`${word} words zz plain`, 2);
    d.press("ArrowUp");
    const from = d.text().indexOf(construct);
    r.check(`${name}: ↑ from a plain line lands where it aimed in the styled word (173)`, from + open.length + 2, head());
  }
  for (const [name, block] of [["heading", "## Head words"], ["bullet", "- Head words"], ["quote", "> Head words"]]) {
    d.load(`top line\n\n${block}\n\nend line\n`); d.at("Head");
    d.press("ArrowUp");
    r.check(`${name}: ↑ from the text start lands at the start of the line above (173)`, 0, head());
    if (name === "quote") continue; // ↓ from a quote moves by pixels and matches Typora already
    d.load(`top line\n\n${block}\n\nend line\n`); d.at("Head");
    d.press("ArrowDown");
    r.check(`${name}: ↓ from the text start lands at the start of the line below (173)`, d.text().indexOf("end line"), head());
  }

  // 174: ⌥↑ and ⌥↓, and ⌃⌘↑ and ⌃⌘↓, move the block the caret is in; ⇧⌥↑ and ⇧⌥↓ select to its edge.
  const moved = (text, needle, key, mods) => { d.load(text); d.at(needle, 2); d.press(key, mods); return [d.text(), head() - d.text().indexOf(needle)]; };
  const P3 = "top\n\nfirst para words\n\nsecond para words\n\nend line\n";
  const [upText, upAt] = moved(P3, "second", "ArrowUp", { altKey: true });
  r.check("⌥↑ swaps a paragraph with the one above, gap kept (174)", "top\n\nsecond para words\n\nfirst para words\n\nend line\n", upText);
  r.check("…and the caret moves with it", 2, upAt);
  r.check("⌥↓ swaps it with the one below (174)", "top\n\nfirst para words\n\nend line\n\nsecond para words\n", moved(P3, "second", "ArrowDown", { altKey: true })[0]);
  const L3 = "- first item\n- second item\n- third item\n\nPARA\n";
  r.check("⌥↑ moves a list item above its sibling (174)", "- second item\n- first item\n- third item\n\nPARA\n", moved(L3, "second", "ArrowUp", { altKey: true })[0]);
  r.check("⌃⌘↑ does the same (174, the key fixed by 39)", "- second item\n- first item\n- third item\n\nPARA\n", moved(L3, "second", "ArrowUp", { ctrlKey: true, metaKey: true })[0]);
  r.check("⌃⌘↓ moves it down", "- first item\n- third item\n- second item\n\nPARA\n", moved(L3, "second", "ArrowDown", { ctrlKey: true, metaKey: true })[0]);
  r.check("⌥↑ on a list's first item does nothing (174)", L3, moved(L3, "first", "ArrowUp", { altKey: true })[0]);
  r.check("a numbered item moves and the list renumbers (174)", "1. two\n2. one\n\nPARA\n", moved("1. one\n2. two\n\nPARA\n", "two", "ArrowUp", { altKey: true })[0]);
  d.load(P3); d.at("second para words", 9);
  d.press("ArrowUp", { altKey: true, shiftKey: true });
  r.check("⇧⌥↑ selects to the paragraph's start and writes nothing (174)", "second pa", selected());
  d.load(P3); d.at("second para words", 9);
  d.press("ArrowDown", { altKey: true, shiftKey: true });
  r.check("⇧⌥↓ selects to its end (174)", "ra words", selected());
  d.load(P3); d.at("second para words", 9);
  d.press("ArrowUp", { altKey: true, metaKey: true });
  r.check("⌘⌥↑ does nothing (174)", P3, d.text());
  r.check("…and adds no second caret", 1, view.state.selection.ranges.length);

  // 175: a code block can always be left by ↑ or ↓: a line is opened where there is none.
  const leave = (text, needle, offset, key) => { d.load(text); d.at(needle, offset); d.press(key); d.type("Q"); return d.text(); };
  r.check("↓ on the last line of a block that ends the note opens a line below it (175)", "top\n\n```\ncode\n```\n\nQ",
    leave("top\n\n```\ncode\n```", "code", 4, "ArrowDown"));
  r.check("…and so does → at the end of that line", "top\n\n```\ncode\n```\n\nQ", leave("top\n\n```\ncode\n```", "code", 4, "ArrowRight"));
  r.check("↑ on the first line of a block that starts the note opens a line above it (175)", "Q\n\n```\ncode\n```\n\nend\n",
    leave("```\ncode\n```\n\nend\n", "code", 0, "ArrowUp"));
  r.check("…and so does ← at the start of that line", "Q\n\n```\ncode\n```\n\nend\n", leave("```\ncode\n```\n\nend\n", "code", 0, "ArrowLeft"));
  const TWO = "top\n\n```\nfirst\n```\n\n```\nsecond\n```\n\nend\n";
  r.check("↓ from one block opens a line before the block right under it (175)", "top\n\n```\nfirst\n```\n\nQ\n\n```\nsecond\n```\n\nend\n",
    leave(TWO, "first", 5, "ArrowDown"));
  r.check("↑ from the lower block opens the same line (175)", "top\n\n```\nfirst\n```\n\nQ\n\n```\nsecond\n```\n\nend\n",
    leave(TWO, "second", 0, "ArrowUp"));
  r.check("↓ from a block with a paragraph under it just moves there (175)", "top\n\n```\ncode\n```\n\nQend\n",
    leave("top\n\n```\ncode\n```\n\nend\n", "code", 0, "ArrowDown"));

  // 172: ⌦ at a paragraph's end takes the whole break, as ⌫ does from below.
  const forward = (text, needle, keys = {}) => { d.load(text); d.at(needle, needle.length); d.press("Delete", keys); return d.text(); };
  r.check("⌦ at a paragraph's end joins the next one (172)", "top\n\nfirst para wordssecond para words\n\nPARA\n", forward(PARAS, "first para words"));
  r.check("…and so does ⌥⌦", "top\n\nfirst para wordssecond para words\n\nPARA\n", forward(PARAS, "first para words", { altKey: true }));
  r.check("⌦ above a rule deletes the rule, and nothing becomes a heading (172)", "para above\n\npara below\n",
    forward("para above\n\n---\n\npara below\n", "para above"));
  r.check("⌦ above a code block does nothing (172)", "para\n\n```\ncode\n```\n", forward("para\n\n```\ncode\n```\n", "para"));
  r.check("⌦ above a heading joins its text, not its hashes (172)", "paraHead\n", forward("para\n\n## Head\n", "para"));

  d.load("top\n\n```\naa **bold** zz\n```\n\nPARA\n"); d.at("bold", 2);
  d.press("Enter");
  r.check("⏎ in a code block writes a newline and nothing else (171)", "top\n\n```\naa **bo\nld** zz\n```\n\nPARA\n", d.text());

  // 177: a construct's markers are not a stop and not a character. Arrows pass the place between a
  // marker and its text, and no key takes one marker of a pair.
  const on = (construct, needle, offset, key, mods = {}) => {
    d.load(`top\n\naa ${construct} zz\n\nPARA\n`); d.at(needle, offset);
    d.press(key, mods);
    d.type("Q");
    return view.state.doc.line(3).text;
  };
  const edited = (construct, needle, offset, key, mods = {}) => {
    d.load(`top\n\naa ${construct} zz\n\nPARA\n`); d.at(needle, offset);
    d.press(key, mods);
    return view.state.doc.line(3).text;
  };
  for (const [name, open, close, word] of STYLED) {
    const construct = `${open}${word} words${close}`;
    const tail = ` words${close} zz`;
    const outer = `${construct} zz`;
    r.check(`${name}: → from before it lands after its first letter (177)`,
      `aa ${open}${word[0]}Q${word.slice(1)}${tail}`, on(construct, outer, 0, "ArrowRight"));
    r.check(`${name}: ← from after its first letter lands before it (177)`,
      `aa Q${construct} zz`, on(construct, `${word} words`, 1, "ArrowLeft"));
    r.check(`${name}: → from before its last letter lands after it (177)`,
      `aa ${construct}Q zz`, on(construct, ` zz`, -close.length - 1, "ArrowRight"));
    r.check(`${name}: ← from after it lands before its last letter (177)`,
      `aa ${open}${word} wordQs${close} zz`, on(construct, " zz", 0, "ArrowLeft"));
    r.check(`${name}: ⌥→ from before it lands after its first word (177)`,
      `aa ${open}${word}Q${tail}`, on(construct, outer, 0, "ArrowRight", { altKey: true }));
    r.check(`${name}: ⌥← from inside its first word lands before it (177)`,
      `aa Q${construct} zz`, on(construct, `${word} words`, 2, "ArrowLeft", { altKey: true }));
    r.check(`${name}: ⌥→ from inside its last word lands after it (177)`,
      `aa ${construct}Q zz`, on(construct, "words", 2, "ArrowRight", { altKey: true }));
    r.check(`${name}: ⇧→ from before it, typed over, keeps both markers (177)`,
      `aa ${open}Q${word.slice(1)}${tail}`, on(construct, outer, 0, "ArrowRight", { shiftKey: true }));
    r.check(`${name}: ⇧⌥→ from before it, typed over, keeps both markers (177)`,
      `aa ${open}Q${tail}`, on(construct, outer, 0, "ArrowRight", { shiftKey: true, altKey: true }));
    r.check(`${name}: ⇧⌘→ from inside, typed over, keeps the closing marker (177)`,
      `aa ${open}${word.slice(0, 2)}Q${close}`, on(construct, word, 2, "ArrowRight", { shiftKey: true, metaKey: true }));
    r.check(`${name}: ⌦ before it takes its first letter, not its marker (177)`,
      `aa ${open}${word.slice(1)}${tail}`, edited(construct, outer, 0, "Delete"));
    r.check(`${name}: ⌫ after it takes its last letter, not its marker (177)`,
      `aa ${open}${word} word${close} zz`, edited(construct, " zz", 0, "Backspace"));
    r.check(`${name}: ⌥⌦ before it takes its first word and the space after it (177)`,
      `aa ${open}words${close} zz`, edited(construct, outer, 0, "Delete", { altKey: true }));
    r.check(`${name}: ⌥⌫ after it takes its last word and the space before it (177)`,
      `aa ${open}${word}${close} zz`, edited(construct, " zz", 0, "Backspace", { altKey: true }));
    r.check(`${name}: ⌫ just inside its opening marker takes the space before it (177)`,
      `aa${construct} zz`, edited(construct, `${word} words`, 0, "Backspace"));
  }
  r.check("⌦ before a one-letter construct takes the construct whole (177)", "aa  zz", edited("**b**", "**b**", 0, "Delete"));
  r.check("⌫ after a one-letter construct takes the construct whole (177)", "aa  zz", edited("**b**", " zz", 0, "Backspace"));
  r.check("⌥⌫ after a construct takes all of it, markers too (177)", "aa  zz", edited("**bold**", " zz", 0, "Backspace", { altKey: true }));
  r.check("⌫ just inside a marker at the line start joins the paragraph above (177)", "top**bold words** zz",
    (() => { d.load("top\n\n**bold words** zz\n\nPARA\n"); d.at("bold"); d.press("Backspace"); return view.state.doc.line(1).text; })());
  r.check("⌦ just inside a closing marker at the line end joins the paragraph below (177)", "aa **bold words**PARA",
    (() => { d.load("top\n\naa **bold words**\n\nPARA\n"); d.at("words", 5); d.press("Delete"); return view.state.doc.line(3).text; })());
  d.load("top\n\naa **bold words** zz\n\nPARA\n"); d.at("aa ", 1);
  view.dispatch({ selection: { anchor: d.text().indexOf("aa "), head: d.text().indexOf("bold") + 1 } });
  d.press("Backspace");
  r.check("⌫ over a selection that takes one marker leaves the other's pair whole (177)", "**old words** zz", view.state.doc.line(3).text);
  d.load("top\n\naa **bold** and **next** zz\n\nPARA\n");
  view.dispatch({ selection: { anchor: d.text().indexOf("bold") + 2, head: d.text().indexOf("next") + 2 } });
  d.type("Q");
  r.check("typing over a selection across two of the same construct joins them (177)", "aa **boQxt** zz", view.state.doc.line(3).text);
  d.load("top\n\naa ***both*** zz\n\nPARA\n"); d.at("***both", 0);
  d.press("ArrowRight"); d.type("Q");
  r.check("→ before two nested constructs passes both openings (177)", "aa ***bQoth*** zz", view.state.doc.line(3).text);
  d.load("top\n\naa **bold *slant* x** zz\n\nPARA\n"); d.at("slant", 2);
  d.press("Backspace", { altKey: true });
  r.check("⌥⌫ inside a nested construct stops at its own text (177)", "aa **bold *ant* x** zz", view.state.doc.line(3).text);

  // 178: ⏎ at a heading's text start pushes the heading down whole, and the caret stays with it.
  for (const [name, mark] of [["h1", "# "], ["h2", "## "], ["h3", "### "]]) {
    d.load(`top\n\n${mark}Head words\n\nPARA\n`); d.at("Head");
    d.press("Enter"); d.type("Q");
    r.check(`${name}: ⏎ at its text start opens a line above it (178)`, `top\n\n\n\n${mark}QHead words\n\nPARA\n`, d.text());
  }
  d.load("## Head words\n\nPARA\n"); d.at("Head");
  d.press("Enter"); d.type("Q");
  r.check("⏎ at the start of a heading that starts the note opens a line above it (178)", "\n\n## QHead words\n\nPARA\n", d.text());
  d.load("top\n\n## Head words\n\nPARA\n"); d.at("Head");
  d.press("Enter"); d.press("ArrowUp"); d.type("Z");
  r.check("…and ↑ from the heading reaches a line above it, leaving the heading whole (178)", true,
    d.text().includes("Z\n## Head words\n") || d.text().includes("Z\n\n## Head words\n"), JSON.stringify(d.text()));
  d.load("top\n\n## Head words\n\nPARA\n"); d.at(" words");
  d.press("Enter"); d.type("Q");
  r.check("⏎ in the middle of a heading still leaves the rest as a paragraph (178)", "top\n\n## Head\n\nQ words\n\nPARA\n", d.text());

  // 214: ⏎ at the start of the first paragraph opens a full paragraph above it, not an 8px strip.
  const lineEl = (n) => view.contentDOM.querySelectorAll(".cm-line")[n - 1];
  d.load("First paragraph.\n\nSecond paragraph.");
  const beforeTop = lineEl(1).getBoundingClientRect().top;
  const paraPitch = lineEl(3).getBoundingClientRect().top - beforeTop;
  d.at("First");
  d.press("Enter");
  r.check("(214) ⏎ at line 1 start opens a paragraph above it", "\n\nFirst paragraph.\n\nSecond paragraph.", d.text());
  const movedBy = lineEl(3).getBoundingClientRect().top - beforeTop;
  r.check("(214) first paragraph drops by one full paragraph pitch (within 1px)", true,
    Math.abs(movedBy - paraPitch) < 1, `movedBy=${movedBy.toFixed(1)}, pitch=${paraPitch.toFixed(1)}`);
  const topLineH = lineEl(1).getBoundingClientRect().height;
  r.check("(214) line 1 stays at full line height, never collapsed to 8px", true,
    topLineH > 16, `line1Height=${topLineH.toFixed(1)}`);
  d.press("ArrowUp");
  r.check("(214) ↑ from line 3 skips the break onto line 1", 0, view.state.selection.main.head);
  const topAfterUp = lineEl(3).getBoundingClientRect().top;
  d.type("Intro");
  r.check("(214) typing on line 1 creates a separate paragraph above", "Intro\n\nFirst paragraph.\n\nSecond paragraph.", d.text());
  r.check("(214) typing on line 1 causes zero layout shift below", true,
    Math.abs(lineEl(3).getBoundingClientRect().top - topAfterUp) < 0.5,
    `before=${topAfterUp.toFixed(1)}, after=${lineEl(3).getBoundingClientRect().top.toFixed(1)}`);
  d.load("First paragraph.");
  d.at("First");
  d.press("Enter");
  d.press("Backspace");
  r.check("(214) ⌫ at the pushed paragraph undoes the open paragraph in one press", "First paragraph.", d.text());

  // 217: ASCII arrows render as glyphs off-caret, reveal under the caret, and keep ASCII bytes.
  const arrowLine = "a -> b <- c <-> d => e <=> f\n\nother";
  d.load(arrowLine);
  d.at("other");
  const glyphs = Array.from(lineEl(1).querySelectorAll(".pane-arrow")).map((el) => el.textContent);
  r.check("(217) all five ASCII arrows render as glyphs off-caret", "→,←,↔,⇒,⇔", glyphs.join(","));
  r.check("(217) underlying buffer stays byte-for-byte ASCII", arrowLine, d.text());
  d.at("->");
  const revealedGlyphs = Array.from(lineEl(1).querySelectorAll(".pane-arrow")).map((el) => el.textContent);
  r.check("(217) touching `->` reveals it while leaving other arrows rendered", "←,↔,⇒,⇔", revealedGlyphs.join(","));
  const skipLine = "code `a -> b` and [ok](https://x.com/a->b) and x <= 5 and --> and <-- and ==>\n\nother";
  d.load(skipLine);
  d.at("other");
  r.check("(217) arrows stay literal in code, URLs, comparisons, and longer runs", 0,
    lineEl(1).querySelectorAll(".pane-arrow").length);

  // 179: ⇥ never writes spaces nobody can see. In a heading or a quote it does nothing; in code it
  // indents at the caret, to the next two-column stop.
  const tabbed = (text, needle, offset, times) => {
    d.load(text); d.at(needle, offset);
    for (let i = 0; i < times; i++) d.press("Tab");
    return d.text();
  };
  for (const [name, block] of [["heading", "## Head words"], ["quote", "> Head words"], ["paragraph", "Head words"]]) {
    const text = `top\n\n${block}\n\nPARA\n`;
    r.check(`${name}: ⇥ twice writes nothing (179)`, text, tabbed(text, "words", 2, 2));
    r.check(`${name}: ⇥ at the text start writes nothing (179)`, text, tabbed(text, "Head", 0, 1));
  }
  const CODE = "top\n\n```\ncode words\n```\n\nPARA\n";
  r.check("⇥ in a code line indents at the caret (179)", "top\n\n```\ncode   words\n```\n\nPARA\n", tabbed(CODE, "code words", 4, 1));
  r.check("…to the next two-column stop (179)", "top\n\n```\ncod e words\n```\n\nPARA\n", tabbed(CODE, "code words", 3, 1));
  r.check("⇥ at a code line's start indents it (179)", "top\n\n```\n  code words\n```\n\nPARA\n", tabbed(CODE, "code words", 0, 1));
  r.check("⇥ in a list item still nests it (108)", "- one\n  - two\n\nPARA\n", tabbed("- one\n- two\n\nPARA\n", "two", 0, 1));

  // 203: a delete never leaves a space at a text start where it does harm. Under an item with a block
  // nested below, it would move the content column past the block's indent and CommonMark would take
  // the block out; after a heading's, a quote's or a bullet's marker it is hidden with the marker, so
  // the caret cannot rest before it (amended 2026-10-23).
  const NESTED = "top\n\n1. top item\n   1. mid item\n      1. low item\n2. next top\n\nPARA\n";
  const deleted = (text, needle, offset, presses, keys = {}, sync = false) => {
    d.load(text); d.at(needle, offset);
    for (const [key, mods] of presses) d.press(key, mods ?? keys);
    // The real app's WebKit syncs a caret it cannot draw, one left inside a hidden marker span, and
    // that puts it past the span; this window never syncs (LAB, 2026-10-23). `sync` where it is hidden.
    if (sync) view.dispatch({ selection: { anchor: view.state.selection.main.head }, userEvent: "select" });
    d.type("Q");
    return d.text();
  };
  const KEPT = "top\n\n1. top item\n   1. Qitem\n      1. low item\n2. next top\n\nPARA\n";
  r.check("⌥⌦ at a nested numbered item's start takes the space after the word, and the child stays nested at 1 (203)", KEPT,
    deleted(NESTED, "mid item", 0, [["Delete", { altKey: true }]]));
  r.check("…and so does ⌥⌫ after the item's first word (203)", KEPT, deleted(NESTED, "mid item", 3, [["Backspace", { altKey: true }]]));
  r.check("…and ⌦ that takes the item's last letter of its first word (203)", KEPT,
    deleted(NESTED, "mid item", 0, [["Delete"], ["Delete"], ["Delete"]]));
  r.check("…and a selected first word, deleted (203)", KEPT,
    deleted(NESTED, "mid item", 0, [["ArrowRight", { shiftKey: true }], ["ArrowRight", { shiftKey: true }], ["ArrowRight", { shiftKey: true }], ["Backspace", {}]]));
  r.check("a bullet's child stays nested too (203)", "- top\n  - Qitem\n    - low\n\nPARA\n",
    deleted("- top\n  - mid item\n    - low\n\nPARA\n", "mid item", 0, [["Delete", { altKey: true }]], {}, true));
  r.check("a task item keeps its box and loses the space (203)", "- [ ] Qitem\n  - low\n\nPARA\n",
    deleted("- [ ] mid item\n  - low\n\nPARA\n", "mid item", 0, [["Delete", { altKey: true }]]));
  r.check("a bullet with nothing under it loses the space too: it is never drawn (203)", "- top\n- Qitem\n\nPARA\n",
    deleted("- top\n- mid item\n\nPARA\n", "mid item", 0, [["Delete", { altKey: true }]], {}, true));
  r.check("a task item keeps it: it is drawn after the box (203)", "- [ ] Q item\n\nPARA\n",
    deleted("- [ ] mid item\n\nPARA\n", "mid item", 0, [["Delete", { altKey: true }]]));
  r.check("a numbered item with nothing under it keeps it: it is drawn after the number (203)", "top\n\n1. top item\n   1. mid item\n      1. Q item\n2. next top\n\nPARA\n",
    deleted(NESTED, "low item", 0, [["Delete", { altKey: true }]]));
  r.check("a heading loses it, so the file holds what the line shows (203)", "top\n\n## Qwords\n\nPARA\n",
    deleted("top\n\n## Head words\n\nPARA\n", "Head", 0, [["Delete", { altKey: true }]], {}, true));
  r.check("…and a quote (203)", "top\n\n> Qwords\n\nPARA\n", deleted("top\n\n> Aside words\n\nPARA\n", "Aside", 0, [["Delete", { altKey: true }]], {}, true));
  r.check("a paragraph keeps it, as a text editor does (203)", "top\n\nQ item\n\nPARA\n", deleted("top\n\nmid item\n\nPARA\n", "mid", 0, [["Delete", { altKey: true }]]));
  r.check("a code line keeps its spaces: they are code (203)", "top\n\n```\nQ item\n```\n\nPARA\n",
    deleted("top\n\n```\nmid item\n```\n\nPARA\n", "mid", 0, [["Delete", { altKey: true }]]));
  r.check("a word deleted inside an item's text keeps the spaces around it (203)", "- top\n  - mid Q item\n\nPARA\n",
    deleted("- top\n  - mid big item\n\nPARA\n", "big", 0, [["Delete", { altKey: true }]]));
  d.load(NESTED); d.at("mid item", 0); d.press("Delete", { altKey: true }); d.press("z", { metaKey: true });
  r.check("⌘Z after it brings the word and the space back in one step (203)", NESTED, d.text());

  // 210: leading spaces inside a code block are drawn code indentation, never a hidden marker span.
  {
    const CODE = "```\n  let x = 1\n```\n";
    d.load(CODE);
    const lineStart = CODE.indexOf("  let");
    view.dispatch({ selection: { anchor: lineStart }, userEvent: "select" });
    r.check("caret can rest at column 0 of an indented code line (210)", lineStart, head());
    view.dispatch({ selection: { anchor: lineStart + 1 }, userEvent: "select" });
    r.check("caret can rest inside a code line's indentation (210)", lineStart + 1, head());
    view.dispatch({ selection: { anchor: lineStart, head: lineStart + 2 }, userEvent: "select" });
    r.check("selecting a code line's indentation is not collapsed as marker text (210)",
      `${lineStart}:${lineStart + 2}`, `${view.state.selection.main.from}:${view.state.selection.main.to}`);
    d.at("let", 0);
    d.press("ArrowLeft", { metaKey: true });
    r.check("⌘← on an indented code line reaches column 0 (210)", lineStart, head());
    d.at("let", 0);
    d.press("a", { ctrlKey: true });
    r.check("⌃A on an indented code line reaches column 0 (210)", lineStart, head());
    d.at("let", 0);
    d.press("ArrowLeft");
    r.check("← from a code line's text steps into its indentation (210)", lineStart + 1, head());
  }

  return r;
}

/** An input method's composition after a waiting pair — decision 208. Async: the wrap waits a microtask. */
export async function runComposition(view, doc) {
  const r = recorder("composition");
  const d = driver(view, doc);
  Object.defineProperty(view, "hasFocus", { get: () => true, configurable: true });
  const key = (k, mods) => d.content.dispatchEvent(new KeyboardEvent("keydown", {
    key: k, code: "Key" + k.toUpperCase(), keyCode: k.toUpperCase().charCodeAt(0), bubbles: true, cancelable: true, ...mods,
  }));
  const head = () => view.state.selection.main.head;

  // 208: an input method's composition is the first character too. Its letters are the IME's until
  // it commits, so the waiting pair holds through them and wraps what was composed. Composing is
  // stood in for by the view's own flag and CodeMirror's `input.type.compose` edits, as WebKit's
  // marked text arrives (`cu ti` growing, then the chosen word).
  {
    let composing = false;
    Object.defineProperty(view, "composing", { get: () => composing, configurable: true });
    Object.defineProperty(view, "compositionStarted", { get: () => composing, configurable: true });
    const compose = (from, to, insert) => view.dispatch({
      changes: { from, to, insert }, selection: { anchor: from + insert.length }, userEvent: "input.type.compose",
    });
    const end = async () => { composing = false; view.dispatch({}); await Promise.resolve(); };
    d.reset(); d.type("x"); d.press("Enter"); key("b", { metaKey: true });
    composing = true;
    // CodeMirror offers each composed change to the input handlers first; the waiting pair's took
    // the `c` as typed and wrote `**c**` (LAB, 2026-10-25).
    const taken = view.state.facet(view.constructor.inputHandler).some((h) => h(view, 3, 3, "c", () => null));
    r.check("…the composition's first letter is not taken as typed (208)", false, taken, "⌘B c (composing)");
    if (taken) { composing = false; d.reset(); d.type("x"); d.press("Enter"); key("b", { metaKey: true }); composing = true; }
    compose(3, 3, "c"); compose(3, 4, "cu");
    view.dispatch({ selection: { anchor: 5 } });   // WebKit's selection sync, mid-composition
    compose(3, 5, "cu ti"); compose(3, 8, "粗体");
    r.check("⌘B, then a composition: nothing wrapped while it composes (208)", "x\n\n粗体", d.text(), "⌘B cu ti");
    await end();
    r.check("…and the composed word is wrapped when it ends", "x\n\n**粗体**", d.text(), "⌘B 粗体");
    r.check("…with the caret before the closing marker", "x\n\n**粗体".length, head(), "⌘B 粗体");
    d.type("a");
    r.check("…and typing goes on inside the bold", "x\n\n**粗体a**", d.text(), "⌘B 粗体 a");

    d.reset(); d.type("x"); d.press("Enter"); key("b", { metaKey: true });
    composing = true;
    compose(3, 3, "n"); compose(3, 4, ""); await end();
    r.check("a composition cancelled leaves nothing written (208)", "x\n\n", d.text(), "⌘B n Esc");
    d.type("a");
    r.check("…and the pair still waits for the first character", "x\n\n**a**", d.text(), "⌘B n Esc a");

    // 209: WebKit commits (or cancels) a composition in two `input.type.compose` steps — deleting
    // the marked text, then inserting the committed word. `keepPairs` used to strip the markers on
    // step 1 whenever the construct was momentarily empty (mid-line toggles, or replacing a
    // construct's whole text).
    const twoStepCommit = async (doc, anchor, headPos, marked, word) => {
      d.load(doc);
      view.dispatch({ selection: { anchor, head: headPos } });
      composing = true;
      const start = Math.min(anchor, headPos);
      compose(start, Math.max(anchor, headPos), marked.slice(0, 1));
      compose(start + 1, start + 1, marked.slice(1));
      // Step 1: WebKit clears the marked text; step 2: inserts the committed word.
      compose(start, start + marked.length, "");
      compose(start, start, word);
      await end();
      return d.text();
    };
    r.check("mid-line ⌘B then Pinyin keeps its markers (209)", "ab**中**",
      await twoStepCommit("ab****", 4, 4, "zhong", "中"), "ab**** zhong→中");
    r.check("mid-line ⌘I then Pinyin keeps its markers (209)", "ab*中*",
      await twoStepCommit("ab**", 3, 3, "zhong", "中"), "ab** zhong→中");
    r.check("mid-line ⇧⌘S then Pinyin keeps its markers (209)", "ab~~中~~",
      await twoStepCommit("ab~~~~", 4, 4, "zhong", "中"), "ab~~~~ zhong→中");
    r.check("mid-line ⌘E then Pinyin keeps its markers (209)", "ab`中`",
      await twoStepCommit("ab``", 3, 3, "zhong", "中"), "ab`` zhong→中");
    r.check("mid-line ⇧⌘M then Pinyin keeps its markers (209)", "ab==中==",
      await twoStepCommit("ab====", 4, 4, "zhong", "中"), "ab==== zhong→中");
    r.check("mid-line ⌘U then Pinyin keeps its markers (209)", "ab<u>中</u>",
      await twoStepCommit("ab<u></u>", 5, 5, "zhong", "中"), "ab<u></u> zhong→中");
    r.check("mid-line ⌘L then Pinyin keeps its markers (209)", "ab[中]()",
      await twoStepCommit("ab[]()", 3, 3, "zhong", "中"), "ab[]() zhong→中");
    r.check("composing over selected text inside bold keeps the markers (209)", "**中**",
      await twoStepCommit("**ab**", 2, 4, "zhong", "中"), "**[ab]** zhong→中");
    r.check("composing inside bold between letters keeps both letters (209)", "**a中b**",
      await twoStepCommit("**ab**", 3, 3, "zhong", "中"), "**a|b** zhong→中");

    // Cancelling a composition inside a mid-line empty pair leaves the pair intact.
    d.load("ab****");
    view.dispatch({ selection: { anchor: 4 } });
    composing = true;
    compose(4, 4, "z"); compose(5, 5, "h"); compose(4, 6, "");
    await end();
    r.check("cancelling Pinyin inside mid-line ⌘B keeps the empty pair (209)", "ab****", d.text(), "ab**** zh Esc");

    delete view.composing; delete view.compositionStarted;
  }

  return r;
}

/** A plain first line stays plain (276), Chinese beside English (277), and long things folded (278). */
export function runPageText(view, doc) {
  const r = recorder("page text");
  const d = driver(view, doc);
  const i = inspector(view, doc);
  Object.defineProperty(view, "hasFocus", { get: () => true, configurable: true });
  const css = (n) => getComputedStyle(i.lineEl(n));
  const between = (n, m) => round(i.lineEl(m).getBoundingClientRect().top + parseFloat(css(m).paddingTop) - i.lineEl(n).getBoundingClientRect().bottom);
  const show = (text) => { d.load(text + "\n\nPARA\n"); d.at("PARA"); };

  // (276) A style shows only where its format was typed: a plain first line is drawn like the one under it.
  const look = (n) => [css(n).fontFamily, css(n).fontSize, css(n).fontWeight, css(n).lineHeight].join(" ");
  for (const [name, text, second] of [["two lines", "buy milk\ncall mom", 2], ["two paragraphs", "Call with Dana\n\nMove the review", 3], ["Chinese", "周四的评审\n带上电脑", 2]]) {
    show(text);
    r.check(`(276) ${name}: the first is drawn like the second`, look(second), look(1));
  }
  show("buy milk\ncall mom");
  r.check("(276) and nothing is set between two lines", 0, between(1, 2));
  show("# Call\nx");
  r.check("(276) a typed heading is a heading", true, look(1) !== look(2));

  // (277) A little air where Chinese meets Latin, drawn and never written.
  const width = (n, word) => { const t = i.lineEl(n); const w = doc.createTreeWalker(t, NodeFilter.SHOW_TEXT); let node; const range = doc.createRange();
    while ((node = w.nextNode())) { const at = node.data.indexOf(word); if (at >= 0) { range.setStart(node, at); range.setEnd(node, at + word.length); return range.getBoundingClientRect().width; } } return 0; };
  if (CSS.supports("text-autospace", "normal")) {
    show("PAD\n\n和Dana过 `和Dana过`\n\n```\n和Dana过\n```");
    r.check("(277) Chinese and Latin stand apart", "normal", css(3).textAutospace);
    r.check("(277) but not in a code block", "no-autospace", css(6).textAutospace);
    r.check("(277) nor in inline code", "no-autospace", getComputedStyle(i.lineEl(3).querySelector(".pane-code")).textAutospace);
  }
  show("PAD\n\nplain\n\n是*重点 word*的\n\n> 是*重点*的");
  const dotted = [...i.lineEl(5).querySelectorAll(".pane-em-cjk")];
  r.check("(277) each Chinese character in emphasis is dotted, not slanted", "重 normal, 点 normal", dotted.map((el) => `${el.textContent} ${getComputedStyle(el).fontStyle}`).join(", "));
  r.check("(277) by a dot in its own width", "100% 4px", dotted[0] && getComputedStyle(dotted[0]).backgroundSize);
  r.check("(277) and the English in it is still slanted", "italic", getComputedStyle(i.lineEl(5).querySelector(".pane-em")).fontStyle);
  r.check("(277) the dots do not make the line taller", i.height(3), i.height(5));
  r.check("(277) nor in a quote", 22, i.height(7));

  // (278) A bare link shows its site and last part, and opens where it is clicked or typed.
  const URL = "https://www.example.com/reservations/2026/kyoto/station-hotel?ref=a&lang=en";
  const shown = (n = 3) => i.visibleText(n);
  const folded = "Booked: example.com/…/station-hotel and paid";
  show(`PAD\n\nBooked: ${URL} and paid`);
  r.check("(278) a bare link is folded", folded, shown());
  r.check("(278) the file has all of it", true, d.text().includes(URL));
  const at = d.text().indexOf(URL);
  const place = (pos, userEvent) => view.dispatch({ selection: { anchor: pos }, userEvent });
  const tall = i.height(3);
  for (const pos of [at, at + 14, at + URL.length]) { place(pos, "select"); r.check(`(278) a caret passing ${pos - at} opens nothing`, `${folded} ${tall}`, `${shown()} ${i.height(3)}`); }
  const word = ([...i.lineEl(3).querySelectorAll(".pane-link")].pop() ?? i.lineEl(3)).getBoundingClientRect();
  const mouse = (type, target) => target.dispatchEvent(new MouseEvent(type, { bubbles: true, cancelable: true, button: 0, buttons: type === "mouseup" ? 0 : 1, detail: 1, clientX: word.left + word.width / 2, clientY: word.top + word.height / 2 }));
  mouse("mousedown", i.lineEl(3));
  r.check("(278) it holds still while the button is down", folded, shown());
  mouse("mouseup", doc);
  r.check("(278) a click opens it whole", `Booked: ${URL} and paid`, shown());
  place(at + 30, "select");
  r.check("(278) it stays open while the caret is in it", `Booked: ${URL} and paid`, shown());
  d.at("PARA");
  r.check("(278) and folds when the caret leaves", folded, shown());
  place(at + URL.length, "select");
  d.press("Backspace");
  r.check("(278) ⌫ at its end takes one character, in the open", `Booked: ${URL.slice(0, -1)} and paid`, shown());
  d.reset(); d.type("see https://x.com/a/b/file.");
  r.check("(278) one being typed is whole", "see https://x.com/a/b/file.", shown(1));
  d.type("txt ");
  r.check("(278) and folds at the space", "see x.com/…/file.txt ", shown(1));
  show("PAD\n\n<https://x.com/a/b/c>\n\nwww.x.com/a\n\na@b.com\n\n[r]: https://x.com/a/b\n\n[w](https://x.com/a/b)");
  r.check("(278) an angle link, a www one, an address, a definition, a label", "x.com/…/c · x.com/a · a@b.com · [r] https://x.com/a/b · w",
    [3, 5, 7, 9, 11].map(shown).join(" · "));

  // (278) A wrapped line of code hangs, so the next command is seen to start.
  show("PAD\n\n```\n" + "word ".repeat(40).trim() + "\nnext\n```");
  const rows = () => { const range = doc.createRange(); range.selectNodeContents(i.lineEl(4)); return [...range.getClientRects()].filter((b) => b.width > 1).map((b) => round(b.left)); };
  const lefts = rows();
  r.check("(278) a wrapped row of code starts 14 px in", 14, round(lefts[1] - lefts[0]));
  r.check("(278) and a line of code where it did", i.wordEdge(5, "next"), lefts[0]);
  return r;
}

/**
 * The pane asks for no more room for the blank line the caret stands on than for any other (40, 275). First of the
 * sections: the page waits for a frame to say its height, the probe's window paints none, and one wait is never repeated.
 */
export async function runAskedHeight(view) {
  const r = recorder("asked height");
  Object.defineProperty(view, "hasFocus", { get: () => true, configurable: true });
  const frames = window.requestAnimationFrame;
  window.requestAnimationFrame = (run) => setTimeout(run, 0);
  const handlers = ((window.webkit ?? (window.webkit = {})).messageHandlers ??= {});
  const app = handlers.pane;
  let height;
  handlers.pane = { postMessage: (m) => { if (m.type === "contentHeight") height = m.height; } };
  const asked = async (text, at) => {
    window.paneHost.loadNote("h.md", text, at, false);
    view.measure();
    await new Promise((done) => setTimeout(done, 80));
    return height ?? `nothing asked at ${at}`;
  };
  for (const [name, text] of [["at the end", "Pad.\n\npara\n"], ["under a list", "Pad.\n\n- a\n"], ["under a heading", "Pad.\n\n## h\n"]]) {
    r.check(`(275) a caret on the blank line ${name} makes the pane no taller`, await asked(text, 0), await asked(text, text.length));
  }
  // (281) The note is as tall with the caret there, or its first line would go up under the title bar.
  for (const [name, text] of [["text", "Pad.\n\npara\n"], ["a list", "Pad.\n\n- a\n"]]) {
    const tall = (at) => { window.paneHost.loadNote("h.md", text, at, false); view.measure(); return round(view.contentHeight); };
    r.check(`(281) opening the last blank line, under ${name}, makes the note no taller`, tall(0), tall(text.length));
    r.check("(281) and the line is a full one", 22, round(view.lineBlockAt(text.length).height));
  }
  // (281) The note has the room it asked for: the pane's edges are not counted as part of it.
  const rest = await asked("Pad.\n\npara\n", 0);
  const pane = document.querySelector(".pane");
  r.check("(281) a pane as tall as was asked has nothing to scroll", Math.ceil(view.contentHeight), rest - (pane.offsetHeight - document.querySelector(".pane__content").clientHeight));
  await asked("", 0); // the last wait has to end before the frames stop again
  window.requestAnimationFrame = frames;
  handlers.pane = app;
  return r;
}

/**
 * The window follows the note a few frames late, and the text must stay where it is until it has (282). The page is given
 * a window that answers as the real one does, 60 ms after it is asked, and is read on every frame between.
 */
export async function runGrowth(view, doc) {
  const r = recorder("growth");
  const d = driver(view, doc);
  Object.defineProperty(view, "hasFocus", { get: () => true, configurable: true });
  const frames = window.requestAnimationFrame;
  // A hidden window's timers slow to one a second after a few, and its messages do not.
  const turns = new MessageChannel();
  const due = [];
  turns.port1.onmessage = () => {
    for (const job of due.splice(0)) performance.now() >= job.at ? job.run() : due.push(job);
    if (due.length) turns.port2.postMessage(0);
  };
  const after = (ms, run) => { due.push({ at: performance.now() + ms, run }); if (due.length === 1) turns.port2.postMessage(0); return due.length; };
  window.requestAnimationFrame = (run) => after(8, run);
  const handlers = ((window.webkit ?? (window.webkit = {})).messageHandlers ??= {});
  const app = handlers.pane;
  const pane = document.querySelector(".pane");
  const wait = (ms) => new Promise((done) => after(ms, done));
  let most = 600;
  handlers.pane = { postMessage: (m) => { if (m.type === "contentHeight") after(60, () => { pane.style.height = `${Math.min(most, m.height)}px`; }); } };
  let moved = 0;
  // What a frame would paint: the page hears of a scroll first, and a hidden window has to be told.
  const look = () => {
    if (view.scrollDOM.scrollTop > 0) view.scrollDOM.dispatchEvent(new Event("scroll"));
    moved = Math.max(moved, view.scrollDOM.scrollTop);
  };
  const watch = async (ms) => { for (let t = 0; t < ms; t += 5) { look(); await wait(5); } };
  const start = async (text) => { window.paneHost.loadNote("g.md", text, text.length, false); view.measure(); await wait(200); moved = 0; };
  const last = () => { const row = doc.querySelector(".cm-line:last-child").getBoundingClientRect(); return row.bottom <= view.scrollDOM.getBoundingClientRect().bottom; };

  for (const pause of [120, 20]) {
    await start("");
    for (let n = 0; n < 5; n++) { d.type("hi"); await watch(pause); d.press("Enter"); await watch(pause); }
    await watch(200);
    r.check(`(282) short lines typed ${pause} ms apart never move the text`, 0, moved);
    r.check("(282) and the window has grown to hold them", true, last());
  }
  await start("one");
  view.dispatch({ changes: { from: 3, insert: "\n\ntwo\n\nthree\n\nfour" }, selection: { anchor: 21 }, scrollIntoView: true, userEvent: "input.paste" });
  await watch(200);
  r.check("(282) nor does a paste of a few lines", 0, moved);

  // Typed text is put in by WebKit, which scrolls to the caret itself before the editor hears of it.
  await start("hi\n\nword word word word word word word word word");
  view.contentDOM.focus();
  const text = doc.createTreeWalker(doc.querySelector(".cm-line:last-child"), NodeFilter.SHOW_TEXT).nextNode();
  window.getSelection().collapse(text, text.length);
  await wait(50);
  view.scrollDOM.scrollTop = 0;
  moved = 0;
  const rows = () => Math.round(view.contentHeight);
  const before = rows();
  for (const word of [" word", " word", " word", " word", " word"]) {
    view.contentDOM.dispatchEvent(new InputEvent("beforeinput", { inputType: "insertText", data: word, bubbles: true })); // a key sends it, execCommand does not
    doc.execCommand("insertText", false, word);
    await watch(120);
  }
  r.check("(282) a line that wraps as it is typed moves nothing", "true 0", `${rows() > before} ${moved}`);

  // A window that cannot grow any more: the caret is brought back into sight, at once from the second line on.
  most = 200;
  await start("a\n\nb\n\nc");
  for (let n = 0; n < 4; n++) { d.press("Enter"); d.type("x"); await watch(200); }
  r.check("(282) at its full height the pane scrolls to the caret", "true true", `${moved > 0} ${last()}`);
  d.press("Enter"); d.type("y"); view.measure();
  r.check("(282) and does so without waiting", true, last());
  // Another note opens at its caret, with no wait.
  window.paneHost.loadNote("s.md", "a", 0, false); view.measure(); await wait(200);
  const long = "line\n\n".repeat(60) + "end";
  window.paneHost.loadNote("l.md", long, long.length, false); view.measure();
  r.check("(282) a long note opens at its caret", true, view.scrollDOM.scrollTop > 0);

  window.paneHost.loadNote("", "", 0, false); view.measure(); await wait(200);
  pane.style.height = "";
  window.requestAnimationFrame = frames;
  handlers.pane = app;
  turns.port1.close();
  return r;
}

/** Quotes and the rest drawn set (279), and the wash over the paragraph you left (280). */
export async function runSetAndPlace(view, doc) {
  const r = recorder("set and place");
  const d = driver(view, doc);
  const i = inspector(view, doc);
  Object.defineProperty(view, "hasFocus", { get: () => true, configurable: true });
  const set = (n) => [...i.lineEl(n).querySelectorAll(".pane-set")].map((el) => el.dataset.set).join("");
  const right = (n) => { const range = doc.createRange(); range.selectNodeContents(i.lineEl(n)); return round(range.getBoundingClientRect().right); };

  const plain = `"It's done" -- she said, and left... It is 3x wider.`;
  d.load(`Pad.\n\n${plain}\n\nPARA\n`); d.at("PARA");
  r.check("(279) typed plain, drawn set", "“’”—…×", set(3));
  r.check("(279) each is painted over what was typed", '"“"', getComputedStyle(i.lineEl(3).querySelector(".pane-set"), "::after").content);
  r.check("(279) the file is as typed", true, d.text().includes(plain));
  const wide = right(3);
  view.dispatch({ selection: { anchor: d.text().indexOf('done"') + 4 } });
  r.check("(279) the caret beside one shows it plain", "“’—…×", set(3));
  r.check("(279) and the line is as wide", wide, right(3));
  d.load("Pad.\n\n> one -- two\n\nPARA\n"); d.at("PARA");
  const dashed = right(3);
  view.dispatch({ selection: { anchor: d.text().indexOf("--") + 1 } });
  r.check("(279) nor does a dash move a quote", `${dashed} `, `${right(3)} ${set(3)}`);
  d.load("Pad.\n\n`\"a\"...` [b](http://x.com/3x \"t\") <u class=\"c\">d</u> \\\"e\\\" http://x.com/it's\n\n```\n\"a\" -- 3x...\n```\n\n[r]: http://x.com \"t\"\n\nPARA\n"); d.at("PARA");
  r.check("(279) code, addresses, tags and escapes are as typed", "", set(3) + set(6) + set(9));
  d.reset(); d.type("It'");
  r.check("(279) one being typed is plain", "", set(1));
  d.type("s");
  r.check("(279) and set by the next letter", "’", set(1));
  // A word with an apostrophe never wraps at it. The last rectangle of a letter: macOS 26 gives the first letter
  // of a row the end of the row above as well.
  const split = [];
  for (let k = 1; k < 40; k++) {
    d.load(`Pad.\n\n${"a".repeat(k)} ${"word ".repeat(16)}wouldn't stay\n\nPARA\n`); d.at("PARA");
    const range = doc.createRange(); const walk = doc.createTreeWalker(i.lineEl(3), NodeFilter.SHOW_TEXT); const tops = [];
    for (let node = walk.nextNode(); node; node = walk.nextNode()) for (const word of ["wouldn", "'", "t stay"]) { const at = node.data.indexOf(word); if (at >= 0) { range.setStart(node, at); range.setEnd(node, at + 1); tops.push(Math.round([...range.getClientRects()].pop().top / 8)); } }
    if (Math.max(...tops) - Math.min(...tops) > 1) split.push(`${k}:${tops.join(",")}`);
  }
  r.check("(279) wouldn't is never split over two rows", "", split.join(" "));

  // (280)
  // The probe's window paints no frames, so what waits for one is asked for.
  const settle = async () => { view.measure(); await new Promise((done) => setTimeout(done, 60)); };
  const pane = document.querySelector(".pane__content");
  const wash = () => pane.querySelector(".pane-place");
  const box = (el) => el?.getBoundingClientRect() ?? {};
  const style = () => (wash() ? getComputedStyle(wash()) : {});
  const long = "word ".repeat(40).trim();
  for (const [name, text, word, n] of [["a paragraph of two rows", `Pad.\n\n${long}\n\nPARA`, "word", 3], ["a heading, less the gap above it", "Pad.\n\n## Head\n\nPARA", "Head", 3], ["an item", "- a\n- bee\n- c", "bee", 2], ["the last line", "Pad.\n\nPARA", "PARA", 3]]) {
    d.load(text + "\n"); d.at(word);
    const before = box(i.lineEl(n)).top;
    window.paneHost.showPlace(); await settle();
    const line = box(i.lineEl(n)); const pad = parseFloat(getComputedStyle(i.lineEl(n)).paddingTop);
    r.check(`(280) ${name}: 3 px past the text`, `${round(line.top + pad - 3)} ${round(line.bottom + 3)}`, wash() ? `${round(box(wash()).top)} ${round(box(wash()).bottom)}` : "none");
    r.check(`(280) ${name}: nothing moves`, before, box(i.lineEl(n)).top);
  }
  const scroller = { left: box(pane).left + pane.clientLeft, right: box(pane).left + pane.clientLeft + pane.clientWidth };
  r.check("(280) it is as wide as the pane", `${scroller.left} ${scroller.right}`, `${box(wash()).left} ${box(wash()).right}`);
  r.check("(280) it is behind the text", "-1", style().zIndex);
  // The Mac that runs this may have Reduce Motion on, as GitHub's does.
  const fades = matchMedia("(prefers-reduced-motion: reduce)").matches ? "1.5s pane-place-still" : "1.35s pane-place";
  r.check("(280) it holds and fades, or with Reduce Motion stays and goes", fades, `${style().animationDuration} ${style().animationName}`);
  d.load("Pad.\n\nhere\n\n" + "more\n\n".repeat(60) + "PARA\n"); d.at("here"); view.scrollDOM.scrollTop = 0;
  window.paneHost.showPlace(); await settle();
  const apart = box(wash()).top - box(i.lineEl(3)).top;
  view.scrollDOM.scrollTop = 30; view.scrollDOM.dispatchEvent(new Event("scroll"));
  r.check("(280) it scrolls with its paragraph", apart, box(wash()).top - box(i.lineEl(3)).top);
  view.scrollDOM.scrollTop = 0; await settle();
  window.paneHost.showPlace(); await settle();
  r.check("(280) coming back twice leaves one", 1, pane.querySelectorAll(".pane-place").length);
  wash()?.dispatchEvent(new Event("animationend"));
  r.check("(280) and it is gone at the end", null, wash());
  window.paneHost.showPlace(); await settle();
  window.paneHost.paneHidden();
  r.check("(280) and when the pane goes", null, wash());
  window.paneHost.showPlace(); await settle();
  window.paneHost.loadNote("other.md", "Another", 0, false); await settle();
  r.check("(280) it does not stay for the next note", null, wash());
  window.paneHost.loadNote("", "", 0, false); window.paneHost.showPlace(); await settle();
  r.check("(280) an empty note has none", null, wash());

  return r;
}

export async function run(view, bar, doc) {
  const failures = [];
  let checked = 0;
  // An instrument reports; it does not fall over. A section that throws is itself a finding, and
  // the sections after it still have to run.
  for (const suite of [runAskedHeight, runGrowth, runTypedLists, runListStructure, runListGeometry, runLineBreaks,
                       runConstructs, runDegradation, runSelectionReveal, runNoJump, runBlockEdges, runPageText, runSetAndPlace, runGestures, runComposition]) {
    try {
      const result = await suite(view, doc, bar);
      checked += result.checked;
      failures.push(...result.failures);
    } catch (error) {
      checked += 1;
      failures.push({
        case: `${suite.name} · threw`,
        want: "the section to finish",
        got: String(error && error.message ? error.message : error).slice(0, 400),
      });
    }
  }
  return { checked, failures };
}
