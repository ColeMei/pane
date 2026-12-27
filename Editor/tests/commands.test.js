/*
 * The formatting commands, every one against every shape of selection.
 *
 * This exists because the commands produced a stream of bugs that could only be found by using the
 * app — bold spanning a blank line, a list marker on a blank line, `==` written across a soft break
 * where it can never render, ⌘L never moved onto the block primitive at all. Each was reported,
 * fixed, and followed by another, because "did I finish the migration?" had no answer.
 *
 * It has one now. Eleven commands × five selection shapes, asserting the **bytes** each writes and
 * whether pressing it twice returns the note to exactly what it was. Decision 5 says what lands on
 * disk is what was typed, so bytes are the only assertion worth making here.
 *
 * Run with `Scripts/test-editor.sh`. Runs in a real WKWebView against the real parser, because the
 * browser harness cannot measure layout and a mocked tree would not catch the bugs this is for.
 */

// A fixture with one of each thing that has broken: two separate paragraphs, and a pair of lines
// that are one paragraph split with ⇧⏎.
const DOC = "para one\n\npara two\n\nsoft a\nsoft b\n";

const P1 = DOC.indexOf("para one");
const P2 = DOC.indexOf("para two");
const SA = DOC.indexOf("soft a");
const END = DOC.length - 1;

const SHAPES = {
  "one word": [P1, P1 + 4],
  "one paragraph": [P1, P1 + 8],
  "two paragraphs": [P1, P2 + 8],
  "soft-break pair": [SA, END],
  everything: [P1, END],
};

const COMMANDS = [
  "Bold", "Italic", "Strikethrough", "Underline", "Highlight",
  "Inline code", "Link", "Quote", "Numbered list", "Bulleted list", "Task list",
];

/**
 * ⌘L is the one command that deliberately does not round-trip: it parks the caret in the empty
 * `()` so a URL can be pasted, so a second press has a caret rather than a selection. Selecting an
 * existing link still removes it.
 */
const NOT_REVERSIBLE = new Set([
  "Link \u00b7 everything",
  "Link \u00b7 one paragraph",
  "Link \u00b7 one word",
  "Link \u00b7 soft-break pair",
  "Link \u00b7 two paragraphs"
]);

const EXPECTED = {
  "Bold · one word": "**para** one\n\npara two\n\nsoft a\nsoft b\n",
  "Bold · one paragraph": "**para one**\n\npara two\n\nsoft a\nsoft b\n",
  "Bold · two paragraphs": "**para one**\n\n**para two**\n\nsoft a\nsoft b\n",
  "Bold · soft-break pair": "para one\n\npara two\n\n**soft a\nsoft b**\n",
  "Bold · everything": "**para one**\n\n**para two**\n\n**soft a\nsoft b**\n",
  "Italic · one word": "*para* one\n\npara two\n\nsoft a\nsoft b\n",
  "Italic · one paragraph": "*para one*\n\npara two\n\nsoft a\nsoft b\n",
  "Italic · two paragraphs": "*para one*\n\n*para two*\n\nsoft a\nsoft b\n",
  "Italic · soft-break pair": "para one\n\npara two\n\n*soft a\nsoft b*\n",
  "Italic · everything": "*para one*\n\n*para two*\n\n*soft a\nsoft b*\n",
  "Strikethrough · one word": "~~para~~ one\n\npara two\n\nsoft a\nsoft b\n",
  "Strikethrough · one paragraph": "~~para one~~\n\npara two\n\nsoft a\nsoft b\n",
  "Strikethrough · two paragraphs": "~~para one~~\n\n~~para two~~\n\nsoft a\nsoft b\n",
  "Strikethrough · soft-break pair": "para one\n\npara two\n\n~~soft a\nsoft b~~\n",
  "Strikethrough · everything": "~~para one~~\n\n~~para two~~\n\n~~soft a\nsoft b~~\n",
  "Underline · one word": "<u>para</u> one\n\npara two\n\nsoft a\nsoft b\n",
  "Underline · one paragraph": "<u>para one</u>\n\npara two\n\nsoft a\nsoft b\n",
  "Underline · two paragraphs": "<u>para one</u>\n\n<u>para two</u>\n\nsoft a\nsoft b\n",
  "Underline · soft-break pair": "para one\n\npara two\n\n<u>soft a</u>\n<u>soft b</u>\n",
  "Underline · everything": "<u>para one</u>\n\n<u>para two</u>\n\n<u>soft a</u>\n<u>soft b</u>\n",
  "Highlight · one word": "==para== one\n\npara two\n\nsoft a\nsoft b\n",
  "Highlight · one paragraph": "==para one==\n\npara two\n\nsoft a\nsoft b\n",
  "Highlight · two paragraphs": "==para one==\n\n==para two==\n\nsoft a\nsoft b\n",
  "Highlight · soft-break pair": "para one\n\npara two\n\n==soft a==\n==soft b==\n",
  "Highlight · everything": "==para one==\n\n==para two==\n\n==soft a==\n==soft b==\n",
  "Inline code · one word": "`para` one\n\npara two\n\nsoft a\nsoft b\n",
  "Inline code · one paragraph": "`para one`\n\npara two\n\nsoft a\nsoft b\n",
  "Inline code · two paragraphs": "`para one`\n\n`para two`\n\nsoft a\nsoft b\n",
  "Inline code · soft-break pair": "para one\n\npara two\n\n`soft a\nsoft b`\n",
  "Inline code · everything": "`para one`\n\n`para two`\n\n`soft a\nsoft b`\n",
  "Link · one word": "[para]() one\n\npara two\n\nsoft a\nsoft b\n",
  "Link · one paragraph": "[para one]()\n\npara two\n\nsoft a\nsoft b\n",
  "Link · two paragraphs": "[para one]()\n\n[para two]()\n\nsoft a\nsoft b\n",
  "Link · soft-break pair": "para one\n\npara two\n\n[soft a\nsoft b]()\n",
  "Link · everything": "[para one]()\n\n[para two]()\n\n[soft a\nsoft b]()\n",
  "Quote · one word": "> para one\n\npara two\n\nsoft a\nsoft b\n",
  "Quote · one paragraph": "> para one\n\npara two\n\nsoft a\nsoft b\n",
  "Quote · two paragraphs": "> para one\n\n> para two\n\nsoft a\nsoft b\n",
  // Every line of the block, not the first alone (150): the lazy continuation was legal and what no
  // other editor writes, and taking the quote off left `>` on the second line.
  "Quote · soft-break pair": "para one\n\npara two\n\n> soft a\n> soft b\n",
  "Quote · everything": "> para one\n\n> para two\n\n> soft a\n> soft b\n",
  "Numbered list · one word": "1. para one\n\npara two\n\nsoft a\nsoft b\n",
  "Numbered list · one paragraph": "1. para one\n\npara two\n\nsoft a\nsoft b\n",
  "Numbered list · two paragraphs": "1. para one\n\n2. para two\n\nsoft a\nsoft b\n",
  "Numbered list · soft-break pair": "para one\n\npara two\n\n1. soft a\nsoft b\n",
  "Numbered list · everything": "1. para one\n\n2. para two\n\n3. soft a\nsoft b\n",
  "Bulleted list · one word": "- para one\n\npara two\n\nsoft a\nsoft b\n",
  "Bulleted list · one paragraph": "- para one\n\npara two\n\nsoft a\nsoft b\n",
  "Bulleted list · two paragraphs": "- para one\n\n- para two\n\nsoft a\nsoft b\n",
  "Bulleted list · soft-break pair": "para one\n\npara two\n\n- soft a\nsoft b\n",
  "Bulleted list · everything": "- para one\n\n- para two\n\n- soft a\nsoft b\n",
  "Task list · one word": "- [ ] para one\n\npara two\n\nsoft a\nsoft b\n",
  "Task list · one paragraph": "- [ ] para one\n\npara two\n\nsoft a\nsoft b\n",
  "Task list · two paragraphs": "- [ ] para one\n\n- [ ] para two\n\nsoft a\nsoft b\n",
  "Task list · soft-break pair": "para one\n\npara two\n\n- [ ] soft a\nsoft b\n",
  "Task list · everything": "- [ ] para one\n\n- [ ] para two\n\n- [ ] soft a\nsoft b\n"
};

/**
 * Undo, which had no coverage at all and was emptying notes.
 *
 * Loading a note replaces the whole document, and that dispatch went into the history like any
 * edit — so the first ⌘Z in any note reversed the *load* and left it empty, and the write model
 * flushed that to the file. True since the first commit, and found by pressing the key rather than
 * by reading anything, which is why it is in here now.
 */
export function runUndo(view, doc) {
  const failures = [];
  let checked = 0;
  const content = doc.querySelector(".cm-content");
  const key = (k, mods = {}) =>
    content.dispatchEvent(new KeyboardEvent("keydown", {
      key: k, code: "Key" + k.toUpperCase(), bubbles: true, cancelable: true,
      metaKey: !!mods.meta, shiftKey: !!mods.shift,
    }));
  const undo = () => key("z", { meta: true });
  const redo = () => key("z", { meta: true, shift: true });

  const check = (name, want, got) => {
    checked += 1;
    if (got !== want) failures.push({ case: `undo · ${name}`, want, got });
  };

  const A = "NOTE A\n";
  const B = "NOTE B\n";

  // Opening a note is not an edit.
  window.paneHost.loadNote("a.md", A, 0, false);
  undo();
  check("straight after opening a note, does nothing", A, view.state.doc.toString());

  // An ordinary edit undoes, and redoes.
  window.paneHost.loadNote("a.md", A, 0, false);
  view.dispatch({ changes: { from: 6, insert: " edited" } });
  undo();
  check("an edit comes back", A, view.state.doc.toString());
  redo();
  check("and redo puts it back", "NOTE A edited\n", view.state.doc.toString());

  // Undo must not walk into the note you were in before.
  window.paneHost.loadNote("a.md", A, 0, false);
  view.dispatch({ changes: { from: 6, insert: " edited" } });
  window.paneHost.loadNote("b.md", B, 0, false);
  undo();
  check("cannot reach across a note switch", B, view.state.doc.toString());
  undo();
  check("still cannot, however many times", B, view.state.doc.toString());

  // (243) Each note keeps its own steps across a visit elsewhere, redo included.
  const text = () => view.state.doc.toString();
  const insert = (from, value) => view.dispatch({ changes: { from, insert: value }, userEvent: "input.type" });
  window.paneHost.loadNote("own.md", A, 0, false);
  insert(6, " one");
  window.paneHost.loadNote("b.md", B, 0, false);
  insert(6, " two");
  window.paneHost.loadNote("own.md", "NOTE A one\n", 0, false);
  undo();
  check("(243) a note's own step is still there after a visit elsewhere", A, text());
  window.paneHost.loadNote("b.md", "NOTE B two\n", 0, false);
  window.paneHost.loadNote("own.md", A, 0, false);
  redo();
  check("(243) and so is its redo", "NOTE A one\n", text());

  // The file ends in one newline and the buffer often does not, so the note comes back one longer.
  window.paneHost.loadNote("tail.md", "", 0, false);
  insert(0, "hello");
  window.paneHost.loadNote("b.md", B, 0, false);
  window.paneHost.loadNote("tail.md", "hello\n", 0, false);
  undo();
  check("(243) the newline a save adds does not cost the steps", "\n", text());
  redo();
  check("(243) and redo lands on the saved text", "hello\n", text());

  window.paneHost.loadNote("outside.md", A, 0, false);
  insert(6, " mine");
  window.paneHost.loadNote("b.md", B, 0, false);
  window.paneHost.loadNote("outside.md", "NOTE A from elsewhere\n", 0, false);
  undo();
  check("(243) a note changed from outside starts fresh", "NOTE A from elsewhere\n", text());

  // (243) A hide keeps the steps, and typing after it is a step of its own.
  window.paneHost.loadNote("hide.md", A, 0, false);
  insert(6, " before");
  window.paneHost.paneHidden?.();
  insert(13, " after");
  undo();
  check("(243) no step spans a hide", "NOTE A before\n", text());
  undo();
  check("(243) and the one before it is still there", A, text());

  window.paneHost.loadNote("vault.md", A, 0, false);
  insert(6, " old folder");
  window.paneHost.forgetHistories?.();
  window.paneHost.loadNote("vault.md", "NOTE A old folder\n", 0, false);
  undo();
  check("(243) nothing crosses into another notes folder", "NOTE A old folder\n", text());

  return { checked, failures };
}

/**
 * Ordered lists that renumber themselves.
 *
 * These are written from the ways the thing gets *used* rather than from what was built — which is
 * the lesson of the last attempt, whose cases were written from the implementation and passed
 * while a list split in two counted wrong. So: delete the first item, delete a middle one, insert
 * one, split a list with a paragraph, type a marker of your own, and press undo after each.
 *
 * Undo is the case that pulled this feature the first time (decision 81), so it is here from the
 * start rather than added after something goes wrong.
 */
export function runRenumber(view, doc, bar) {
  const failures = [];
  let checked = 0;

  const content = doc.querySelector(".cm-content");
  const press = (key, mods = {}) =>
    content.dispatchEvent(new KeyboardEvent("keydown", {
      key, bubbles: true, cancelable: true,
      metaKey: !!mods.meta, shiftKey: !!mods.shift,
    }));

  // A fixture is set with no `userEvent`, which is deliberately *not* an edit — the same as a note
  // arriving from Swift. If setting up a case renumbered it, the cases would be testing nothing.
  const set = (text) =>
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: text } });

  const edit = (spec) => view.dispatch({ userEvent: "input.type", ...spec });
  const remove = (from, to) =>
    view.dispatch({ changes: { from, to, insert: "" }, userEvent: "delete.selection" });

  const check = (name, want) => {
    checked += 1;
    const got = view.state.doc.toString();
    if (got !== want) failures.push({ case: `renumber \u00b7 ${name}`, want, got });
  };

  // --- the case the feature exists for -------------------------------------------------------

  set("1. a\n2. b\n3. c\n");
  remove(0, 5);
  check("deleting the first item restarts at one", "1. b\n2. c\n");

  set("1. a\n2. b\n3. c\n");
  remove(5, 10);
  check("deleting a middle item closes the gap", "1. a\n2. c\n");

  set("1. a\n2. b\n");
  view.dispatch({ selection: { anchor: 4 } });
  press("Enter");
  check("an item inserted in the middle pushes the rest down", "1. a\n2. \n3. b\n");

  // The caret does not pay for the correction. Renumbering rewrites markers *above* where you are
  // typing, and two of them get shorter here — a caret that did not move with them would end up
  // two characters adrift, which is the failure everything about this editor is tuned to avoid.
  set("8. a\n9. b\n10. c\n11. d\n");
  view.dispatch({ selection: { anchor: 21 } });
  remove(0, 5);
  check("markers above the caret shrink without dragging it", "1. b\n2. c\n3. d\n");
  checked += 1;
  if (view.state.selection.main.head !== 14) {
    failures.push({
      case: "renumber \u00b7 the caret stays after the 'd'",
      want: 14,
      got: view.state.selection.main.head,
    });
  }

  // --- the author's own numbering, which is not ours to change -------------------------------

  set("5. a\n6. b\n7. c\n");
  edit({ changes: { from: 9, insert: "X" } });
  check("a run the author started at five stays at five", "5. a\n6. bX\n7. c\n");

  set("5. a\n6. b\n7. c\n");
  remove(0, 5);
  check("but an item only first because the one above went restarts at one", "1. b\n2. c\n");

  set("hello\n\n");
  view.dispatch({ selection: { anchor: 7 } });
  edit({ changes: { from: 7, insert: "5. mine" }, selection: { anchor: 14 } });
  check("a marker you type yourself is left alone", "hello\n\n5. mine");

  // --- a list split in two, which the last attempt got wrong ---------------------------------

  set("1. a\n2. b\n3. c\n4. d\n");
  edit({ changes: { from: 10, insert: "\npara\n\n" } });
  check(
    "a paragraph between items splits the list and the second half restarts",
    "1. a\n2. b\n\npara\n\n1. c\n2. d\n"
  );

  // --- alongside the things that already write list markers -----------------------------------

  // ⇧⌘7 works out its own start number by looking at the list above. The filter then sees the same
  // list and must agree with it rather than fight it.
  set("1. a\n\npara\n");
  view.dispatch({ selection: { anchor: 7 } });
  const numbered = [...bar.querySelectorAll("button")]
    .find((b) => (b.getAttribute("aria-label") || "").startsWith("Numbered list"));
  numbered.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true }));
  check("the numbered-list button and the filter agree", "1. a\n\n2. para\n");

  // Enter continues the list, and Enter on the empty marker leaves it — neither should acquire a
  // stray number on the way past.
  set("1. a\n2. b\n");
  view.dispatch({ selection: { anchor: 9 } });
  press("Enter");
  check("Enter continues the numbering", "1. a\n2. b\n3. \n");
  press("Enter");
  check("and Enter again leaves the list", "1. a\n2. b\n\n");

  // --- what it must never touch --------------------------------------------------------------

  const fenced = "1. a\n5. b\n\n```\n1. one\n5. five\n```\n";
  set(fenced);
  edit({ changes: { from: 22, insert: "" }, selection: { anchor: 22 } });
  check("digits inside a fence are code, not a list", fenced);

  set("- a\n- b\n- c\n");
  remove(0, 4);
  check("a bulleted list has nothing to count", "- b\n- c\n");

  // Opening somebody's note must not rewrite it. `loadNote` is how every note arrives, and a file
  // whose list says 1, 1, 1 is a file the user wrote that way.
  window.paneHost.loadNote("keep.md", "1. a\n1. b\n1. c\n", 0, false);
  check("opening a note renumbers nothing", "1. a\n1. b\n1. c\n");

  // --- nesting -------------------------------------------------------------------------------

  set("1. a\n   1. x\n   4. y\n2. b\n");
  remove(5, 13);
  check("a nested list counts on its own", "1. a\n   1. y\n2. b\n");

  set("3. a\n   1. x\n   2. y\n9. b\n");
  edit({ changes: { from: 12, insert: "X" } });
  check(
    "an outer run keeps its own start while the nested one keeps its",
    "3. a\n   1. xX\n   2. y\n4. b\n"
  );

  // --- undo, which is why this feature was pulled the first time ------------------------------

  const before = "1. a\n2. b\n3. c\n";
  window.paneHost.loadNote("undo.md", before, 0, false);
  remove(0, 5);
  check("the edit and its renumbering land together", "1. b\n2. c\n");
  press("z", { meta: true });
  check("and one undo takes both back", before);
  press("z", { meta: true, shift: true });
  check("redo puts both forward again", "1. b\n2. c\n");
  press("z", { meta: true });
  press("z", { meta: true });
  check("undo cannot walk past the load into an empty document", before);

  return { checked, failures };
}

/**
 * Where things sit, which no test had ever looked at.
 *
 * Both of these were reported by eye from the running app and then measured here: a list marker
 * jumped 16px right the moment the caret landed on its line, because the rendered marker sits in a
 * 16px box with a -16px margin and the revealed one fell back to the line's own padding; and a
 * revealed code fence lost the 8px the collapsed strip had been standing in for, so the backticks
 * sat flush against the top edge of the slab.
 *
 * Assertions are relative — "the same with the caret on it as off it" — rather than absolute pixel
 * counts. Every absolute number written down in this project has been wrong within two releases
 * (see the ⌘K panel height note), and what these two bugs actually were is *movement*.
 */
export async function runLayout(view, doc) {
  const failures = [];
  let checked = 0;

  const DOC = "- top level\n\n1. first\n2. second\n\n- [ ] a task\n\n```python\ndef hello():\n```\n";
  view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: DOC } });

  // The probe's window never becomes key, so `view.hasFocus` is false and live preview renders the
  // whole document flat (decision 53). Only that gate is stubbed, as decision 57's probe did.
  Object.defineProperty(view, "hasFocus", { get: () => true, configurable: true });

  const lineEl = (n) => {
    const at = view.domAtPos(view.state.doc.line(n).from);
    const node = at.node.nodeType === 1 ? at.node : at.node.parentElement;
    return node.closest(".cm-line");
  };
  const markerX = (n) => {
    const range = doc.createRange();
    range.selectNodeContents(lineEl(n));
    const rects = [...range.getClientRects()].filter((r) => r.width > 0);
    return rects.length ? Math.round(rects[0].left) : null;
  };
  const put = (n, column) => {
    const line = view.state.doc.line(n);
    view.dispatch({ selection: { anchor: line.from + Math.min(column, line.length) } });
  };
  const check = (name, want, got) => {
    checked += 1;
    if (got !== want) failures.push({ case: `layout \u00b7 ${name}`, want, got });
  };

  // A marker does not move when the caret arrives on its line.
  //
  // Within a pixel for a task, and the pixel is structural rather than slack — decision 122. The
  // checkbox is 14px centred in the 16px marker box, so it starts 1px inside the box, while the
  // raw `- [ ] ` that replaces it is text and starts at the box's own edge. What decision 108's
  // case is protecting is the **line** not moving, and that is exact: both the widget and the raw
  // mark have a net advance of zero, so the text column is identical either way, asserted
  // separately in the markdown suite.
  for (const [kind, lineNo] of [["bullet", 1], ["numbered", 3], ["task", 6]]) {
    put(lineNo === 1 ? 4 : 1, 0);
    const away = markerX(lineNo);
    put(lineNo, 2);
    const near = markerX(lineNo);
    check(`the ${kind} marker stays put when the caret lands on it`, true,
      Math.abs(near - away) <= (kind === "task" ? 1 : 0));
  }

  // A fence never reveals (151): the caret inside the block leaves the fence line the strip it is,
  // and the caret cannot be put on the fence line at all — it lands on the code below.
  put(1, 0);
  const strip = Math.round(lineEl(8).getBoundingClientRect().height);
  put(9, 2);
  check("a fence stays a strip with the caret inside its block (151)", strip,
    Math.round(lineEl(8).getBoundingClientRect().height));
  put(1, 0);
  put(8, 2);
  check("a caret put on the fence line, coming from above, lands on the code below it (151)", 9,
    view.state.doc.lineAt(view.state.selection.main.head).number);

  // The caret's blank line opens only when the caret got there by **typing** (decision 44's actual
  // argument), not when it was clicked or arrowed onto — where growing 8px to 20px under the
  // pointer reads as the note gaining a line nobody asked for.
  const content = doc.querySelector(".cm-content");
  const height = (n) => Math.round(lineEl(n).getBoundingClientRect().height);

  view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "para one\n" } });
  view.dispatch({ selection: { anchor: 8 } });
  content.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  const landed = view.state.doc.lineAt(view.state.selection.main.head).number;
  check("Enter lands the caret on a line at full height", 22, height(landed));

  view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "para one\n\npara two\n" } });
  view.dispatch({ selection: { anchor: 0 } });
  const collapsed = height(2);
  view.dispatch({ selection: { anchor: 9 } });
  check("a blank line the caret is moved onto stays collapsed", collapsed, height(2));

  // And a click on the separator does nothing at all. The line is a real `\n`, but drawn as 8px of
  // empty space between two paragraphs it reads as the gap rather than as a place, so aiming past
  // it should not land in it. Typora and Obsidian both swallow the click.
  const clickCentre = (n) => {
    const r = lineEl(n).getBoundingClientRect();
    lineEl(n).dispatchEvent(new MouseEvent("mousedown", {
      bubbles: true, cancelable: true,
      clientX: Math.round(r.left + 30), clientY: Math.round(r.top + r.height / 2),
    }));
  };
  const head = () => view.state.selection.main.head;

  // Decision 146 extends this: the click lands on the neighbour the pointer is nearer to — the end
  // of the paragraph above from the upper half of the strip, the start of the one below from the
  // lower half — rather than nowhere, and the caret never rests on the break.
  const clickAt = (n, fraction) => {
    const r = lineEl(n).getBoundingClientRect();
    lineEl(n).dispatchEvent(new MouseEvent("mousedown", {
      bubbles: true, cancelable: true,
      clientX: Math.round(r.left + 30), clientY: Math.round(r.top + r.height * fraction),
    }));
  };
  // Never the exact middle: `clientY` is rounded to a whole pixel and the strip is 8px, so a click
  // *at* the midpoint fell on either side of it depending on the line height — green here and red on
  // CI, which has different fonts. Each half is asked a clear quarter in.
  view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "alpha\n\nbravo\n" } });
  view.dispatch({ selection: { anchor: 12 } });
  clickAt(2, 0.8);
  check("clicking the blank line between two paragraphs lands at the start of the one below", 7, head());
  clickAt(2, 0.2);
  check("…and from the upper part of the strip, at the end of the one above", 5, head());

  // The report: ⏎ after the first line, nothing typed, click the gap — the caret must not appear
  // on the break, which drawn open reads as a ⇧⏎ line nobody typed (decision 146).
  view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "line 1\n\n" } });
  view.dispatch({ selection: { anchor: 8 } });
  clickAt(2, 0.8);
  check("the break under the caret's own empty line is not a place either", 8, head());
  clickAt(2, 0.2);
  check("…and its upper part goes to the end of the line above", 6, head());
  view.dispatch({ selection: { anchor: 8 } });
  clickAt(3, 0.5);
  check("the caret's own empty line, below the break, still is", 8, head());

  // The three things that must keep working, each of which a blunter rule would have broken.
  // Asserted as "did the caret move", not as an offset: the point of each is that the click is
  // *not* swallowed, and a literal offset would only be testing my arithmetic for the click point.
  const clickMoves = (name, text, lineNo) => {
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: text } });
    view.dispatch({ selection: { anchor: 0 } });
    clickCentre(lineNo);
    check(name, true, head() !== 0);
  };

  clickMoves("a trailing blank line is still clickable", "alpha\n", 2);
  clickMoves("the second of a run of blank lines is still clickable", "alpha\n\n\nbravo\n", 3);
  clickMoves("a blank line inside a fence is content, not a gap", "```\nfirst\n\nlast\n```\n", 3);

  // ---- A quoted list ----------------------------------------------------------------------------
  //
  // Two rules setting `padding-left` on one line at equal specificity, so source order decided and
  // the quote won: the line kept the quote's 12px inset while the marker's -23.5px pull stayed, and
  // the bullet landed at -11.5px — outside the line's own box, painted on top of the quote's bar.
  // Decision 71's trap, third time in this file. Reported by eye; asserted as a rectangle, because
  // the DOM was correct throughout.
  {
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "> - a\n> - b\n" } });
    // The caret off the line, or it reveals its raw source and there is no widget to measure.
    view.dispatch({ selection: { anchor: view.state.doc.length } });
    const line = lineEl(1);
    const box = line.getBoundingClientRect();
    const marker = line.querySelector(".pane-list-marker");
    const at = marker ? Math.round(marker.getBoundingClientRect().left - box.left) : null;
    check("a quoted bullet is drawn inside its own line, clear of the bar", true,
      at !== null && at > 2);
    // And the inset composes rather than replacing: the quote's 14 plus the list's own column (250).
    check("the quoted list line carries both indents", "45.5px", getComputedStyle(line).paddingLeft);
  }

  // The two it must not have changed.
  {
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "> q\n" } });
    check("a plain quote is inset from the text edge by the bar alone", "24px",
      getComputedStyle(lineEl(1)).paddingLeft);
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "- a\n" } });
    check("and a plain list line by its marker column alone", "27.5px",
      getComputedStyle(lineEl(1)).paddingLeft);
  }

  // (253) Words in the accent can be read, and nothing but words changes.
  const colour = (el) => getComputedStyle(el).color;
  const lum = (css) => {
    const [r, g, b] = css.match(/[\d.]+/g).slice(0, 3).map((v) => (v / 255 <= 0.04045 ? v / 255 / 12.92 : ((v / 255 + 0.055) / 1.055) ** 2.4));
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  };
  const ratio = (a, b) => { const [hi, lo] = [lum(a), lum(b)].sort((p, q) => q - p); return (hi + 0.05) / (lo + 0.05); };
  view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "- [words](https://example.com)\n\nend\n" } });
  view.dispatch({ selection: { anchor: view.state.doc.length } });
  for (const [mode, ground] of [["light", "rgb(215, 215, 217)"], ["dark", "rgb(66, 66, 68)"]]) {
    for (const accent of ["#c98a1f", "#5b67d8", "#2f9e8f", "#6e7480"]) {
      window.paneHost.applySettings({ appearance: mode, accent });
      const link = colour(doc.querySelector(".pane-link"));
      check(`(253) ${accent} as a link on a ${mode} pane reaches 4.5:1`, true, ratio(link, ground) >= 4.45);
      const [r, g, b] = [1, 3, 5].map((at) => Number.parseInt(accent.slice(at, at + 2), 16));
      check(`(253) …and the bullet keeps ${accent} itself`, `rgb(${r}, ${g}, ${b})`, colour(doc.querySelector(".pane-list-marker")));
    }
    const pane = doc.querySelector(".pane"), title = doc.querySelector(".pane__title");
    const hovering = pane.hasAttribute("data-hover");
    title.style.transition = "none";
    pane.removeAttribute("data-hover");
    const resting = colour(title);
    pane.setAttribute("data-hover", "");
    const hovered = colour(title);
    pane.toggleAttribute("data-hover", hovering);
    title.style.transition = "";
    check(`(253) the resting title reaches 3:1 on a ${mode} pane`, true, ratio(resting, ground) >= 2.95);
    check(`(253) …and is still quieter than under the pointer`, true, ratio(hovered, ground) > ratio(resting, ground));
  }
  window.paneHost.applySettings({ appearance: "system", accent: "#c98a1f" });

  // (254) The top of a scrolled note fades under the title bar, and the caret never rests in it.
  {
    const content = doc.querySelector(".pane__content");
    const depth = () => content.style.getPropertyValue("--scroll-fade") || "0px";
    const scrollTo = (y) => { view.scrollDOM.scrollTop = y; view.scrollDOM.dispatchEvent(new Event("scroll")); view.measure(); };
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: Array.from({ length: 120 }, (_, k) => `line ${k}`).join("\n\n") } });
    view.measure();
    scrollTo(0);
    check("(254) at the top of a note nothing fades", "0px", depth());
    scrollTo(5);
    check("(254) it grows with the first pixels of scroll", "5px", depth());
    scrollTo(400);
    check("(254) and stops at its full depth", "16px", depth());
    check("(254) the mask uses it", true, /transparent|rgba\(0, 0, 0, 0\)/.test(getComputedStyle(content).webkitMaskImage.split("%")[0]) && getComputedStyle(content).webkitMaskImage.includes("16px"));
    let nearest = Infinity;
    view.dispatch({ selection: { anchor: view.state.doc.line(61).from }, scrollIntoView: true });
    view.measure();
    for (let n = 59; n > 21; n -= 2) {
      view.dispatch({ selection: { anchor: view.state.doc.line(n).from }, scrollIntoView: true });
      view.measure();
      nearest = Math.min(nearest, view.coordsAtPos(view.state.selection.main.head).top - content.getBoundingClientRect().top);
    }
    check("(254) moving the caret up never puts it in the fade", true, nearest >= 16);
    scrollTo(0);
    check("(254) back at the top it is gone", "0px", depth());

    // (269) The bottom fades only while text is hidden there, so nothing has to be kept clear of it.
    const below = () => content.style.getPropertyValue("--scroll-fade-below") || "0px";
    const end = () => view.scrollDOM.scrollHeight - view.scrollDOM.clientHeight;
    check("(269) with text below, the bottom fades", "44px", below());
    const frames = () => new Promise((resolve) => setTimeout(resolve, 60));
    for (let k = 0; k < 3; k++) { scrollTo(end()); await frames(); }
    const tall = view.contentHeight;
    check("(269) at the end it does not", "0px", below());
    scrollTo(end() - 16);
    check("(269) nor while only the space under the last line is hidden", "0px", below());
    scrollTo(end() - 26);
    check("(269) it grows with what is hidden", "10px", below());
    check("(269) and the note is as tall with it as without", tall, view.contentHeight);
    let lowest = Infinity;
    view.dispatch({ selection: { anchor: view.state.doc.line(61).from }, scrollIntoView: true });
    view.measure();
    for (let n = 63; n < 101; n += 2) {
      view.dispatch({ selection: { anchor: view.state.doc.line(n).from }, scrollIntoView: true });
      view.measure();
      lowest = Math.min(lowest, content.getBoundingClientRect().bottom - view.coordsAtPos(view.state.selection.main.head).bottom);
    }
    check("(269) moving the caret down never puts it in the fade", true, lowest >= 44);
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "one line" }, selection: { anchor: 8 } });
    view.measure();
    await frames();
    check("(269) a note that fits has none", "0px", below());
    const last = view.contentDOM.querySelector(".cm-line").getBoundingClientRect();
    check("(269) 16 px under the last line", 16, Math.round(view.contentHeight + view.contentDOM.getBoundingClientRect().top - last.bottom));
  }

  return { checked, failures };
}

/**
 * Backspace against Return, from every position Return can leave you in.
 *
 * Decision 78 declared these inverses and covered one position — the empty line ⏎-at-the-end-of-a-
 * paragraph leaves you on. Measured on the running build, the other three all still turned the
 * paragraph break into a **soft** one, which is the exact state that decision says is wrong, and
 * pressing Backspace again then ate a character of the paragraph above while the soft break stayed.
 *
 * Written from the report, which is decision 84's rule: every position, not every code path.
 */
export function runBackspace(view, doc) {
  const failures = [];
  let checked = 0;

  const content = doc.querySelector(".cm-content");
  const press = (key) =>
    content.dispatchEvent(new KeyboardEvent("keydown", { key, bubbles: true, cancelable: true }));
  const set = (text) =>
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: text } });
  const check = (name, want) => {
    checked += 1;
    const got = view.state.doc.toString();
    if (got !== want) failures.push({ case: `backspace \u00b7 ${name}`, want, got });
  };
  const caretAt = (n) => {
    const line = view.state.doc.line(n);
    view.dispatch({ selection: { anchor: line.from } });
  };

  // Return, then Backspace straight back — the inverse claim, from both places ⏎ can be pressed.
  set("alphabravo\n");
  view.dispatch({ selection: { anchor: 5 } });
  press("Enter");
  check("Enter in the middle of a paragraph splits it", "alpha\n\nbravo\n");
  press("Backspace");
  check("and Backspace puts it straight back", "alphabravo\n");

  set("alpha\n");
  view.dispatch({ selection: { anchor: 5 } });
  press("Enter");
  press("Backspace");
  check("Enter at the end of a paragraph undoes cleanly too", "alpha\n");

  // The two positions a caret can occupy around an existing break.
  set("alpha\n\nbravo\n");
  caretAt(2);
  press("Backspace");
  check("Backspace on the separating blank line joins the paragraphs", "alphabravo\n");

  set("alpha\n\nbravo\n");
  caretAt(3);
  press("Backspace");
  check("Backspace at the start of the second paragraph joins them", "alphabravo\n");

  // Never a soft break left behind, and never a character eaten instead.
  set("alpha\n\nbravo\n");
  caretAt(2);
  press("Backspace");
  press("Backspace");
  check("a second press is an ordinary delete, not a nibble past a broken line", "alphbravo\n");

  // A blank line inside a fenced block is content, and Backspace there is one character.
  set("```\nalpha\n\nbravo\n```\n");
  caretAt(4);
  press("Backspace");
  check("inside a fence it deletes one character", "```\nalpha\nbravo\n```\n");

  // Nothing above to join to.
  set("\nalpha\n");
  caretAt(2);
  press("Backspace");
  check("a blank first line is not a paragraph break", "alpha\n");

  return { checked, failures };
}

/**
 * Every key the chrome prints comes from the binding in force.
 *
 * Decision 17 forbids a control advertising a key that does something else, and decision 68 fixed
 * that for the ⌘K rows and the File menu. **It did not reach the tooltips**, which were literals —
 * "Actions ⌘K", "Notes ⌘P", "New note ⌘N", "Replace ⌥⌘F" — so rebinding Browse Notes left the
 * switcher button still promising ⌘P. Fourth instance of the same defect, found by someone asking
 * whether those strings were hard-written.
 *
 * The find bar's disclosure is here for a sharper reason: ⌥⌘F has no ⌘K row (decision 72) and,
 * since the Shortcuts tab stopped offering a recorder for it, no row either. That tooltip is the
 * only place the key is printed anywhere in the app.
 */
export function runTooltips(view, doc) {
  const failures = [];
  let checked = 0;

  const label = (selector) => doc.querySelector(selector)?.getAttribute("aria-label") ?? null;
  const check = (name, want, got) => {
    checked += 1;
    if (got !== want) failures.push({ case: `tooltip \u00b7 ${name}`, want, got });
  };

  window.paneHost.applySettings({ shortcuts: {} });
  check("the switcher button prints its own key", "Notes \u2318P", label("#browse"));
  check("the actions button prints its own key", "Actions \u2318K", label("#open-actions"));
  check("the new-note button prints its own key", "New note \u2318N", label("#new-note"));

  window.paneHost.applySettings({ shortcuts: { browseNotes: "Mod-o", actionPanel: "Alt-Mod-k" } });
  check("a rebound switcher key reaches the bubble", "Notes \u2318O", label("#browse"));
  check("and a chorded one renders every cap", "Actions \u2325\u2318K", label("#open-actions"));
  check("a key that was not rebound is left alone", "New note \u2318N", label("#new-note"));

  window.paneHost.applySettings({ shortcuts: {} });
  check("restoring the defaults restores the bubble", "Notes \u2318P", label("#browse"));

  // The close button has no shortcut and must not grow one.
  check("a button with no key prints no key", "Close", label("#close"));

  return { checked, failures };
}

/**
 * Two **different** commands in a row, which nothing here had ever pressed.
 *
 * The matrix presses each command twice and checks the note comes back, and that passed while the
 * state in between was wrong: wrapping left the selection covering the closing marker as well as
 * the text, and unwrapping reads the syntax tree, so the too-wide selection was still inside the
 * construct and the round trip succeeded anyway. Press a *second, different* button and the wrong
 * selection is what gets wrapped — ⌘B then ⌘E wrote ``**`word**` ``, four literal characters to any
 * parser, which is decision 64's own rule broken by the selection rather than by the command.
 *
 * Found by pressing keys on the running app during a release smoke test, not by reading anything.
 */
export function runStacking(view, bar, doc) {
  const failures = [];
  let checked = 0;

  const click = (label) => {
    const button = [...bar.querySelectorAll("button")]
      .find((b) => (b.getAttribute("aria-label") || "").startsWith(label));
    if (!button) throw new Error(`no format-bar button named ${label}`);
    button.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true }));
  };
  const check = (name, want) => {
    checked += 1;
    const got = view.state.doc.toString();
    if (got !== want) failures.push({ case: `stacking \u00b7 ${name}`, want, got });
  };
  // ⌘A rather than a hand-set range, and that is the whole point: **⌘A selects the block including
  // its trailing newline**, so the closing marker lands strictly inside the selection and no
  // mapping bias could have saved it. A hand-set [0,4) does not reproduce the bug at all — the
  // first version of this test passed against the broken build.
  const content = doc.querySelector(".cm-content");
  const selectAll = () =>
    content.dispatchEvent(new KeyboardEvent("keydown", {
      key: "a", metaKey: true, bubbles: true, cancelable: true,
    }));

  const stack = (name, first, second, want) => {
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "word\n" } });
    view.dispatch({ selection: { anchor: 0 } });
    selectAll();
    click(first);
    click(second);
    check(name, want);
  };

  stack("bold then italic", "Bold", "Italic", "***word***\n");
  stack("bold then inline code", "Bold", "Inline code", "**`word`**\n");
  stack("bold then underline", "Bold", "Underline", "**<u>word</u>**\n");
  stack("bold then strikethrough", "Bold", "Strikethrough", "**~~word~~**\n");
  stack("bold then highlight", "Bold", "Highlight", "**==word==**\n");
  stack("inline code then bold", "Inline code", "Bold", "`**word**`\n");
  stack("underline then italic", "Underline", "Italic", "<u>*word*</u>\n");

  // And the selection itself, which is the actual defect: it must still cover the text.
  view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "word\n" } });
  view.dispatch({ selection: { anchor: 0 } });
  selectAll();
  click("Bold");
  checked += 1;
  const range = view.state.selection.main;
  if (view.state.doc.sliceString(range.from, range.to) !== "word") {
    failures.push({
      case: "stacking \u00b7 the selection still covers the text it covered",
      want: "word",
      got: view.state.doc.sliceString(range.from, range.to),
    });
  }

  return { checked, failures };
}

/**
 * The three list buttons, which are one control with three values.
 *
 * Every command tested only for **its own** marker, so a marker of a different kind was invisible
 * and the new one went in front of it. Measured on the shipped build before the fix — these are the
 * bytes it actually wrote:
 *
 *     "1. Hi"    + Bulleted  ->  "- 1. Hi"
 *     "- Hi"     + Numbered  ->  "1. - Hi"
 *     "- Hi"     + Task      ->  "- [ ] - Hi"
 *     "1. Hi"    + Task      ->  "- [ ] 1. Hi"
 *     "- [ ] Hi" + Bulleted  ->  "[ ] Hi"      <- the destructive one: not a list at all any more
 *
 * Each of the first four is a list item whose *text* begins with something that looks like a marker,
 * so the pane drew both and the format bar lit both buttons — which is how it was reported, as the
 * bullet button looking pressed on a numbered list. The button was telling the truth about a
 * document the commands had corrupted.
 *
 * The nested cases are the other half, and they were reported in the same screenshot because every
 * list in it was nested. `ListItem` starts at the line start for a top-level item and at the
 * **marker** for a nested one, so resolving at the line's start returned the *outer* item: a caret
 * in `   1. a` converted `2. A` instead. Decision 85 recorded exactly that trap in the renumbering
 * filter; this is the second file to meet it.
 */
export function runListKinds(view, doc, bar) {
  const failures = [];
  let checked = 0;

  const click = (label) => {
    const button = [...bar.querySelectorAll("button")]
      .find((b) => (b.getAttribute("aria-label") || "").startsWith(label));
    if (!button) throw new Error(`no format-bar button named ${label}`);
    button.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true }));
  };
  const content = doc.querySelector(".cm-content");
  const selectAll = () =>
    content.dispatchEvent(new KeyboardEvent("keydown", {
      key: "a", metaKey: true, bubbles: true, cancelable: true,
    }));
  const set = (text) => {
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: text } });
    view.dispatch({ selection: { anchor: 0 } });
  };
  const check = (name, want) => {
    checked += 1;
    const got = view.state.doc.toString();
    if (got !== want) failures.push({ case: `list kinds \u00b7 ${name}`, want, got });
  };

  /** Whole document, then the buttons in order. */
  const all = (name, start, clicks, want) => {
    set(start);
    selectAll();
    selectAll();
    for (const c of clicks) click(c);
    check(name, want);
  };

  // Every pair, both directions. A kind replaces a kind; it never sits in front of one.
  all("numbered becomes bulleted", "1. Hi\n2. A\n", ["Bulleted list"], "- Hi\n- A\n");
  all("bulleted becomes numbered", "- Hi\n- A\n", ["Numbered list"], "1. Hi\n2. A\n");
  all("bulleted becomes a task", "- Hi\n- A\n", ["Task list"], "- [ ] Hi\n- [ ] A\n");
  all("numbered becomes a task", "1. Hi\n2. A\n", ["Task list"], "- [ ] Hi\n- [ ] A\n");

  // The one that destroyed structure rather than doubling it: `- [ ] ` starts with a bullet, so the
  // bullet pattern matched half of it and "removed" the half.
  all("a task becomes a plain bullet", "- [ ] Hi\n- [ ] A\n", ["Bulleted list"], "- Hi\n- A\n");
  all("a task turns itself off", "- [ ] Hi\n- [ ] A\n", ["Task list"], "Hi\nA\n");

  // Its own button still toggles off, and round-trips through another kind and back.
  all("bulleted turns itself off", "1. Hi\n2. A\n",
    ["Bulleted list", "Bulleted list"], "Hi\nA\n");
  all("and the note comes back through the other kind", "1. Hi\n2. A\n",
    ["Bulleted list", "Numbered list"], "1. Hi\n2. A\n");

  // A mixed selection finishes the job rather than stripping half of it — the same rule the inline
  // commands follow (decision 78).
  all("a mixed selection is finished, not halved", "- Hi\n1. A\n\n",
    ["Bulleted list"], "- Hi\n- A\n\n");

  const NEST = "1. Hi\n2. A\n   1. a\n   2. b\n3. B\n";
  const caretAt = (name, needle, label, want) => {
    set(NEST);
    view.dispatch({ selection: { anchor: NEST.indexOf(needle) } });
    click(label);
    check(name, want);
  };

  caretAt("a caret in a nested item converts that item", "a\n", "Bulleted list",
    // `b` restarts at 1 because `a` stopped being an ordered item above it — decision 85's rule,
    // and the reason this case is worth having: the two features meet here.
    "1. Hi\n2. A\n   - a\n   1. b\n3. B\n");
  caretAt("a caret in a top-level item leaves the nested list alone", "Hi", "Bulleted list",
    "- Hi\n2. A\n   1. a\n   2. b\n3. B\n");

  // A selection across a nesting boundary takes each item at its own level.
  set(NEST);
  view.dispatch({ selection: { anchor: NEST.indexOf("   1. a"), head: NEST.indexOf("3. B") } });
  click("Bulleted list");
  check("a selection across levels takes each item at its own level",
    "1. Hi\n2. A\n   - a\n   - b\n- B\n");

  // And every one of those again from the **keyboard**, because the bar's buttons and the shortcuts
  // were two implementations of the same command. Fixing the buttons left ⇧⌘7/8/9 doing the old
  // thing, and this suite passed the whole time because it only ever pressed buttons — decision 84
  // in a new costume, found by driving the running app rather than by reading anything.
  // `code` as well as `key`: CodeMirror resolves a binding from the physical key when the character
  // is shifted, so a synthetic ⇧⌘B carrying only `key: "b"` matched **Bold** instead.
  const CODES = { 7: "Digit7", 8: "Digit8", 9: "Digit9", B: "KeyB" };
  const key = (k, mods = { metaKey: true, shiftKey: true }) =>
    content.dispatchEvent(new KeyboardEvent("keydown", {
      key: k, code: CODES[k], keyCode: k === "B" ? 66 : k.charCodeAt(0),
      bubbles: true, cancelable: true, ...mods,
    }));

  const viaKey = (name, start, keys, want) => {
    set(start);
    // From the top, explicitly: `set` leaves the caret wherever the previous case put it, and ⌘A
    // steps out from where it stands (65, 151), so without this a case selected whatever block the
    // last one happened to end in.
    view.dispatch({ selection: { anchor: 0 } });
    selectAll();
    selectAll();
    for (const k of keys) key(k);
    check(name, want);
  };

  viaKey("⇧⌘8 converts a numbered list", "1. Hi\n2. A\n", ["8"], "- Hi\n- A\n");
  viaKey("⇧⌘7 converts a bulleted list", "- Hi\n- A\n", ["7"], "1. Hi\n2. A\n");
  viaKey("⇧⌘9 converts a bulleted list", "- Hi\n- A\n", ["9"], "- [ ] Hi\n- [ ] A\n");
  viaKey("⇧⌘8 converts a task", "- [ ] Hi\n- [ ] A\n", ["8"], "- Hi\n- A\n");
  viaKey("⇧⌘8 twice comes back to a paragraph", "1. Hi\n2. A\n", ["8", "8"], "Hi\nA\n");

  // Each nesting level numbers for itself. A flat counter across the selection gave
  // `1. 2.    3.    4. 3.` and the renumbering filter left the nested pair alone — correctly, since
  // decision 85 keeps a run's first number when the author chose it, and it could not tell nobody
  // had. Found by pressing the key on the running app after the button case already passed.
  viaKey("⇧⌘7 numbers each nesting level for itself",
    "Hi\n\nA\n\n   a\n\n   b\n\nB\n", ["7"],
    "1. Hi\n\n2. A\n\n   1. a\n\n   2. b\n\n3. B\n");
  viaKey("and converting a nested numbered list keeps the levels apart",
    "- Hi\n- A\n   - a\n   - b\n- B\n", ["7"],
    "1. Hi\n2. A\n   1. a\n   2. b\n3. B\n");

  // A quote is a container rather than a kind, so it stacks on a list — the one block command that
  // deliberately does not replace.
  viaKey("⇧⌘B quotes a list rather than replacing it", "- Hi\n- A\n", ["B"], "> - Hi\n> - A\n");
  // Decision 150: the quote is the container, so it is outermost whichever order the keys are
  // pressed in. Quote then Numbered wrote `1. > ` — a quote inside a list item — and Bullet after a
  // quoted numbered item wrote `- > 1. `, a bullet holding a quote holding a numbered item.
  viaKey("⇧⌘7 on quoted paragraphs writes the list inside the quote (150)", "> Hi\n>\n> A\n", ["7"], "> 1. Hi\n>\n> 2. A\n");
  viaKey("⇧⌘B on a two-line quote takes the `>` off both lines (150)", "> Hi\n> A\n", ["B"], "Hi\nA\n");
  viaKey("…and ⇧⌘B on a ⇧⏎-broken paragraph quotes both lines", "Hi\nA\n", ["B"], "> Hi\n> A\n");
  viaKey("…and ⇧⌘8 then changes the list kind inside the quote, not around it", "> 1. Hi\n> 2. A\n", ["8"], "> - Hi\n> - A\n");
  viaKey("…and ⇧⌘B on that takes the quote off and leaves the list", "> - Hi\n> - A\n", ["B"], "- Hi\n- A\n");
  viaKey("a numbered list inside a quote continues the quoted list above it", "> 1. a\n> 2. b\n>\n> c\n", ["7"], "> 1. a\n> 2. b\n>\n> 3. c\n");

  // --- an empty line ---------------------------------------------------------------------------
  //
  // The four block buttons did **nothing at all** on one: no marker, no error, no movement, while
  // Bold and Code on the same line wrote their markers and parked the caret between them. Reported
  // as counter-intuitive, and it is: a button that draws itself pressable and then declines reads
  // as broken.
  //
  // The cause is that `blocksIn` skips blank lines by construction — they belong to no block —
  // which is right for a selection spanning several paragraphs and is the whole reason a blank line
  // between two of them does not become an empty item. So this is a case, not a relaxation: one
  // caret, one blank line. The last three assertions here are the skip itself, still holding.
  //
  // The separation is the other half, and pandoc found it before the app did: `a\n- ` is a **setext
  // heading**, `a\n1. ` is a lazy continuation, and an item written directly above a paragraph
  // swallows it as soon as it has text. A blank line goes in on whichever side is a paragraph.
  const onBlankLine = (name, start, lineNumber, label, want, wantCaret) => {
    set(start);
    view.dispatch({ selection: { anchor: view.state.doc.line(lineNumber).from } });
    click(label);
    check(name, want);
    if (wantCaret !== undefined) {
      checked += 1;
      const got = view.state.selection.main.head;
      if (got !== wantCaret) {
        failures.push({ case: `list kinds \u00b7 ${name} (caret)`, want: wantCaret, got });
      }
    }
  };

  // The plain case: the empty line ⏎ ⏎ left the caret on under a list, with the break above it.
  // The break itself is not a place the caret can be (146), so every case here starts from a line
  // that is one: the last line of the note, or the second of two blank lines.
  onBlankLine("a bullet starts on an empty line", "- x\n\n", 3, "Bulleted list",
    "- x\n\n- ", 7);
  onBlankLine("a task starts on an empty line", "- x\n\n", 3, "Task list",
    "- x\n\n- [ ] ", 11);
  onBlankLine("a quote starts on an empty line", "- x\n\n", 3, "Quote",
    "- x\n\n> ", 7);
  // A numbered marker on its own under a bullet item takes a blank line: an empty item cannot
  // interrupt the paragraph inside the item above, so `- x\n1. ` is a lazy continuation to this
  // parser and draws as literal text at the item's text column. Measured, not reasoned.
  onBlankLine("and a numbered item takes a blank line off the list above it", "- x\n", 2,
    "Numbered list", "- x\n\n1. ", 8);

  // The number is the whole point of the button that writes it, and there is no block to read it
  // off — so the count comes from the caret's own line. Anchored on `blocks[0]` this wrote `1.`
  // under a list that had reached two.
  onBlankLine("a numbered item continues the list above it", "1. a\n2. b\n\n", 4,
    "Numbered list", "1. a\n2. b\n\n3. ", 14);
  onBlankLine("and starts at one where there is no list above it", "> q\n\n", 3,
    "Numbered list", "> q\n\n1. ", 8);

  // A paragraph above takes a blank line, or the `-` underlines it into a heading.
  onBlankLine("a paragraph above is separated from the marker", "a\n", 2, "Bulleted list",
    "a\n\n- ", 5);
  // And one below takes a blank line, because the item swallows it once it has text in it.
  onBlankLine("and so is one below", "a\n\n\nb\n", 3, "Bulleted list",
    "a\n\n- \n\nb\n", 5);
  // Nothing is added where the neighbour closes itself.
  onBlankLine("a heading needs no separating", "# h\n", 2, "Bulleted list",
    "# h\n- ", 6);

  // Pressing it again takes it off: a marker-only line **is** a block, so this goes back through
  // the ordinary toggle rather than through anything new.
  set("- x\n\n");
  view.dispatch({ selection: { anchor: view.state.doc.line(2).from } });
  click("Bulleted list");
  click("Bulleted list");
  check("and a second press takes it off again", "- x\n\n");

  // The skip, still doing its job. A range is not a caret, and a blank line inside one is still
  // not a place a marker goes.
  set("a\n\n\nb\n");
  view.dispatch({ selection: { anchor: 2, head: 3 } });
  click("Bulleted list");
  check("a selection of blank lines alone still writes nothing", "a\n\n\nb\n");

  all("and a blank line between two paragraphs is still not an item", "a\n\nb\n",
    ["Bulleted list"], "- a\n\n- b\n");

  // A blank line inside a fence is content (decision 90), not a place between blocks.
  set("```\n\n```\n");
  view.dispatch({ selection: { anchor: view.state.doc.line(2).from } });
  click("Bulleted list");
  check("a blank line inside a code block is left alone", "```\n\n```\n");

  // --- switching an empty item's kind -----------------------------------------------------------
  //
  // Reported as an indent going weird: ⏎ in a bullet list leaves `- `, and Numbered turned it into
  // a line the pane drew as literal text at the item's text column. The bytes were `- what\n1. `
  // and pandoc reads them as two lists — **the pane's own parser does not**, because an empty item
  // cannot interrupt the paragraph inside the item above, and the pane is the thing drawing. So the
  // bytes have to be ones that cannot be read two ways.
  const kindSwap = (name, start, lineNumber, label, want) => {
    set(start);
    view.dispatch({ selection: { anchor: view.state.doc.line(lineNumber).to } });
    click(label);
    check(name, want);
  };

  kindSwap("an empty bullet item becoming numbered takes a blank line", "- what\n- \n", 2,
    "Numbered list", "- what\n\n1. \n");
  kindSwap("Numbered on a `> ` line writes the item inside the quote (150)", "> \n", 1,
    "Numbered list", "> 1. \n");
  kindSwap("Quote on a `1. ` line puts the quote outside (150)", "1. \n", 1,
    "Quote", "> 1. \n");
  kindSwap("and an empty numbered item becoming a bullet", "1. a\n1. \n", 2,
    "Bulleted list", "1. a\n\n- \n");
  // Not asserted from inside a quote: `> q\n1. ` is *already* one block to this parser — the
  // paragraph `q 1.` — so the caret on its second visual line is in the quote, and the button
  // converts the quote, which is what the tree says. The quote's own case is the blank-line one
  // above, which is the reachable one: you cannot get to this document without passing through it.

  // And the three that must **not** gain a line, each for its own reason.
  kindSwap("an item with content interrupts a paragraph on its own", "- what\n1. x\n", 2,
    "Bulleted list", "- what\n- x\n");
  kindSwap("a task marker is not an empty item — `[ ]` is content", "- what\n- \n", 2,
    "Task list", "- what\n- [ ] \n");
  kindSwap("and a heading closes itself", "# h\n- \n", 2,
    "Numbered list", "# h\n1. \n");

  // A quote is a container rather than a kind and interrupts a paragraph happily, so stacking one
  // on an item is unchanged — the case the rule must not catch.
  kindSwap("a quote on a list item still just stacks", "- what\n- x\n", 2,
    "Quote", "- what\n> - x\n");

  // From the keyboard as well, for the reason the block above this one exists: the bar's buttons
  // and ⇧⌘7/8/9 were two implementations of one command, and the matrix only ever pressed buttons.
  set("- x\n\n");
  view.dispatch({ selection: { anchor: view.state.doc.line(3).from } });
  key("7");
  check("⇧⌘7 starts a numbered item on an empty line", "- x\n\n1. ");

  // The pressed state, which is what made the corruption visible. A task is a bullet in the tree,
  // so Bulleted lit alongside Task on every checkbox before this.
  content.dispatchEvent(new KeyboardEvent("keydown", {
    key: ",", metaKey: true, altKey: true, bubbles: true, cancelable: true,
  }));
  const pressed = () => [...bar.querySelectorAll("button")]
    .filter((b) => b.getAttribute("aria-pressed") === "true")
    .map((b) => (b.getAttribute("aria-label") || "").replace(/ .*/, ""))
    .join(",");
  const lit = (name, text, offset, want) => {
    set(text);
    view.dispatch({ selection: { anchor: offset } });
    checked += 1;
    const got = pressed();
    if (got !== want) failures.push({ case: `list kinds \u00b7 ${name}`, want, got });
  };

  lit("a numbered item lights one button", "1. Hi\n", 4, "Numbered");
  lit("a bulleted item lights one button", "- Hi\n", 3, "Bulleted");
  lit("a task lights one button, not two", "- [ ] Hi\n", 7, "Task");
  lit("a nested item lights its own kind", "1. Hi\n   - a\n", 12, "Bulleted");
  lit("a paragraph lights none", "Hi\n", 1, "");

  return { checked, failures };
}

/**
 * The number in the footer, and the press that swaps which number it is.
 *
 * Two things worth pinning. The count is taken over the note **as it reads** — the same plain text
 * `countWords` counts — so making a word bold must not lengthen the note by four characters; a
 * count that moves when you format something is counting the wrong document.
 *
 * And the press must not take focus. The count is a `<span>` outside CodeMirror, so an ordinary
 * click blurs the editor — and an unfocused editor renders the whole note (decision 53), so reading
 * the count would redraw the note under the pointer and put the caret's line back to rendered. The
 * assertion is the caret, because that is what a person would notice.
 */
export async function runFooterCount(view, doc) {
  const failures = [];
  let checked = 0;

  const el = doc.getElementById("word-count");
  const titleEl = doc.getElementById("pane-title");
  const check = (name, want, got) => {
    checked += 1;
    if (got !== want) failures.push({ case: `footer count \u00b7 ${name}`, want, got });
  };
  const settle = () => new Promise((resolve) => setTimeout(resolve, 260));
  const set = async (text) => {
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: text } });
    await settle();
  };
  const press = () =>
    el.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true }));

  // Decision 226 (D9): word count and title updates are deferred off the synchronous edit turn.
  await set("alpha\n");
  const before = el.textContent;
  const titleBefore = titleEl.textContent;
  view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "one two\n" } });
  check("deferred off synchronous edit turn (226)", before, el.textContent);
  check("title deferred off synchronous edit turn (226)", titleBefore, titleEl.textContent);
  await settle();
  check("words to start with", "2 words", el.textContent);
  check("title updates after idle settle (226)", "one two", titleEl.textContent);

  press();
  check("a press swaps it for characters", "7 characters", el.textContent);

  // Markdown is not text somebody typed at the note. `**one**` is the same seven characters.
  await set("**one** two\n");
  check("emphasis does not lengthen the note", "7 characters", el.textContent);

  // A line break is structure, not text: breaking a note into paragraphs does not make it longer.
  await set("one two\n\nthree\n");
  check("nor does a paragraph break", "12 characters", el.textContent);

  // `[[4]](url)` reads `[4]` (265), so its address is not text either.
  await set("[![Build](https://x.com/b.svg)](https://x.com/ci) ok\n");
  check("(265) nor either address of a picture that is a link", "8 characters", el.textContent);
  await set("one[[4]](https://x.com/a#4) two\n");
  check("(265) nor does the address of a link with brackets in its words", "10 characters", el.textContent);

  await set("x\n");
  check("one is singular", "1 character", el.textContent);

  press();
  check("and a second press puts words back", "1 word", el.textContent);
  // 204: Chinese and Japanese are written without spaces, and each character is a word, as Word and
  // Pages count them. The sentence was 1 word.
  await set("今天我们去公园散步，天气很好。\n");
  check("each Chinese character is a word, punctuation none (204)", "13 words", el.textContent);
  await set("用 Pane 写笔记\n");
  check("…and a Latin word among them is one (204)", "5 words", el.textContent);
  await set("Pane的笔记\n");
  check("…with no space between them too (204)", "4 words", el.textContent);
  await set("ひらがなとカタカナ\n");
  check("kana count the same way (204)", "9 words", el.textContent);
  await set("오늘 날씨\n");
  check("Korean is spaced, so it counts by spaces (204)", "2 words", el.textContent);
  check("and the count names nothing on hover", null, el.getAttribute("data-tip"));

  // The one that matters. `preventDefault` on mousedown is what keeps the caret where it was.
  await set("hello there\n");
  view.dispatch({ selection: { anchor: 5 } });
  view.focus();
  press();
  check("the press leaves the caret alone", 5, view.state.selection.main.head);
  press();
  check("and the editor still has focus", true, view.hasFocus);

  return { checked, failures };
}

/**
 * Decision 153: a block is selected from its content, and no command writes a marker.
 *
 * Reported from use: ⌘A on `1. Hi` then ⌘B wrote `**1. Hi**`, which is not a list item at all —
 * the item is gone and the note renames itself after the first line. Two independent faults, so
 * this asserts both halves separately: what ⌘A *selects*, and what a wrap *writes* from a range
 * somebody dragged. Fixing either alone leaves the other way in.
 */
export function runMarkerSelection(view, doc, bar) {
  const failures = [];
  let checked = 0;
  const content = doc.querySelector(".cm-content");
  const check = (name, want, got) => {
    checked += 1;
    if (got !== want) failures.push({ case: `marker selection · ${name}`, want, got });
  };
  const click = (label) => {
    const button = [...bar.querySelectorAll("button")]
      .find((b) => (b.getAttribute("aria-label") || "").startsWith(label));
    if (!button) throw new Error(`no format-bar button named ${label}`);
    button.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true }));
  };
  const set = (text) => {
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: text } });
    view.dispatch({ selection: { anchor: text.length } });
  };
  const selectAll = () => content.dispatchEvent(new KeyboardEvent("keydown", {
    key: "a", metaKey: true, bubbles: true, cancelable: true,
  }));

  // ⌘A, then every inline command, on every kind of line that carries a marker.
  const LINES = [
    ["a numbered item", "1. Hi", "1. "],
    ["a bullet", "- Hi", "- "],
    ["a task", "- [ ] Hi", "- [ ] "],
    ["a quoted line", "> Hi", "> "],
    ["a heading", "# Hi", "# "],
    ["a paragraph", "Hi", ""],
  ];
  const WRAPS = [["Bold", "**Hi**"], ["Italic", "*Hi*"], ["Strikethrough", "~~Hi~~"],
                 ["Inline code", "`Hi`"], ["Highlight", "==Hi=="], ["Underline", "<u>Hi</u>"]];
  for (const [name, line, marker] of LINES) {
    set(line);
    selectAll();
    check(`⌘A on ${name} selects the text, not the marker`, "Hi",
      view.state.doc.sliceString(view.state.selection.main.from, view.state.selection.main.to).trim());
    for (const [label, wrapped] of WRAPS) {
      set(line);
      selectAll();
      click(label);
      check(`⌘A then ${label} on ${name}`, marker + wrapped, view.state.doc.toString());
    }
  }

  // The other half: a range that reaches into the marker span however it was made. ⌘A is not the
  // only way — ⇧Home and a drag from the left edge both start at the line's first byte.
  for (const [name, line, marker] of LINES) {
    set(line);
    view.dispatch({ selection: { anchor: 0, head: line.length } });
    click("Bold");
    check(`a drag from the line start, then Bold, on ${name}`, `${marker}**Hi**`, view.state.doc.toString());
  }

  // ⌘A still steps out. Comparing the block's own start against the selection would have made the
  // second press pick the same block again, because the range it leaves starts past the marker.
  set("1. Hi\n2. There\n");
  view.dispatch({ selection: { anchor: 3 } });
  selectAll();
  check("⌘A takes the item's text", "Hi",
    view.state.doc.sliceString(view.state.selection.main.from, view.state.selection.main.to).trim());
  selectAll();
  check("…and ⌘A again takes the note", view.state.doc.length - 0,
    view.state.selection.main.to - view.state.selection.main.from);
  click("Bold");
  check("…and Bold over the note wraps each item's text", "1. **Hi**\n2. **There**\n", view.state.doc.toString());

  // A nested item steps out to the one holding it, both at their own content.
  set("- a\n  - Hi\n");
  view.dispatch({ selection: { anchor: view.state.doc.toString().indexOf("Hi") } });
  selectAll();
  check("⌘A on a nested item takes its text", "Hi",
    view.state.doc.sliceString(view.state.selection.main.from, view.state.selection.main.to).trim());
  selectAll();
  check("…and ⌘A again takes the item holding it", "a\n  - Hi",
    view.state.doc.sliceString(view.state.selection.main.from, view.state.selection.main.to).trim());

  // 215 / 219: ⌘A never loops on clamped blocks or `---`/`===` under text.
  for (const [label, text, firstSel] of [
    ["=== under text at EOF (plain paragraph, 219)", "para\n\nTitle\n===", "Title\n==="],
    ["--- under text at EOF (paragraph + rule, 219)", "para\n\nTitle\n---", "Title"],
    ["--- under text mid-note (paragraph + rule, 219)", "para\n\nTitle\n---\n\nafter", "Title"],
  ]) {
    set(text);
    view.dispatch({ selection: { anchor: text.indexOf("Title") + 2 } });
    selectAll();
    check(`(215) ⌘A once on ${label} takes its block text only`, firstSel,
      view.state.doc.sliceString(view.state.selection.main.from, view.state.selection.main.to));
    selectAll();
    check(`(215) ⌘A twice on ${label} selects the entire note`, text.length,
      view.state.selection.main.to - view.state.selection.main.from);
  }

  return { checked, failures };
}

export async function run(view, bar, doc) {
  const failures = [];
  let checked = 0;

  for (const suite of [runUndo, runRenumber, runLayout, runBackspace, runTooltips, runListKinds,
                       runFooterCount, runLinkOpening, runPasteLink, runContextMenu, runMarkerSelection, runFindSurvives,
                       runCaretToggles, runSpelling, runPasteHTML, runPreviewStyle]) {
    const result = await suite(view, doc, bar);
    checked += result.checked;
    failures.push(...result.failures);
  }

  {
    const stacking = runStacking(view, bar, doc);
    checked += stacking.checked;
    failures.push(...stacking.failures);
  }

  const click = (label) => {
    const button = [...bar.querySelectorAll("button")]
      .find((b) => (b.getAttribute("aria-label") || "").startsWith(label));
    if (!button) throw new Error(`no format-bar button named ${label}`);
    button.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true }));
  };

  for (const command of COMMANDS) {
    for (const [shape, [anchor, head]] of Object.entries(SHAPES)) {
      const name = `${command} · ${shape}`;
      view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: DOC } });
      view.dispatch({ selection: { anchor, head } });

      click(command);
      const once = view.state.doc.toString();
      // A second press keeps whatever selection the editor mapped, which is what really happens.
      click(command);
      const twice = view.state.doc.toString();

      checked += 2;
      if (once !== EXPECTED[name]) {
        failures.push({ case: name, want: EXPECTED[name], got: once });
      }
      const shouldReverse = !NOT_REVERSIBLE.has(name);
      if (shouldReverse !== (twice === DOC)) {
        failures.push({
          case: `${name} (pressed twice)`,
          want: shouldReverse ? DOC : "anything but the original",
          got: twice,
        });
      }
    }
  }

  return { checked, failures };
}

/**
 * An inline button pressed with a bare caret — decision 165.
 *
 * Written from use, in the order people do it: press, type, press, keep typing. The selection
 * matrix above never had a caret in it, so three faults sat under it: bold, italic, strikethrough,
 * underline and code turned off by *selecting* the word, so the next key replaced it; highlight
 * mistook its own closing `==` for an opener and wrapped again; and ⌘L never turned off at all.
 */
export function runCaretToggles(view, doc, bar) {
  const failures = [];
  let checked = 0;
  const check = (name, want, got) => {
    checked += 1;
    if (got !== want) failures.push({ case: `caret toggle · ${name}`, want, got });
  };
  const click = (label) => {
    const button = [...bar.querySelectorAll("button")]
      .find((b) => (b.getAttribute("aria-label") || "").startsWith(label));
    if (!button) throw new Error(`no format-bar button named ${label}`);
    button.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true }));
  };
  const type = (text) => view.dispatch(view.state.replaceSelection(text));
  const load = (text, caret) => {
    window.paneHost.loadNote("t.md", text, caret, false);
    view.dispatch({ selection: { anchor: caret } });
  };
  const collapsed = () => view.state.selection.main.empty;

  const WRAPS = [
    ["Bold", "**", "**"], ["Italic", "*", "*"], ["Strikethrough", "~~", "~~"],
    ["Underline", "<u>", "</u>"], ["Highlight", "==", "=="], ["Inline code", "`", "`"],
  ];

  for (const [label, open, close] of WRAPS) {
    // Press, type, press, type: the word keeps its style and the typing after it does not.
    load("a \n", 2);
    click(label); type("xy"); click(label);
    check(`${label} · the second press leaves no selection`, true, collapsed());
    type(" z");
    check(`${label} · press, type, press, type`, `a ${open}xy${close} z\n`, view.state.doc.toString());

    // In the middle of a styled word the press takes the style off, and the caret stays put.
    const styled = `a ${open}bold${close} z\n`;
    load(styled, 2 + open.length + 2);
    click(label);
    check(`${label} · mid-word press unwraps`, "a bold z\n", view.state.doc.toString());
    check(`${label} · and leaves no selection`, true, collapsed());
    type("Q");
    check(`${label} · and typing lands where the caret was`, "a boQld z\n", view.state.doc.toString());

    // Two presses on nothing leave nothing behind.
    load("a \n", 2);
    click(label); click(label);
    check(`${label} · two presses with nothing typed`, "a \n", view.state.doc.toString());
  }

  // `[TODO]` has no address to take off. It lost the word (265).
  load("Fix [TODO] now\n", 4);
  view.dispatch({ selection: { anchor: 4, head: 10 } });
  click("Link");
  check("Link · (265) words in brackets are words", "Fix [[TODO]]() now\n", view.state.doc.toString());

  // ⌘L: label, then target, then out — the same keystroke carries you through the link.
  load("a \n", 2);
  click("Link"); type("xy"); click("Link"); type("u"); click("Link"); type(" z");
  check("Link · label, target, out", "a [xy](u) z\n", view.state.doc.toString());

  load("a [bold](u) z\n", 5);
  click("Link");
  check("Link · mid-label press unwraps", "a bold z\n", view.state.doc.toString());
  check("Link · and leaves no selection", true, collapsed());

  load("a \n", 2);
  click("Link"); click("Link");
  check("Link · two presses with nothing typed", "a \n", view.state.doc.toString());

  return { checked, failures };
}

/**
 * An open find bar survives anything that empties a match — decision 164.
 *
 * Found by using it: find open on a match, then ⌘N. The note switch replaced the whole document,
 * every match mapped to an empty range, CodeMirror refused an empty mark decoration and threw out
 * of `loadNote` — so the new note never loaded, and `applyingRemoteEdit` stayed set, so no edit
 * after it ever reached Swift or the disk. Asserted on the **message**, because an edit that never
 * leaves the web layer is exactly what the write model cannot see.
 */
export function runFindSurvives(view, doc) {
  const failures = [];
  let checked = 0;
  const check = (name, want, got) => {
    checked += 1;
    if (got !== want) failures.push({ case: `find survives · ${name}`, want, got });
  };

  const sent = [];
  const host = (window.webkit ??= {});
  const handlers = (host.messageHandlers ??= {});
  const real = handlers.pane;
  handlers.pane = { postMessage: (m) => { sent.push(m); real?.postMessage?.(m); } };

  const content = doc.querySelector(".cm-content");
  const input = doc.querySelector(".find__input");
  const openFind = (query) => {
    content.dispatchEvent(new KeyboardEvent("keydown", {
      key: "f", code: "KeyF", metaKey: true, bubbles: true, cancelable: true,
    }));
    input.value = query;
    input.dispatchEvent(new Event("input", { bubbles: true }));
  };
  const closeFind = () =>
    input.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
  const guarded = (fn) => { try { fn(); return "ok"; } catch (e) { return `threw: ${e.message}`; } };
  const editReachesSwift = () => {
    sent.length = 0;
    view.dispatch({ changes: { from: view.state.doc.length, insert: "Z" } });
    return sent.some((m) => m.type === "edited");
  };

  // A note switch with a match on screen: what ⌘N, ⌘P and an external reload all go through.
  window.paneHost.loadNote("a.md", "one pass here\n", 0, false);
  openFind("pass");
  check("the fixture really has a match", true, !!doc.querySelector(".cm-find-match"));
  check("loading a note over a match does not throw",
    "ok", guarded(() => window.paneHost.loadNote("", "", 0, false)));
  check("and the new note is the one on screen", "", view.state.doc.toString());
  check("and an edit after it still reaches Swift", true, editReachesSwift());
  closeFind();

  // Deleting a whole match by hand empties it the same way, with no note switch involved.
  window.paneHost.loadNote("b.md", "one pass here\n", 0, false);
  openFind("pass");
  check("deleting a whole match does not throw",
    "ok", guarded(() => view.dispatch({ changes: { from: 4, to: 8 } })));
  check("and the deletion happened", "one  here\n", view.state.doc.toString());
  closeFind();

  // (239) Replace writes only over text that matches now, never over where a match used to be.
  const count = () => doc.querySelector(".find__count").textContent;
  const text = () => view.state.doc.toString();
  const replaceWith = (value, all = false) => {
    doc.querySelector("[data-replace-input]").value = value;
    doc.querySelector(all ? "[data-replace-all]" : "[data-replace-one]")
      .dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true }));
  };
  const staged = (note, query) => {
    window.paneHost.loadNote("c.md", note, 0, false);
    openFind(query);
  };

  staged("one pass here\n", "pass");
  window.paneHost.loadNote("d.md", "other text, pass here\n", 0, false);
  check("(239) after a note switch the bar counts the new note", "1 of 1", count());
  replaceWith("X");
  check("(239) and Replace changes only the match in it", "other text, X here\n", text());
  closeFind();

  staged("one pass here\n", "pass");
  window.paneHost.loadNote("d.md", "nothing to find\n", 0, false);
  check("(239) a new note without the word says so", "no matches", count());
  replaceWith("X");
  check("(239) and Replace leaves it byte for byte", "nothing to find\n", text());
  closeFind();

  staged("one pass here\n", "pass");
  view.dispatch({ changes: { from: 4, insert: "Q" } });
  replaceWith("X");
  check("(239) a character typed right before a match survives Replace", "one QX here\n", text());
  closeFind();

  staged("one pass here\n", "pass");
  view.dispatch({ changes: { from: 8, insert: "Q" } });
  replaceWith("X");
  check("(239) a character typed right after a match survives Replace", "one XQ here\n", text());
  closeFind();

  staged("one pass here\n", "pass");
  view.dispatch({ changes: { from: 6, insert: "Q" } });
  replaceWith("X");
  check("(239) a match broken by typing is not replaced", "one paQss here\n", text());
  closeFind();

  // İ lowercases to two code units, so offsets found in lowercased text run ahead of the note.
  staged("\u0130\u0130 foo bar\n", "foo");
  replaceWith("X");
  check("(239) a letter that grows in lowercase does not shift Replace", "\u0130\u0130 X bar\n", text());
  closeFind();
  staged("\u0130\u0130 foo bar\n", "foo");
  replaceWith("X", true);
  check("(239) nor Replace all", "\u0130\u0130 X bar\n", text());
  closeFind();

  handlers.pane = real;
  return { checked, failures };
}

/** Decisions 255 and 256: which text is sent to be checked, and what is drawn of the answer. */
export async function runSpelling(view, doc) {
  const failures = [];
  let checked = 0;
  const check = (name, want, got) => {
    checked += 1;
    if (JSON.stringify(got) !== JSON.stringify(want)) failures.push({ case: `spelling · ${name}`, want: JSON.stringify(want), got: JSON.stringify(got) });
  };
  const wait = (ms) => new Promise((done) => setTimeout(done, ms));
  const sent = [];
  const handlers = ((window.webkit ?? (window.webkit = {})).messageHandlers ??= {});
  const real = handlers.pane;
  handlers.pane = { postMessage: (m) => { sent.push(m); real?.postMessage?.(m); } };
  const asks = () => sent.filter((m) => m.type === "spellCheck");
  const load = (text, name = "spell.md") => { window.paneHost.loadNote(name, text, text.length, false); sent.length = 0; };
  const drawn = () => [...doc.querySelectorAll(".pane-misspelled")].map((el) => el.textContent);
  const at = (word) => view.state.doc.toString().indexOf(word);
  const range = (word) => [at(word), at(word) + word.length];
  /** Answers the last question as Swift would. */
  const answer = (...words) => window.paneHost.showSpelling(asks().at(-1).generation, words.map(range));

  window.paneHost.applySettings({ checkSpelling: false });
  window.paneHost.setFocused(true);
  load("I recieve teh parcel\n");
  await wait(650);
  check("switched off, nothing is ever asked", 0, asks().length);

  window.paneHost.applySettings({ checkSpelling: true });
  await wait(650);
  check("switched on, the text on screen is asked about once", 1, asks().length);

  const text = "I recieve `teh code` and [teh link](https://exmaple.com) https://exmaple.org teh end\n\n```\nteh fence\n```\n\nwrold\n";
  load(text);
  await wait(650);
  const asked = asks().at(-1).chunks;
  check("code, links and addresses are blanked, and offsets hold",
    text.replace("`teh code`", (m) => " ".repeat(m.length)).replace("[teh link](https://exmaple.com) https://exmaple.org", (m) => " ".repeat(m.length)).replace("```\nteh fence\n```", "   \n         \n   "),
    " ".repeat(0) + asked.map((c) => c.text).join(""));

  const before = view.state.doc.toString();
  const height = doc.querySelector(".cm-line").getBoundingClientRect().height;
  sent.length = 0;
  window.paneHost.showSpelling(0, [range("recieve")]);
  check("an answer about older text draws nothing", [], drawn());
  load(text); await wait(650);
  const generation = asks().at(-1).generation;
  sent.length = 0;
  window.paneHost.showSpelling(generation, [range("recieve"), range("wrold")]);
  check("the misspelled words are marked", ["recieve", "wrold"], drawn());
  check("with dots in the accent", ["underline", "dotted", "rgb(201, 138, 31)"],
    ((s) => [s.textDecorationLine, s.textDecorationStyle, s.textDecorationColor])(getComputedStyle(doc.querySelector(".pane-misspelled"))));
  check("and the line is no taller", height, doc.querySelector(".cm-line").getBoundingClientRect().height);
  check("nothing is written and the note is the same", [0, before], [sent.filter((m) => m.type === "edited").length, view.state.doc.toString()]);
  window.paneHost.undo?.();

  // Offered from the menu, one step, written.
  const word = doc.querySelector(".pane-misspelled").getBoundingClientRect();
  const rclick = (x, y) => doc.elementFromPoint(x, y).dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: x, clientY: y }));
  rclick(word.left + word.width / 2, word.top + word.height / 2);
  check("(256) a right-click on a marked word names it", "recieve", sent.filter((m) => m.type === "contextWord").at(-1)?.word);
  window.paneHost.replaceMisspelling("something else", "no");
  check("(256) a pick for another word changes nothing", before, view.state.doc.toString());
  sent.length = 0;
  window.paneHost.replaceMisspelling("recieve", "receive");
  check("(256) a pick replaces the word", before.replace("recieve", "receive"), view.state.doc.toString());
  check("(256) …and is sent to be written", true, sent.some((m) => m.type === "edited"));
  check("(256) …the caret after it", at("receive") + 7, view.state.selection.main.head);
  view.contentDOM.dispatchEvent(new KeyboardEvent("keydown", { key: "z", code: "KeyZ", keyCode: 90, metaKey: true, bubbles: true, cancelable: true }));
  check("(256) …and one ⌘Z puts the old word back", before, view.state.doc.toString());
  const plain = doc.querySelectorAll(".cm-line")[0].getBoundingClientRect();
  rclick(plain.left + 8, plain.top + plain.height / 2);
  check("(256) a right-click elsewhere names nothing", "", sent.filter((m) => m.type === "contextWord").at(-1)?.word);

  // The word being typed is not judged; leaving it is what finishes it.
  load("start ");
  const type = (t) => view.dispatch({ changes: { from: view.state.selection.main.head, insert: t }, selection: { anchor: view.state.selection.main.head + t.length }, userEvent: "input.type" });
  type("teh");
  await wait(650);
  answer("teh");
  check("a word the caret is still at the end of is not marked", [], drawn());
  view.dispatch({ selection: { anchor: 0 } });
  check("…and is once the caret leaves it", ["teh"], drawn());
  view.dispatch({ changes: { from: 0, insert: "re" }, selection: { anchor: 2 } });
  check("typing before a mark carries it along", ["teh"], drawn());
  view.dispatch({ changes: { from: at("teh") + 1, insert: "x" }, selection: { anchor: 0 } });
  view.dispatch({ selection: { anchor: 1 } });
  check("changing the word takes its mark away", [], drawn());

  // Flagged, but not a word anybody spelled.
  const odd = "un**bold**ed livePreview foo_bar ~/dotfils/x notes.mdd realy\n";
  load(odd); await wait(650);
  answer("ed livePreview".slice(0, 2), "livePreview", "foo", "dotfils", "mdd", "realy");
  check("half a word, camelCase, identifiers and paths are left alone", ["realy"], drawn());
  load("another\n", "other.md");
  check("another note starts with none", [], drawn());

  await wait(650);
  sent.length = 0;
  window.paneHost.paneHidden();
  view.dispatch({ changes: { from: 0, insert: "teh " } });
  await wait(650);
  check("a hidden pane asks nothing", 0, asks().length);
  window.paneHost.setFocused(true);
  await wait(650);
  check("…and asks when it is back", 1, asks().length);
  answer("teh");
  window.paneHost.applySettings({ checkSpelling: false });
  check("switching it off clears the marks", [], drawn());

  window.paneHost.applySettings({ checkSpelling: true });
  load(`${"x".repeat(60000)} teh end\n`);
  await wait(650);
  const started = performance.now();
  answer("teh");
  const took = performance.now() - started;
  check("(262) a very long word before it costs nothing", "under 500 ms", took < 500 ? "under 500 ms" : `${Math.round(took)} ms`);
  window.paneHost.applySettings({ checkSpelling: false });

  handlers.pane = real;
  return { checked, failures };
}

/**
 * ⌘-click follows a link — decision 138.
 *
 * The invariant this is really guarding is one sentence: **what opens is exactly what renders as
 * `.pane-link`.** So the first half asserts every form by hand, and the second half sweeps the
 * painted `.pane-link` spans and requires every one of them to open — which is the assertion that
 * would have caught decision 121's empty-span fault a release early, and is the one that will fail
 * if a new construct is given the accent without being given the gesture.
 *
 * Asserted on the **message**, like the switcher's height cases: whether the browser actually opens
 * is `LinkTarget`'s question and is tested in PaneKit. What this owns is which text gets handed
 * over, and from where.
 */
export function runLinkOpening(view, doc) {
  const failures = [];
  let checked = 0;

  const check = (name, want, got) => {
    checked += 1;
    if (got !== want) failures.push({ case: `link · ${name}`, want, got });
  };

  const sent = [];
  const host = (window.webkit ??= {});
  const handlers = (host.messageHandlers ??= {});
  const real = handlers.pane;
  handlers.pane = { postMessage: (m) => { sent.push(m); real?.postMessage?.(m); } };

  const set = (text) => {
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: text } });
    // Park the caret clear of every link: the caret's own line goes raw (decision 57), which drops
    // the `.pane-link` marks the sweep below counts.
    view.dispatch({ selection: { anchor: view.state.doc.length } });
  };

  /** ⌘-click at a document offset, and return the target that was sent — or null. */
  const cmdClick = (pos, { meta = true } = {}) => {
    sent.length = 0;
    const at = view.coordsAtPos(pos);
    if (!at) return { target: "no coords", head: view.state.selection.main.head };
    const event = new MouseEvent("mousedown", {
      bubbles: true, cancelable: true, metaKey: meta, button: 0, detail: 1,
      clientX: (at.left + at.right) / 2, clientY: (at.top + at.bottom) / 2,
    });
    view.contentDOM.dispatchEvent(event);
    document.dispatchEvent(new MouseEvent("mouseup", {
      bubbles: true, cancelable: true, metaKey: meta, button: 0, detail: 1,
      clientX: (at.left + at.right) / 2, clientY: (at.top + at.bottom) / 2,
    }));
    const message = sent.find((m) => m.type === "openLink");
    return { target: message ? message.target : null, head: view.state.selection.main.head };
  };
  const cmdClickAt = (pos, opts) => cmdClick(pos, opts).target;

  const DOC = [
    "labelled [Anthropic](https://www.anthropic.com) here",
    "autolink <https://example.com/one>",
    "bare https://example.com/two",
    "host www.example.com stop",
    "address a@b.com stop",
    "image ![alt](https://example.com/pic.png) stop",
    "reference [text][ref] stop",
    "shortcut [ref] stop",
    "folded [TEXT][Ref] stop",
    "dangling [text][nope] stop",
    "disallowed xmpp:a@b.com and <ftp://example.com/file> and [local](file:///etc/passwd) stop",
    "plain prose with no link at all",
    "",
    "[ref]: https://example.com/def",
    "",
  ].join("\n");
  set(DOC);

  const at = (needle, offset = 1) => DOC.indexOf(needle) + offset;

  // The three forms the report named.
  check("a label carries its target", "https://www.anthropic.com", cmdClickAt(at("Anthropic")));
  check("an autolink opens", "https://example.com/one", cmdClickAt(at("https://example.com/one")));
  check("a bare url opens", "https://example.com/two", cmdClickAt(at("https://example.com/two")));

  // The two the report did not think of, and the reason `LinkTarget.normalise` exists.
  check("a www host opens", "www.example.com", cmdClickAt(at("www.example.com")));
  check("an address opens", "a@b.com", cmdClickAt(at("a@b.com")));

  // Clicking the target half of a link, not its label, is the same link.
  check("the raw target is the same link", "https://www.anthropic.com",
        cmdClickAt(at("https://www.anthropic.com")));

  // Decision 121: an image renders as its own markdown, so nothing in it is a link.
  check("an image url is text", null, cmdClickAt(at("https://example.com/pic.png")));
  check("image alt text is text", null, cmdClickAt(at("alt](")));

  // A reference link's target lives in a definition line, so it is looked up rather than declined
  // — it is painted with the accent like any other link, and the note does contain its target.
  check("a reference link resolves", "https://example.com/def", cmdClickAt(at("text][ref]")));
  check("a definition's target opens", "https://example.com/def",
        cmdClickAt(at("https://example.com/def")));

  // The shortcut spelling carries no LinkLabel at all, and CommonMark folds case when it matches
  // one label against another.
  check("a shortcut reference resolves", "https://example.com/def", cmdClickAt(at("[ref] stop") + 2));
  check("a label matches however it is cased", "https://example.com/def",
        cmdClickAt(at("TEXT][Ref]")));

  // No definition in the note means no target in the note. Nothing to open, so nothing happens.
  check("a reference with no definition does nothing", null, cmdClickAt(at("text][nope]")));

  // Decision 211: unallowed schemes (`xmpp:`, `ftp:`, `file:`) neither open nor swallow the click
  // — the caret falls through to where the pointer clicked.
  for (const [label, needle] of [
    ["xmpp autolink", "xmpp:a@b.com"],
    ["ftp angle autolink", "ftp://example.com/file"],
    ["file markdown link", "local](file:///etc/passwd)"],
  ]) {
    view.dispatch({ selection: { anchor: view.state.doc.length } });
    const res = cmdClick(at(needle));
    check(`${label} sends nothing (211)`, null, res.target);
    check(`${label} lets the caret fall through (211)`, true, res.head < view.state.doc.length);
  }
  view.dispatch({ selection: { anchor: view.state.doc.length } });

  check("prose is not a link", null, cmdClickAt(at("plain prose")));

  // The report's third bullet: the caret's own line shows raw source (decision 57), so the label
  // and the target are both on screen as themselves. Both halves are the same link.
  {
    const label = at("Anthropic");
    view.dispatch({ selection: { anchor: label } });
    check("on the caret's own line, the label opens", "https://www.anthropic.com",
          cmdClickAt(label));
    check("and so does the target beside it", "https://www.anthropic.com",
          cmdClickAt(at("https://www.anthropic.com")));
    view.dispatch({ selection: { anchor: view.state.doc.length } });
  }

  // Without the modifier nothing is sent at all, and CodeMirror keeps the click.
  check("a plain click sends nothing", null, cmdClickAt(at("Anthropic"), { meta: false }));

  // The invariant, swept over what was actually painted rather than over the tree.
  {
    const painted = () => {
      view.dispatch({ selection: { anchor: view.state.doc.length } });
      return [...view.contentDOM.querySelectorAll(".pane-link")];
    };
    const spans = painted();
    const missed = [];
    for (let i = 0; i < spans.length; i++) {
      // Read afresh with the caret away each time: a click that opens nothing places the caret,
      // and the line it lands on reveals its source and repaints its spans (206).
      const span = painted()[i];
      const name = span.textContent;
      const box = span.getBoundingClientRect();
      if (box.width === 0) { missed.push(`${name} (empty span)`); continue; }
      sent.length = 0;
      const at = { bubbles: true, cancelable: true, metaKey: true, button: 0, detail: 1,
        clientX: box.left + box.width / 2, clientY: box.top + box.height / 2 };
      view.contentDOM.dispatchEvent(new MouseEvent("mousedown", at));
      document.dispatchEvent(new MouseEvent("mouseup", at));
      if (!sent.some((m) => m.type === "openLink")) missed.push(name);
    }
    // Exactly one exception, named rather than tolerated: `[text][nope]` has no definition in the
    // note, so there is no target to open. It is painted as a link because `@lezer/markdown` does
    // not track definitions — CommonMark says an unresolved reference is not a link at all — and
    // that is a rendering question for another day, not something this gesture can fix.
    //
    // **The name it is missed under used to be `[nope]`, and that was an artifact of this loop.**
    // Every click here moves the selection, which rebuilds the decorations, so `spans` is a list
    // collected before the first click and read after the last — and the entries whose lines got
    // re-revealed along the way were detached elements by then, reporting `w=0` at the origin. The
    // one for this construct was the label half alone. Since a range selection stopped revealing
    // the source of everything it spans, the loop no longer churns the DOM under itself and the
    // construct is what it renders as: one span, `text[nope]`, still the only one that opens
    // nothing. Same exception, honestly named.
    check("every painted link opens, bar the one with no target", "text[nope]", missed.join(", "));
    // Guards the sweep itself: if the accent stopped being painted, the loop above would pass by
    // having nothing to do. Six constructs carry `.pane-link` in this fixture.
    check("and the sweep had links to sweep", true, spans.length >= 9);
  }

  handlers.pane = real;
  return { checked, failures };
}

/** Decision 258: the note in Settings is laid out by the page, so it follows whatever the page does. */
export function runPreviewStyle(view, doc) {
  const failures = [];
  let checked = 0;
  const check = (name, want, got) => {
    checked += 1;
    if (JSON.stringify(got) !== JSON.stringify(want)) failures.push({ case: `preview · ${name}`, want: JSON.stringify(want), got: JSON.stringify(got) });
  };
  const before = doc.body.innerHTML.length;
  const look = (settings) => {
    window.paneHost.applySettings({ appearance: "light", accent: "#c98a1f", textSize: 15, themeCSS: "", ...settings });
    return window.paneHost.previewStyle(460);
  };
  const plain = look({});
  check("the five pieces of text", ["Trip to Kyoto", "Hotel near ", "the station", "Ask Dana about the budget", "Trains stop at midnight."], plain.texts.map((t) => t.text));
  check("down the page in order", true, [0, 1, 3, 4].every((n, i, all) => i === 0 || plain.texts[n].y > plain.texts[all[i - 1]].y + 10));
  check("body text at the size in Settings", 15, plain.texts[1].size);
  check("a done task is struck through", [false, true], [plain.texts[1].strike, plain.texts[3].strike]);
  check("bullet, box, tick and quote bar, all with a size", [4, true], [plain.shapes.length, plain.shapes.every((s) => s.w > 1 && s.h > 1)]);
  check("the bullet is the accent", [201, 138, 31], plain.shapes[0].color.slice(0, 3).map((c) => Math.round(c * 255)));
  check("another accent moves it", [82, 88, 201], look({ accent: "#5258c9" }).shapes[0].color.slice(0, 3).map((c) => Math.round(c * 255)));
  check("the text size moves the text", 24, look({ textSize: 24 }).texts[1].size);
  check("(259) a heading keeps its size against the text", [27, 43, 16], [15, 24, 9].map((textSize) => Math.round(look({ textSize }).texts[0].size)));
  const dark = look({ appearance: "dark" });
  check("dark is light text on a dark page", [true, true], [dark.texts[1].color[0] > 0.8, dark.background[0] < 0.2]);
  check("a theme of one's own shows", ["Georgia", 21], ((s) => [s.texts[1].families[0], s.texts[1].size])(look({ themeCSS: ".cm-editor .cm-content { font-family: Georgia, serif; font-size: 21px; }" })));
  look({});
  check("nothing is left in the page", before, doc.body.innerHTML.length);
  return { checked, failures };
}

/** Decision 257: formatting copied from another app arrives as markdown. */
export function runPasteHTML(view) {
  const failures = [];
  let checked = 0;
  const check = (name, want, got) => {
    checked += 1;
    if (got !== want) failures.push({ case: `paste-html · ${name}`, want: JSON.stringify(want), got: JSON.stringify(got) });
  };
  /** `|` in `note` is the caret; two are a selection. `false` means it was left to paste as plain text. */
  const paste = (note, html, plain) => {
    const from = note.indexOf("|");
    const rest = note.replace("|", "");
    const to = rest.indexOf("|") < 0 ? from : rest.indexOf("|");
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: rest.replace("|", "") }, selection: { anchor: from, head: to } });
    const before = view.state.doc.toString();
    const text = plain ?? new DOMParser().parseFromString(html.replace(/<(\/?(p|li|h\d|tr|pre|td|th|br|hr|div)\b)/g, " <$1"), "text/html").body.textContent;
    const event = new Event("paste", { bubbles: true, cancelable: true });
    let asked = false;
    Object.defineProperty(event, "clipboardData", { value: { getData: (type) => {
      if (type === "text/html") asked = true;
      return type === "text/plain" ? text : type === "text/html" ? html : "";
    } } });
    // Seen on its way back up: a paste this declined is CodeMirror's own, which is not what is measured.
    let handled = view.state.doc.toString();
    view.contentDOM.dispatchEvent(event);
    handled = view.state.doc.toString();
    const { head } = view.state.selection.main;
    return { doc: handled, shown: handled.slice(0, head) + "|" + handled.slice(head), before, plain: handled === before.slice(0, from) + text + before.slice(to), asked };
  };
  const gives = (name, html, want, note = "|") => check(name, want, paste(note, html).shown);
  const undo = () => view.contentDOM.dispatchEvent(new KeyboardEvent("keydown", { key: "z", code: "KeyZ", metaKey: true, keyCode: 90, bubbles: true, cancelable: true }));

  const sp = '<span class="Apple-converted-space">\u00a0</span>';
  gives("heading, bold, link and nested list, as WebKit hands them over",
    `<head><meta charset="UTF-8"></head><h2 style="font-style: normal; white-space: normal;">Kyoto guide</h2><p style="font-weight: 400;">Take the${sp}<strong>Haruka</strong>${sp}<em>express</em>${sp}from${sp}<a href="https://example.com/haruka">Kansai Airport</a>.</p><ul><li>Buy an${sp}<code>ICOCA</code>${sp}card</li><li>Pack light<ul><li>One bag</li></ul></li></ul>`,
    "## Kyoto guide\n\nTake the **Haruka** *express* from [Kansai Airport](https://example.com/haruka).\n\n- Buy an `ICOCA` card\n- Pack light\n  - One bag|");
  gives("numbered list, nested under its own text", "<ol start=3><li>Land<ul><li>Bags</li></ul></li><li>Train</li></ol>", "3. Land\n   - Bags\n4. Train|");
  gives("task list", '<ul><li><input type="checkbox" checked> done</li><li><input type="checkbox"> open</li></ul>', "- [x] done\n- [ ] open|");
  gives("quote with two paragraphs and a list", "<blockquote><p>One</p><p>Two</p><ul><li>a</li><li>b</li></ul></blockquote>", "> One\n>\n> Two\n>\n> - a\n> - b|");
  gives("a table", "<table><thead><tr><th>Day</th><th>Plan</th></tr></thead><tbody><tr><td>Fri</td><td><b>Fly</b></td></tr></tbody></table>", "| Day | Plan |\n| --- | --- |\n| Fri | **Fly** ||");
  gives("a table with a bar in a cell keeps its rows and writes no backslash", "<table><tr><td>a|b</td><td>c</td></tr><tr><td>d</td><td>e</td></tr></table>", "a|b\tc\nd\te|");
  gives("a table used for layout is its contents", "<table><tr><td><h1>T</h1><p>x</p></td></tr></table>", "# T\n\nx|");
  gives("a code block between text, the caret under it", "<p>Run <b>this</b></p><pre><code>a  b\n  c\n</code></pre>", "Run **this**\n\n```\na  b\n  c\n```\n|");
  gives("a code block holding a fence gets a longer one", "<p>x</p><pre>```\ny\n```</pre>", "x\n\n````\n```\ny\n```\n````\n|");
  gives("code in a list comes out after its item, and the count goes on", "<ol><li>one<pre>c</pre></li><li>two</li></ol>", "1. one\n\n```\nc\n```\n\n2. two|");
  gives("a rule between paragraphs", "<p>a</p><hr><p>b</p>", "a\n\n---\n\nb|");
  gives("never a rule first (159)", "<hr><h1>b</h1>", "# b|");
  gives("strike, highlight and underline", "<p><s>a</s> <mark>b</mark> <u>c</u></p>", "~~a~~ ==b== <u>c</u>|");
  gives("a line break is a line break", "<p><b>a</b><br>b</p>", "**a**\nb|");
  gives("two line breaks part paragraphs", "<b>a</b><br><br>b", "**a**\n\nb|");
  gives("bold in a heading is the heading", "<h1><b>Big</b> <i>word</i></h1>", "# Big *word*|");
  gives("a heading's own ¶ link is dropped", '<h2>Install<a href="https://e.com/#i">¶</a></h2>', "## Install|");
  gives("marks inside marks", "<p><b>a <i>b</i> c</b> <a href='https://e.com'>x <b>y</b></a></p>", "**a *b* c** [x **y**](https://e.com)|");
  gives("spaces at the edge of bold go outside it", "<p>a<b> b </b>c</p>", "a **b** c|");
  gives("bold that would not read as bold leaves no stars", "<p><b>foo:</b>bar <i>x</i></p>", "foo:bar *x*|");
  gives("…nor in Chinese", "<p><b>你好。</b>世界 <i>x</i></p>", "你好。世界 *x*|");
  gives("bold in Chinese that does", "<p><b>你好</b>世界</p>", "**你好**世界|");
  gives("a link that is its own address is written bare", '<p><b>a</b> <a href="https://e.com/">https://e.com</a></p>', "**a** https://e.com|");
  gives("a link with an odd address", '<p><a href="https://e.com/a b(c">odd</a></p>', "[odd](https://e.com/a%20b%28c)|");
  gives("a link Pane would not open keeps its words", '<p><b>a</b> <a href="javascript:alert(1)">bad</a> <a>none</a></p>', "**a** bad none|");
  gives("an emoji picture stays, another goes", '<p><b>a</b> <img alt="😀" src="x"> <img alt="A chart" src="y">b</p>', "**a** 😀 b|");

  gives("Google Docs: the bold wrapper is not bold, split bold is one",
    `<b style="font-weight: normal;"><h2><span style="font-weight: 400;">Plan</span></h2><p><span style="font-weight: 400;">Meet${sp}</span><span style="font-weight: 700;">An</span><span style="font-weight: 700;">na${sp}</span><span style="font-style: italic; font-weight: 400;">today</span></p><br><ul><li><p><span>one</span></p></li><ul><li><p>two</p></li></ul></ul></b><span></span>`,
    "## Plan\n\nMeet **Anna** *today*\n\n- one\n  - two|");
  gives("rich text: a nested list beside its item, the link's own underline ignored",
    '<p><b>Kyoto</b></p>\n<ul>\n<li><span>Buy</span></li>\n<ul>\n<li><a href="https://e.com"><span style="text-decoration: underline ;">bag</span></a></li>\n</ul>\n</ul>',
    "**Kyoto**\n\n- Buy\n  - [bag](https://e.com)|");
  gives("Word: list paragraphs are a list",
    '<p class="MsoListParagraph" style="mso-list:l0 level1 lfo1"><span style="mso-list:Ignore">·  </span>one</p><p style="mso-list:l0 level2 lfo1"><span style="mso-list:Ignore">o  </span>two</p><p style="mso-list:l0 level1 lfo1"><span style="mso-list:Ignore">·  </span>three</p>',
    "- one\n  - two\n- three|");

  // Where it lands.
  const list = "<ul><li>a</li><li>b</li></ul>";
  gives("one paragraph goes in at the caret", "<p>big <b>red</b></p>", "a big **red**| dog", "a | dog");
  gives("over a selection", "<b>red</b>", "a **red**| dog", "a |blue| dog");
  gives("a list after words starts its own block", list, "words\n\n- a\n- b|", "words|");
  gives("…and what followed stays apart", list, "one\n\n- a\n- b\n\n|two", "one|two");
  gives("a line above and a line below", `<h2>H</h2>${list}`, "one\n\n## H\n\n- a\n- b\n\n|two", "one\n\n|two");
  gives("…from the end of the line above", list, "one\n\n- a\n- b|\n\ntwo", "one|\n\ntwo");
  gives("…and onto a line right against the next", list, "one\n\n- a\n- b|\n\n- c", "one|\n- c");
  gives("a list in an empty item takes its place", list, "- x\n- a\n- b|", "- x\n- |");
  gives("a list after an item's words is more items", list, "- x\n- a\n- b|", "- x|");
  gives("…at the depth it was pasted", list, "- x\n  - y\n  - a\n  - b|", "- x\n  - y|");
  gives("a heading and text in an item are its text", "<h2>H</h2><p>t</p>", "- H\n  t|", "- |");
  gives("in a quote every line is quoted", `<p>p</p>${list}`, "> x p\n>\n> - a\n> - b|", "> x |");
  gives("a heading over an empty heading", "<h2>H</h2><p>t</p>", "## H\n\nt|", "# |");

  // Left alone.
  const alone = (name, note, html, plain) => check(`${name} is pasted plain`, true, paste(note, html, plain).plain);
  alone("VS Code", "|", '<div style="font-family: Menlo, Monaco, monospace; font-weight: normal; white-space: pre;"><div><span style="font-weight: bold;">const</span><span> x</span></div></div>', "const x");
  alone("JetBrains", "|", '<pre style="font-family:\'JetBrains Mono\',monospace;"><b>val</b> x</pre>', "val x");
  alone("text with no formatting", "|", "<p>one</p><p>two</p>", "one\n\ntwo");
  alone("formatting inside a code block", "```\n|\n```", "<b>x</b>", "x");
  alone("…inside inline code", "a `b|c` d", "<b>x</b>", "x");
  alone("…inside bold", "**b|c**", "<b>x</b>", "x");
  alone("…inside front matter", "---\ntitle: |\n---\n", "<b>x</b>", "x");
  alone("a copy with no formatting on it", "|", "", "# as it was\n");
  alone("html that lost some of the words", "|", "<b>one</b>", "one two three four five six");
  alone("html nested past reason", "|", "<div>".repeat(400) + "<b>x</b>", "x");
  gives("broken html is read as a browser would", "<p><b>a<p>b", "**a**\n\n**b**|");

  // One step, and nothing in it runs.
  view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "" } });
  view.dispatch({ changes: { from: 0, insert: "typed" }, selection: { anchor: 5 }, userEvent: "input.type" });
  const event = new Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(event, "clipboardData", { value: { getData: (t) => (t === "text/html" ? list : "a b") } });
  view.contentDOM.dispatchEvent(event);
  check("pasted straight after typing", "typed\n\n- a\n- b", view.state.doc.toString());
  undo();
  check("one ⌘Z takes back the paste and not the typing", "typed", view.state.doc.toString());

  delete window.pwned;
  const loads = performance.getEntriesByType("resource").length;
  paste("|", '<p><b>x</b><img src="https://example.invalid/x.png" onerror="window.pwned=1"><script>window.pwned=2</script></p>', "x");
  check("a script or a picture in it does nothing", "undefined 0", `${typeof window.pwned} ${performance.getEntriesByType("resource").length - loads}`);
  const odd = "# not a heading, 5 * 3, 1986. A year, <div>, a_b_c";
  check("no backslash is ever written", `**b** ${odd}`, paste("|", `<p><b>b</b> ${odd.replace("<", "&lt;")}</p>`).doc);

  // (262) What a review found before 0.8.0.
  const page = "<h2>Plan</h2><p>First.</p><p>Second.</p><table><tr><td>A</td><td>B</td></tr><tr><td>1</td><td>2</td></tr></table>";
  const whole = "## Plan\n\nFirst.\n\nSecond.\n\n| A | B |\n| --- | --- |\n| 1 | 2 |";
  check("(262) over a whole list, the page keeps its shape", whole, paste("|- old one\n- old two|", page).doc);
  check("(262) over a whole quote too", whole, paste("|> old|", page).doc);
  check("(262) a list over a whole item stays one list", "- a\n- x\n- y\n- c", paste("- a\n|- b|\n- c", "<ul><li>x</li><li>y</li></ul>").doc);
  check("(262) a table's caption comes with it", "Results\n\n| A | B |\n| --- | --- |\n| 1 | 2 |",
    paste("|", "<table><caption>Results</caption><tr><td>A</td><td>B</td></tr><tr><td>1</td><td>2</td></tr></table>").doc);
  check("(262) a cell over two rows keeps the columns", "| Region | Year | Sales |\n| --- | --- | --- |\n| North | 2024 | 10 |\n|  | 2025 | 20 |\n| South | 2025 | 7 |",
    paste("|", "<table><tr><th>Region</th><th>Year</th><th>Sales</th></tr><tr><td rowspan=2>North</td><td>2024</td><td>10</td></tr><tr><td>2025</td><td>20</td></tr><tr><td>South</td><td>2025</td><td>7</td></tr></table>").doc);
  const yaml = "server:\n  port: 80\n  hosts:\n    - a";
  check("(262) indented lines outside a code block paste as plain text", true, paste("|", `<p><b>Config</b></p><div style="white-space:pre-wrap">${yaml}</div>`, `Config\n\n${yaml}`).plain);
  check("(262) and so does indented code a line at a time", true,
    paste("|", '<p><b>def</b> f:</p><p><span style="font-family:Courier New;white-space:pre-wrap">    if x:</span></p>', "def f:\n    if x:").plain);
  check("(262) an indented first line of prose does not", "**A** b\n\nIn this essay", paste("|", '<p><b>A</b> b</p><p><span style="white-space:pre-wrap">    In this essay</span></p>').doc);
  check("(262) a list that starts at an item's own number", "5. five\n6. six", paste("|", "<ol><li value=5>five</li><li>six</li></ol>").doc);
  check("(262) spaces before a line break go, and only those", "**a** b\nc  d", paste("|", '<p style="white-space:pre-wrap"><b>a</b> b  <br>c  d </p>').doc);
  // (263) What real pages copied from Chrome found.
  const inside = (inner) => `<head><meta charset="UTF-8"></head><html><body><div class="navbox"><table><tbody><tr hidden="until-found"><td><ul><li><html><body>${inner}</body></html></li></ul></td></tr></tbody></table></div></body></html>`;
  const ending = "<h2>History</h2><p>It <b>began</b>.</p><ul><li>one</li><li>two</li></ul>";
  gives("(263) a copy ending in a list, which WebKit puts whole inside that list", inside(ending), "## History\n\nIt **began**.\n\n- one\n- two|");
  gives("(263) …and inside another of the same", inside(inside(ending)), "## History\n\nIt **began**.\n\n- one\n- two|");
  gives("(263) a page about <html> is read as it is", "<p>The <b>tag</b> <code>&lt;html&gt;</code></p><ul><li>x</li></ul>", "The **tag** `<html>`\n\n- x|");
  gives("(263) a heading the page draws bold is a heading", '<h1 style="font-weight: 600;">Pane <span style="font-weight: 600;">app</span></h1><p>x</p>', "# Pane app\n\nx|");
  gives("(263) and so is a table's header", '<table><tr><th style="font-weight: 600;">A</th><th style="font-weight: 600;">B</th></tr><tr><td>1</td><td style="font-weight: 600;">2</td></tr></table>', "| A | B |\n| --- | --- |\n| 1 | **2** ||");
  gives("(263) Chinese with links in the middle of a sentence", '<h2>简介</h2><p>Markdown是一种<a href="https://e.com/a_(b)">轻量级</a><a href="https://e.com/c">标记语言</a>，创始人为<a href="https://e.com/d">约翰</a>。<sup><a href="https://e.com/#1">[1]</a></sup></p>',
    "## 简介\n\nMarkdown是一种[轻量级](https://e.com/a_(b))[标记语言](https://e.com/c)，创始人为[约翰](https://e.com/d)。[[1]](https://e.com/#1)|");
  gives("(263) a link on part of a word", '<p>Two <a href="https://e.com">note</a>s, un<a href="https://e.com">do</a>ne</p>', "Two [note](https://e.com)s, un[do](https://e.com)ne|");
  alone("(263) a sentence that went missing beside a link is still noticed", "|", '<p><a href="https://e.com">你好</a>世界</p>', "你好世界，今天天气很好，我们去公园散步，然后回家");
  // (266) What pages with buttons, badges and code on them found, copied from Chrome and Safari.
  const copy = (name, html, plain, want) => check(`(266) ${name}`, want, paste("|", html, plain).shown);
  copy("a button's label, and a word the page sets in capitals, are not lost words",
    '<h2>Syntax</h2><div><span>JS</span><button><span>Copy</span></button></div><pre><code>map(f)</code></pre>',
    "Syntax\njs\nCopy\nmap(f)", "## Syntax\n\nJS\n\n```\nmap(f)\n```\n|");
  copy("nor is what a badge says", '<h1>React</h1><p><a href="https://e.com/l"><img alt="GitHub license"></a> <img alt="npm version"></p><p>A <b>library</b>.</p>',
    "React\n\nGitHub license npm version\n\nA library.", "# React\n\nA **library**.|");
  copy("a formula drawn as a picture stays, as it was written", '<p>So <img alt="{\\displaystyle E=mc^{2}}"> is <b>right</b></p>',
    "So {\\displaystyle E=mc^{2}} is right", "So {\\displaystyle E=mc^{2}} is **right**|");
  copy("a heading that is a button is a heading", '<h2><button aria-expanded="true">What is it?</button></h2><p>A <b>note</b>.</p>',
    "What is it?\n\nA note.", "## What is it?\n\nA **note**.|");
  copy("a button that opens the text under it is that text's title", '<div><button aria-expanded="true">Shipping</button></div><p>Two <b>days</b>.</p>',
    "Shipping\n\nTwo days.", "Shipping\n\nTwo **days**.|");
  copy("a question on a button is not lost", "<p><b>Hi</b></p><button>How do I get my money back?</button>", "Hi\nHow do I get my money back?", "**Hi**\n\nHow do I get my money back?|");
  copy("nor are two answers on buttons", "<p>The <b>capital</b> of Australia?</p><button>Sydney</button> <button>Canberra</button>", "The capital of Australia?\nSydney Canberra", "The **capital** of Australia?\n\nSydney Canberra|");
  copy("a page's own button is", "<h2>Install <button>Copy link</button></h2><p>A <b>note</b>.</p><button>复制</button>", "Install Copy link\n\nA note.\n复制", "## Install\n\nA **note**.|");
  copy("a picture in a sentence is its name", '<p>Let <img alt="n"> be <b>prime</b> and <img alt="k"> even, for all <img alt="m"></p><p><img alt="k"> is <b>odd</b>.</p>',
    "Let n be prime and k even, for all m\n\nk is odd.", "Let n be **prime** and k even, for all m\n\nk is **odd**.|");
  copy("a space WebKit lost beside a link or code comes back",
    '<p>Set <code>this</code>value, and <a href="https://e.com">the map</a>passes<sup><a href="https://e.com/#1">[1]</a></sup>such <b>a</b><b>b</b></p>',
    "Set this value, and the map passes[1] such a b", "Set `this` value, and [the map](https://e.com) passes[[1]](https://e.com/#1) such **a b**|");
  copy("a space elsewhere on the page is not taken for one",
    '<table><tr><th>Name</th><th>Heat</th></tr><tr><td>HI</td><td>26.5</td></tr><tr><td>I<sub>2</sub></td><td>62</td></tr></table><p>So <b>CO</b><sub>2</sub> it is</p>',
    "Name\tHeat\nHI\t26.5\nI2\t62\n\nSo CO2 it is", "| Name | Heat |\n| --- | --- |\n| HI | 26.5 |\n| I2 | 62 |\n\nSo **CO**2 it is|");
  copy("and none is made where the page had none", '<p>Two <a href="https://e.com">note</a>s, <b>un</b>done, 中<a href="https://e.com">文</a>字</p>',
    "Two notes, undone, 中文字", "Two [note](https://e.com)s, **un**done, 中[文](https://e.com)字|");
  const live = (text) => `<div style="white-space: break-spaces; font-family: Menlo, monospace;">${text.split("\n").map((line) => `<div>${line || "<br>"}</div>`).join("")}</div>`;
  copy("a code editor in the page is a code block, and the page keeps its shape", `<h2>Try it</h2>${live("if (a) {\n  b();\n\n}")}<p>That <b>is</b> it.</p>`,
    "Try it\nif (a) {\n  b();\n\n}\nThat is it.", "## Try it\n\n```\nif (a) {\n  b();\n\n}\n```\n\nThat **is** it.|");
  const mono = (style, lines) => `<h2>Try it</h2><div style="${style}">${lines}</div><p>That <b>is</b> it.</p>`;
  const fenced = "## Try it\n\n```\nif x:\n  go\n```\n\nThat **is** it.|", said = "Try it\nif x:\n  go\nThat is it.";
  copy("a font named by the page's own variable is a code font", mono("white-space: break-spaces; font-family: var(--font-code);", "<div>if x:</div><div>  go</div>"), said, fenced);
  copy("an indent before a coloured word is one", mono("white-space: pre; font-family: Menlo;", "<div>if x:</div><div>  <span>go</span></div>"), said, fenced);
  copy("line numbers and a button in it are not code", mono("white-space: pre; font-family: Menlo;", '<button>Copy</button><div aria-hidden="true">1</div><div>if x:</div><div>  go</div>'), said.replace("it\nif", "it\nCopy\n1\nif"), fenced);
  alone("(266) an indent made of hard spaces", "|", mono("font-family: Consolas;", "if x:<br>&nbsp; go"), said);
  alone("(266) code whose lines are blocks of their own", "|", `<h2>Try it</h2><div style="font-family: Menlo"><div style="white-space: pre">if x:</div><div style="white-space: pre">  go</div></div><p>That <b>is</b> it.</p>`, said);
  alone("(266) a copy of nothing but that", "|", live("if (a) {\n  b();\n}"), "if (a) {\n  b();\n}");
  const started = performance.now();
  paste("|", `<p><b>Log</b></p><p>${"a line of a log that says a little more \u00a0<br>".repeat(16000)}</p>`, "Log a line of a log that says a little more");
  const took = performance.now() - started;
  check("(262) sixteen thousand lines take no time", "under 1500 ms", took < 1500 ? "under 1500 ms" : `${Math.round(took)} ms`);

  return { checked, failures };
}

/** Pasting an HTTP(S) URL over a single-line selection turns it into `[label](url)` — decision 212. */
export function runPasteLink(view) {
  const failures = [];
  let checked = 0;
  const check = (name, want, got) => {
    checked += 1;
    if (got !== want) failures.push({ case: `paste-link · ${name}`, want, got });
  };

  const paste = (doc, from, to, text) => {
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: doc }, selection: { anchor: from, head: to } });
    const event = new Event("paste", { bubbles: true, cancelable: true });
    Object.defineProperty(event, "clipboardData", { value: { getData: (type) => (type === "text/plain" ? text : "") } });
    view.contentDOM.dispatchEvent(event);
    return { doc: view.state.doc.toString(), head: view.state.selection.main.head, prevented: event.defaultPrevented };
  };

  {
    const res = paste("read the docs now", 9, 13, "https://example.com");
    check("plain word becomes a markdown link (212)", "read the [docs](https://example.com) now", res.doc);
    check("caret lands after closing paren (212)", "read the [docs](https://example.com)".length, res.head);
    check("paste event was handled (212)", true, res.prevented);
    view.contentDOM.dispatchEvent(new KeyboardEvent("keydown", { key: "z", metaKey: true, keyCode: 90, bubbles: true, cancelable: true }));
    check("⌘Z undoes the link paste in one step (212)", "read the docs now", view.state.doc.toString());
  }
  {
    const res = paste("read docs now", 5, 10, "  https://example.com/a  ");
    check("outer spaces stay outside the link brackets (212)", "read [docs](https://example.com/a) now", res.doc);
  }
  {
    const res = paste("# Title", 0, 7, "https://example.com");
    check("heading markers stay outside the link (212)", "# [Title](https://example.com)", res.doc);
  }
  {
    const res = paste("- item", 0, 6, "https://example.com");
    check("list markers stay outside the link (212)", "- [item](https://example.com)", res.doc);
  }
  {
    const res = paste("plain word", 5, 5, "https://example.com");
    check("empty caret falls through to normal paste (212)", "plainhttps://example.com word", res.doc);
  }
  {
    const res = paste("word", 0, 4, "not a url");
    check("non-URL clipboard falls through (212)", "not a url", res.doc);
  }
  {
    const res = paste("word", 0, 4, "file:///etc/passwd");
    check("non-http scheme falls through (212)", "file:///etc/passwd", res.doc);
  }
  {
    const res = paste("```\ncode\n```", 4, 8, "https://example.com");
    check("inside fenced code falls through (212)", "```\nhttps://example.com\n```", res.doc);
  }
  {
    const res = paste("see `code`", 5, 9, "https://example.com");
    check("inside inline code falls through (212)", "see `https://example.com`", res.doc);
  }
  {
    const res = paste("[old](https://a.com)", 1, 4, "https://b.com");
    check("inside an existing link falls through (212)", "[https://b.com](https://a.com)", res.doc);
  }
  {
    const res = paste("see Attention [cs.CL] now", 4, 21, "https://a.com");
    check("(265) words that end in brackets are linked, not replaced", "see [Attention [cs.CL]](https://a.com) now", res.doc);
  }
  {
    const res = paste("https://old.com", 0, 15, "https://new.com");
    check("URL over selected URL falls through to replace (212)", "https://new.com", res.doc);
  }
  {
    const res = paste("one\ntwo", 0, 7, "https://example.com");
    check("multi-line selection falls through (212)", "https://example.com", res.doc);
  }
  {
    // 218: ⇧⌥⌘V (macOS key="◊", code="KeyV") bypasses URL-to-link wrapping and pastes raw plain text.
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "read docs now" }, selection: { anchor: 5, head: 9 } });
    view.contentDOM.dispatchEvent(new KeyboardEvent("keydown", {
      key: "◊", code: "KeyV", metaKey: true, altKey: true, shiftKey: true, bubbles: true, cancelable: true,
    }));
    const event = new Event("paste", { bubbles: true, cancelable: true });
    Object.defineProperty(event, "clipboardData", { value: { getData: (type) => (type === "text/plain" ? "https://example.com" : "") } });
    view.contentDOM.dispatchEvent(event);
    check("⇧⌥⌘V pastes raw URL over selection instead of wrapping (218)", "read https://example.com now", view.state.doc.toString());
  }

  return { checked, failures };
}

/** Pane's own right-click menu: nowhere but text opens one, and its plain paste is plain — 241. */
export function runContextMenu(view, doc) {
  const failures = [];
  let checked = 0;
  const check = (name, want, got) => {
    checked += 1;
    if (got !== want) failures.push({ case: `context menu · ${name}`, want, got });
  };
  const suppressed = (target) => {
    const event = new MouseEvent("contextmenu", { bubbles: true, cancelable: true });
    target.dispatchEvent(event);
    return event.defaultPrevented;
  };
  check("(241) the title bar opens no menu", true, suppressed(doc.querySelector(".pane__titlebar, #titlebar, .titlebar")));
  check("(241) the word count opens no menu", true, suppressed(doc.getElementById("word-count")));
  check("(241) the note opens one", false, suppressed(view.contentDOM));
  check("(241) the find field opens one", false, suppressed(doc.querySelector(".find__input")));

  const paste = (text) => {
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: "read docs now" }, selection: { anchor: 5, head: 9 } });
    const event = new Event("paste", { bubbles: true, cancelable: true });
    Object.defineProperty(event, "clipboardData", { value: { getData: (type) => (type === "text/plain" ? text : "") } });
    view.contentDOM.dispatchEvent(event);
    return view.state.doc.toString();
  };
  window.paneHost.nextPasteIsPlain?.();
  check("(241) Paste as Plain Text from the menu makes no link", "read https://a.com now", paste("https://a.com"));
  check("(241) and only that one paste is plain", "read [docs](https://a.com) now", paste("https://a.com"));
  return { checked, failures };
}
