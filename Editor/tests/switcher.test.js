/*
 * The ⌘P switcher's geometry: what the arrow keys actually put on screen.
 *
 * The third suite driven by `Scripts/editor-probe.swift`, and it exists for the same reason the
 * markdown suite does — the bug it was written for is invisible to anything that only reads the DOM.
 * The rows were right, the selection was right, the scroll offset was right, and the list still
 * looked broken, because a `position: absolute` overlay inside a scroll container scrolls with the
 * content: the bottom fade rode up into the middle of the list and washed out whichever row it
 * landed on. Nothing short of measuring painted boxes catches that.
 *
 * So every assertion here is a rectangle, compared against the rectangle of the thing that must not
 * cover it.
 *
 * ⌘K is measured here too rather than in a file of its own. The two panels are one component in two
 * modes (decision 46), they are placed by one calculation and now capped by one token, and the way
 * that arrangement breaks is a row of one of them ending up somewhere no key can reach.
 */

const BANDS = ["Yesterday", "This week", "August", "July", "June"];

function notes(count) {
  return Array.from({ length: count }, (_, i) => ({
    filename: `2026-08-${String((i % 28) + 1).padStart(2, "0")}-1200-note-${i}.md`,
    title: `Note number ${i}`,
    time: "23 Aug",
    preview: `first line of body for note ${i}`,
    band: BANDS[Math.floor(i / 6)] ?? BANDS[BANDS.length - 1],
  }));
}

/*
 * The same notes, banded the way a real vault bands them: a couple today, a couple yesterday, then
 * longer runs. `notes()` puts six in every band, which is the flattering case — the fewer notes a
 * band holds, the more 27px headers there are between the rows, and it is headers that eat the list.
 * The regression this file's newest assertion exists for showed four rows under `notes()` and three
 * under this one, and three was what the report said.
 */
const BAND_PLAN = [["Today", 2], ["Yesterday", 2], ["This week", 3], ["Last week", 4], ["August", 20]];

function realisticallyBandedNotes() {
  const out = [];
  let i = 0;
  for (const [band, n] of BAND_PLAN)
    for (let j = 0; j < n; j++, i++)
      out.push({
        filename: `2026-08-${String((i % 28) + 1).padStart(2, "0")}-1200-note-${i}.md`,
        title: `Note number ${i}`,
        time: "23 Aug",
        preview: `first line of body for note ${i}`,
        band,
      });
  return out;
}

export async function run(view, bar, doc) {
  const failures = [];
  let checked = 0;

  function check(name, want, got, ok) {
    checked += 1;
    if (!ok) failures.push({ case: name, want: String(want), got: String(got) });
  }

  const root = doc.getElementById("switcher");
  const list = doc.getElementById("switcher-list");
  const search = doc.getElementById("switcher-search");

  function openWith(count) {
    if (!doc.querySelector(".pane").hasAttribute("data-switcher")) {
      doc.getElementById("browse").click();
    }
    window.paneHost.showNotes(notes(count), count, "");
    list.scrollTop = 0;
  }

  const press = (key) =>
    search.dispatchEvent(new KeyboardEvent("keydown", { key, bubbles: true, cancelable: true }));

  const fadeEl = () => doc.querySelector(".switcher__fade");
  const fadeHeight = () => parseFloat(getComputedStyle(fadeEl()).height) || 0;
  const fadeShown = () => getComputedStyle(fadeEl()).display !== "none";
  const groupPad = () =>
    parseFloat(getComputedStyle(list).scrollPaddingTop) || 0;

  // ---- The fade is pinned to the bottom edge, at every scroll offset --------------------------
  //
  // The original bug, stated as arithmetic: the fade's offset from the top of the viewport used to
  // fall by exactly `scrollTop`, so one flick down put a grey gradient across the middle of the list.
  openWith(30);
  {
    const h = fadeHeight();
    for (const target of [0, 100, 200, 400, list.scrollHeight]) {
      list.scrollTop = target;
      if (!fadeShown()) continue;  // at the end of the list it is hidden, tested below
      const lb = list.getBoundingClientRect();
      const fb = fadeEl().getBoundingClientRect();
      const bottomGap = Math.round(lb.top + list.clientHeight - fb.bottom);
      check(
        `fade is pinned to the bottom edge at scrollTop ${Math.round(list.scrollTop)}`,
        `flush with the bottom edge, ${h}px tall`,
        `${bottomGap}px above the bottom edge, ${Math.round(fb.height)}px tall`,
        Math.abs(bottomGap) <= 1 && Math.abs(fb.height - h) <= 1
      );
    }
  }

  // ---- The fade only claims there is more below when there is ---------------------------------
  openWith(30);
  list.scrollTop = list.scrollHeight;
  check("fade is gone at the end of a long list", "hidden", fadeShown() ? "shown" : "hidden", !fadeShown());

  openWith(3);
  check("fade is gone when the list does not scroll", "hidden", fadeShown() ? "shown" : "hidden", !fadeShown());

  // ---- Arrow keys never park the selection under the fade, or under a band header --------------
  //
  // `scrollIntoView({ block: "nearest" })` parks a row flush against whichever edge it came from,
  // and both edges are occupied. The list's `scroll-padding` is what holds it clear; these are the
  // assertions that say so.
  openWith(30);
  {
    const pad = groupPad();
    const sweep = [...Array(29).fill("ArrowDown"), ...Array(29).fill("ArrowUp")];
    let worstBottom = 0;
    let worstTop = 0;

    for (const key of sweep) {
      press(key);
      const sel = list.querySelector('[aria-selected="true"]');
      const lb = list.getBoundingClientRect();
      const sb = sel.getBoundingClientRect();
      const atEnd = list.scrollTop + list.clientHeight >= list.scrollHeight - 1;
      const atTop = list.scrollTop <= 1;

      // Below: the fade is hidden at the very end, so only a scrolled list has to hold clear of it.
      if (!atEnd) {
        const under = sb.bottom - (lb.top + list.clientHeight - fadeHeight());
        worstBottom = Math.max(worstBottom, Math.round(under));
      }
      // Above: at scrollTop 0 there is nothing to reveal, so the first rows are exempt.
      if (!atTop) {
        const short = lb.top + pad - sb.top;
        worstTop = Math.max(worstTop, Math.round(short));
      }
    }

    check(
      "no arrow key leaves the selected row under the bottom fade",
      "0px of the row under the gradient",
      `${worstBottom}px under the gradient at the worst step`,
      worstBottom <= 1
    );
    check(
      "no arrow key leaves the selected row tight against the top edge",
      `at least ${pad}px of room above the row, for the band header`,
      `${worstTop}px short of it at the worst step`,
      worstTop <= 1
    );
  }

  // ---- A band's first row arrives with the header that names it --------------------------------
  //
  // The reason the top padding is a band header's height and not an arbitrary margin: the bands are
  // the switcher's landmarks (see the note at the top of switcher.css), and a landmark that scrolls
  // out of frame with the row it labels is not one.
  openWith(30);
  {
    // Scroll a band boundary to the very top of the viewport, so the header is exactly off-screen,
    // then arrow onto the row underneath it.
    const rows = [...list.querySelectorAll(".switcher__row")];
    const first = rows.find(
      (r) => r.previousElementSibling?.classList.contains("switcher__group") && r.offsetTop > 200
    );
    const index = Number(first.dataset.index);
    for (let i = 0; i < index + 1; i++) press("ArrowDown");
    list.scrollTop = first.offsetTop;
    press("ArrowUp");
    press("ArrowDown");

    const lb = list.getBoundingClientRect();
    const hb = first.previousElementSibling.getBoundingClientRect();
    check(
      "a band header is on screen with the first row of its band",
      "header fully inside the list",
      `header top is ${Math.round(hb.top - lb.top)}px from the list's top edge`,
      hb.top - lb.top >= -1
    );
  }

  // ---- The arrow keys stop at the ends -----------------------------------------------------------
  //
  // Measured against Raycast Notes, the reference this panel is built to: ArrowDown on its last row
  // moves neither the selection nor the scroll offset, and ArrowUp on its first does the same. The
  // switcher used to wrap, which read as the list jumping back to the top of its own accord.
  openWith(30);
  {
    for (let i = 0; i < 40; i++) press("ArrowDown");
    const atEnd = Number(list.querySelector('[aria-selected="true"]').dataset.index);
    const scrollAtEnd = list.scrollTop;
    press("ArrowDown");
    check(
      "ArrowDown stops on the last row instead of wrapping",
      "row 29, and the list does not move",
      `row ${Number(list.querySelector('[aria-selected="true"]').dataset.index)}, scrollTop ` +
        `${Math.round(list.scrollTop)} (was ${Math.round(scrollAtEnd)})`,
      atEnd === 29 &&
        Number(list.querySelector('[aria-selected="true"]').dataset.index) === 29 &&
        Math.abs(list.scrollTop - scrollAtEnd) <= 1
    );

    for (let i = 0; i < 40; i++) press("ArrowUp");
    const scrollAtTop = list.scrollTop;
    press("ArrowUp");
    check(
      "ArrowUp stops on the first row instead of wrapping",
      "row 0, and the list does not move",
      `row ${Number(list.querySelector('[aria-selected="true"]').dataset.index)}, scrollTop ` +
        `${Math.round(list.scrollTop)} (was ${Math.round(scrollAtTop)})`,
      Number(list.querySelector('[aria-selected="true"]').dataset.index) === 0 &&
        Math.abs(list.scrollTop - scrollAtTop) <= 1
    );
  }

  // ---- Selecting a row must not change its height ----------------------------------------------
  //
  // The row's buttons are `visibility: hidden` rather than absent precisely so that the list does
  // not reflow under the selection. A reflow here would make every measurement above meaningless.
  openWith(30);
  {
    const rows = [...list.querySelectorAll(".switcher__row")];
    const heights = new Set(rows.map((r) => Math.round(r.getBoundingClientRect().height * 10)));
    check(
      "a selected row is the same height as an unselected one",
      "one row height throughout the list",
      [...heights].map((h) => h / 10).join(", "),
      heights.size === 1
    );
  }

  // The first screen and the skipped rows must reserve the same space (230). Reading every
  // descendant can force WebKit to lay out the very rows we want to catch before first scroll.
  {
    press("Escape");
    doc.getElementById("browse").click();
    const flat = notes(100).map((note, i) => ({
      ...note,
      band: undefined,
      preview: i % 2 ? "中文笔记 👩‍💻" : note.preview,
    }));
    window.paneHost.showNotes(flat, flat.length, "");
    const height = list.querySelector(".switcher__row").getBoundingClientRect().height;
    const expected = height * flat.length;
    const before = list.scrollHeight;
    check(
      "(230) a long flat list reserves exactly one visible row per note before scrolling",
      `${expected}px`,
      `${before}px`,
      height > 0 && Math.abs(before - expected) <= 1
    );
    // Force the whole page into layout, including rows that a jump to the end would skip.
    for (const row of list.querySelectorAll(".switcher__row")) row.style.contentVisibility = "visible";
    list.scrollTop = list.scrollHeight;
    const last = list.querySelector(`.switcher__row[data-index="${flat.length - 1}"]`);
    const gap = list.getBoundingClientRect().bottom - last.getBoundingClientRect().bottom;
    check(
      "(230) the last row reaches the bottom without changing the scroll range",
      "last row flush, unchanged height",
      `gap ${gap}px, height ${before} → ${list.scrollHeight}px`,
      Math.abs(gap) <= 1 && Math.abs(list.scrollHeight - before) <= 1
    );
    press("Escape");
  }

  // ---- The two overlays are one rectangle ---------------------------------------------------------
  //
  // The pane grows to hold whichever panel is open (decision 45), so a panel's height is a window
  // size. ⌘K had no ceiling at all and asked the pane for 744pt to show sixteen rows of menu, while
  // ⌘P asked for 676 — two different windows for the same slot. The ceiling is on the panels rather
  // than on the lists inside them precisely so that this assertion can exist: the switcher carries a
  // footer ⌘K does not, so equal lists would mean unequal panels.
  const CEILING = Number.parseFloat(
    getComputedStyle(doc.documentElement).getPropertyValue("--overlay-panel-height")
  );

  openWith(30);
  const switcherPanel = Math.round(root.offsetHeight);
  const switcherViewport = list.clientHeight;

  press("Escape");
  doc.getElementById("open-actions").click();
  const actions = doc.getElementById("actions");
  const actionsList = doc.getElementById("actions-list");
  const actionsSearch = doc.getElementById("actions-search");
  const actionRows = actionsList.querySelectorAll(".actions__row").length;
  const actionsPanel = Math.round(actions.offsetHeight);

  check(
    "a full ⌘P and a full ⌘K are the same height",
    `both ${CEILING}pt`,
    `⌘P ${switcherPanel}pt, ⌘K ${actionsPanel}pt`,
    switcherPanel === actionsPanel && switcherPanel === CEILING
  );
  check(
    "the action list scrolls rather than growing the panel to hold every row",
    `content taller than the ${actionsList.clientHeight}px viewport`,
    `content ${actionsList.scrollHeight}px in a ${actionsList.clientHeight}px viewport`,
    actionsList.scrollHeight > actionsList.clientHeight + 1
  );
  check(
    "the switcher's footer comes out of its list, not out of its panel",
    "a ⌘K list taller than the switcher's by the footer's height",
    `⌘P list ${switcherViewport}px, ⌘K list ${actionsList.clientHeight}px`,
    actionsList.clientHeight > switcherViewport
  );

  // ---- and the ceiling leaves room for enough notes to be worth scanning -------------------------
  //
  // The assertion this file was missing, and the reason a regression got through a green suite.
  //
  // Every check above reads `CEILING` out of the token, so all of them passed at 380px while ⌘P was
  // showing three notes — they pin the two panels *to each other* and never to anything a person
  // would notice. What a reader wants from ⌘P is not a rectangle, it is a list to scan (decision
  // 23), and the unit of that is rows.
  //
  // Counted as "clear of the fade", because a row under the gradient is exactly what the fade fix at
  // the top of this file exists to stop — half-washed-out is not shown. Swept at every scroll offset
  // the first few keystrokes can reach, so the number is the worst case rather than the best: at
  // 380px this read four at rest and three at `scrollTop: 39`.
  {
    if (!doc.querySelector(".pane").hasAttribute("data-switcher")) doc.getElementById("browse").click();
    const banded = realisticallyBandedNotes();
    window.paneHost.showNotes(banded, banded.length, "");

    const MINIMUM = 5;
    let worst = Infinity;
    let worstAt = 0;
    for (let top = 0; top < 300; top += 13) {
      list.scrollTop = top;
      const lb = list.getBoundingClientRect();
      const hidden = fadeShown() ? fadeHeight() : 0;
      const bottom = lb.top + list.clientHeight - hidden;
      let visible = 0;
      for (const row of doc.querySelectorAll(".switcher__row")) {
        const b = row.getBoundingClientRect();
        if (b.top >= lb.top - 0.5 && b.bottom <= bottom + 0.5) visible += 1;
      }
      if (visible < worst) {
        worst = visible;
        worstAt = Math.round(list.scrollTop);
      }
    }
    list.scrollTop = 0;
    check(
      "the switcher shows enough notes to scan, at every offset and with real band sizes",
      `at least ${MINIMUM} notes clear of the fade`,
      `${worst} at scrollTop ${worstAt}, with the ceiling at ${CEILING}px`,
      worst >= MINIMUM
    );

    // The two overlays are mutually exclusive (decision 45), so opening the switcher here closed
    // ⌘K — and the block below opens by typing into its search field. Hand it back what it expects.
    press("Escape");
    doc.getElementById("open-actions").click();
  }

  // ---- The ceiling is a ceiling, not a height ------------------------------------------------------
  //
  // A pane must not grow for rows that are not there. Four notes get a four-note switcher, and a ⌘K
  // filtered down to a couple of rows is a couple of rows tall.
  {
    actionsSearch.value = "note";
    actionsSearch.dispatchEvent(new Event("input", { bubbles: true }));
    const filtered = Math.round(actions.offsetHeight);
    check(
      "a filtered ⌘K shrinks to what it is showing",
      `shorter than the ${CEILING}pt ceiling`,
      `${filtered}pt`,
      filtered < CEILING && filtered > 0
    );

    actionsSearch.value = "";
    actionsSearch.dispatchEvent(new Event("input", { bubbles: true }));
    openWith(3);
    const small = Math.round(root.offsetHeight);
    check(
      "a three-note switcher shrinks to what it is showing",
      `shorter than the ${CEILING}pt ceiling`,
      `${small}pt`,
      small < CEILING && small > 0
    );
    press("Escape");
    doc.getElementById("open-actions").click();
  }

  // ---- neither panel resizes the pane while you are typing in it ---------------------------------
  //
  // The two disagreed, and only one of them had written down a rule. The switcher reports the height
  // it wants **once per opening** — `reportHeight`, guarded by `heightReported` — on the grounds that
  // a window resizing on every keystroke of a search will not sit still. ⌘K re-reported on every
  // `input`, exempted because it "has fourteen rows and settles".
  //
  // That exemption was sound while the action list had no cap: the pane was sized to the note, and
  // filtering sixteen rows to two barely moved it. Decision 114 gave it a ceiling, so opening ⌘K
  // grows the pane to 627pt and two typed characters collapsed it to the height of two rows — the
  // whole window jumping while the reader's eyes are on a menu. Reported from the build, on ⌘K only,
  // with ⌘P beside it doing the right thing.
  //
  // Asserted on the messages rather than on the DOM, because that is where the two differ: both
  // panels shrink on screen, which is correct, and only one of them told Swift to shrink the window
  // with it.
  {
    const sent = [];
    const host = (window.webkit ??= {});
    const handlers = (host.messageHandlers ??= {});
    const real = handlers.pane;
    handlers.pane = { postMessage: (m) => { sent.push(m); real?.postMessage?.(m); } };

    const typeInto = (field, text) => {
      field.value = text;
      field.dispatchEvent(new Event("input", { bubbles: true }));
    };

    for (const [name, openIt, field, type] of [
      ["⌘K", () => doc.getElementById("open-actions").click(), actionsSearch, "actionsOpen"],
      ["⌘P", () => openWith(30), search, "switcherOpen"],
    ]) {
      press("Escape");
      sent.length = 0;
      openIt();
      const atOpen = sent.filter((m) => m.type === type).pop();
      sent.length = 0;
      for (const q of ["n", "no", "not"]) typeInto(field, q);
      const whileTyping = sent.filter((m) => m.type === type);
      check(
        `${name} does not resize the pane while you type in it`,
        `no height reported after opening at ${Math.round(atOpen?.height ?? 0)}pt`,
        whileTyping.length === 0
          ? "none"
          : whileTyping.map((m) => `${Math.round(m.height)}pt`).join(", "),
        whileTyping.length === 0
      );
      typeInto(field, "");
    }

    if (real) handlers.pane = real;
    else delete handlers.pane;
    press("Escape");
    doc.getElementById("open-actions").click();
  }

  // ---- and the rows below the fold are still reachable ------------------------------------------
  //
  // This is the assertion the cap has to earn. It was removed once precisely because a capped list
  // put Delete Note below the fold with no way to get to it; it is back because the arrow keys now
  // carry the selection there and scroll it into view.
  {
    for (let i = 0; i < actionRows + 5; i++)
      actionsSearch.dispatchEvent(
        new KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true })
      );
    const sel = actionsList.querySelector('[aria-selected="true"]');
    const lb = actionsList.getBoundingClientRect();
    const sb = sel.getBoundingClientRect();
    const label = sel.querySelector(".actions__label")?.textContent ?? "?";
    check(
      "the last action is reachable by keyboard and on screen when it is",
      "the last row selected, fully inside the viewport",
      `"${label}" at [${Math.round(sb.top - lb.top)}, ${Math.round(sb.bottom - lb.top)}]` +
        ` of 0..${actionsList.clientHeight}`,
      sel === actionsList.querySelectorAll(".actions__row")[actionRows - 1] &&
        sb.top - lb.top >= -1 &&
        sb.bottom - lb.top <= actionsList.clientHeight + 1
    );
  }

  // ---- The footer's three states are one row (decision 134) -----------------------------------
  //
  // Not a switcher case, but it belongs in the geometry suite for the same reason everything else
  // here does: the DOM was correct and the pixels were not. The stylesheet asserted in a comment
  // that the find bar and the format bar are the same row and that swapping between them "must not
  // move the text above by a pixel" — and they differed by one, because the format bar carried
  // `height` and `border-top` on one element (border inside, under `border-box`) while the find bar
  // put the border on its container and the height on its child, so it added on top. Opening find
  // grew the pane by 5 where the format bar grew it by 4. Found by a T1 checklist item that
  // predicted 4 and was written off as stale wording.
  {
    const pane = doc.querySelector(".pane");
    const heightOf = (sel) => {
      const el = doc.querySelector(sel);
      return el ? +el.getBoundingClientRect().height.toFixed(2) : null;
    };

    pane.removeAttribute("data-find");
    pane.removeAttribute("data-format-bar");
    const footer = heightOf(".pane__footer");

    pane.setAttribute("data-format-bar", "");
    const formatBar = heightOf(".format-bar");
    pane.removeAttribute("data-format-bar");

    pane.setAttribute("data-find", "");
    const findBar = heightOf(".find");
    pane.removeAttribute("data-find");

    check(
      "the find bar and the format bar are the same row",
      "equal painted heights",
      `format bar ${formatBar}, find bar ${findBar}`,
      Math.abs(formatBar - findBar) < 0.5
    );

    check(
      "both replace the footer by the same amount",
      "the note moves by the same number of pixels either way",
      `format bar +${(formatBar - footer).toFixed(2)}, find +${(findBar - footer).toFixed(2)}`,
      Math.abs((formatBar - footer) - (findBar - footer)) < 0.5
    );

    // The replace row's own border is the divider *between* the two rows (decision 72), not the
    // bar's top edge. Suppressing it was the first draft of this fix and it was wrong twice over:
    // wrong by design, and inert anyway, because `.find__row--replace` is restated further down at
    // equal specificity and source order decided. Both rows carry one border and both measure the
    // format bar's row.
    pane.setAttribute("data-find", "");
    doc.querySelector(".find").setAttribute("data-replace", "");
    const searchRow = heightOf(".find__row:not(.find__row--replace)");
    const replaceRow = heightOf(".find__row--replace");
    const replaceBorder = getComputedStyle(
      doc.querySelector(".find__row--replace")
    ).borderTopWidth;
    doc.querySelector(".find").removeAttribute("data-replace");
    pane.removeAttribute("data-find");

    check(
      "the replace row keeps the divider between the two rows",
      "1px",
      replaceBorder,
      Number.parseFloat(replaceBorder) === 1
    );
    check(
      "both find rows are the format bar's row",
      formatBar + " each",
      "search " + searchRow + ", replace " + replaceRow,
      Math.abs(searchRow - formatBar) < 0.5 && Math.abs(replaceRow - formatBar) < 0.5
    );
  }

  // ---- (182) Delete Note's key deletes the selected row, and only in the notes list ---------------
  //
  // Issue 7 asked for the ✕'s bubble to show ⌃X. Measured first, on the debug build: in ⌘P, ⌃X did
  // nothing at all, so printing it would have named a key that does not work there. Now it acts on
  // the selected row, as ⌘⏎ pins it. Never in Recently Deleted, whose only delete has no undo.
  {
    const sent = [];
    const host = (window.webkit ??= {});
    const handlers = (host.messageHandlers ??= {});
    const real = handlers.pane;
    handlers.pane = { postMessage: (m) => { sent.push(m); real?.postMessage?.(m); } };
    const key = (init) =>
      search.dispatchEvent(new KeyboardEvent("keydown", { bubbles: true, cancelable: true, ...init }));
    const deletes = () => sent.filter((m) => m.type === "deleteNote" || m.type === "forgetDeleted");

    press("Escape");
    openWith(6);
    press("ArrowDown");
    const second = notes(6)[1].filename;
    sent.length = 0;
    key({ key: "x", ctrlKey: true });
    check(
      "(182) ⌃X in ⌘P deletes the selected row",
      second,
      deletes().map((m) => m.filename).join(", ") || "nothing",
      deletes().length === 1 && deletes()[0].filename === second
    );

    sent.length = 0;
    key({ key: "x" });
    check("(182) a plain x in ⌘P is typing, not a delete", "nothing", deletes().length ? "a delete" : "nothing", deletes().length === 0);

    press("Escape");
    doc.getElementById("open-actions").click();
    actionsSearch.value = "Recently Deleted";
    actionsSearch.dispatchEvent(new Event("input", { bubbles: true }));
    actionsSearch.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    window.paneHost.showDeleted(notes(3));
    sent.length = 0;
    key({ key: "x", ctrlKey: true });
    check(
      "(182) ⌃X in Recently Deleted deletes nothing",
      "nothing",
      deletes().map((m) => m.type).join(", ") || "nothing",
      deletes().length === 0
    );
    check("(182) …and that list really was open", "deleted rows", doc.querySelector("[data-forget]") ? "deleted rows" : "no deleted rows", !!doc.querySelector("[data-forget]"));

    if (real) handlers.pane = real;
    else delete handlers.pane;
    press("Escape");
  }

  // ---- (183) Only a pointer that moved takes the selection -----------------------------------------
  //
  // Reported 2026-10-10: with the pointer resting over ⌘P or ⌘K, holding ↓ jumped back up every few
  // rows. Measured on the debug build: 3 4 2 3 4 5 3 4 5 6 4 … — each scroll put a new row under the
  // still pointer, WebKit sent that row a `mousemove`, and the row took the selection. A synthetic
  // move reports the pointer where it already was, so that is what is replayed here.
  {
    const selectedIn = (listEl, rowClass) =>
      [...listEl.querySelectorAll(`.${rowClass}`)].findIndex((r) => r.getAttribute("aria-selected") === "true");
    const moveOver = (row, x, y) =>
      row.dispatchEvent(new MouseEvent("mousemove", { bubbles: true, screenX: x, screenY: y }));

    for (const [name, openIt, listEl, field, rowClass] of [
      ["⌘P", () => openWith(30), list, search, "switcher__row"],
      ["⌘K", () => doc.getElementById("open-actions").click(), doc.getElementById("actions-list"), actionsSearch, "actions__row"],
    ]) {
      press("Escape");
      openIt();
      const rowsNow = () => listEl.querySelectorAll(`.${rowClass}`);
      moveOver(rowsNow()[2], 300, 300);
      check(`(183) ${name}: opening under a resting pointer keeps the first row`, 0, selectedIn(listEl, rowClass), selectedIn(listEl, rowClass) === 0);

      for (let i = 0; i < 3; i++)
        field.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true }));
      moveOver(rowsNow()[1], 300, 300);
      check(`(183) ${name}: a row scrolled under a still pointer does not take the selection`, 3, selectedIn(listEl, rowClass), selectedIn(listEl, rowClass) === 3);

      moveOver(rowsNow()[1], 300, 318);
      check(`(183) ${name}: a pointer that moves still takes it`, 1, selectedIn(listEl, rowClass), selectedIn(listEl, rowClass) === 1);
    }
    press("Escape");
  }

  // ---- (204) ⏎ and Esc that end an input method's composition belong to it ---------------------
  //
  // Measured with Simplified Pinyin on work, 2026-10-09: ⏎ that commits `ni hao` opened a note in ⌘P,
  // and Esc that cancels it closed ⌘P, ⌘K and find. Safari sends the committing key either during
  // the composition (`isComposing`) or just after `compositionend`; both are the composition's.
  {
    window.paneHost.loadNote("ime.md", "aa one aa two aa\n", 0, false);
    const openFind = () => {
      if (!doc.querySelector(".pane").hasAttribute("data-find"))
        view.contentDOM.dispatchEvent(new KeyboardEvent("keydown", { key: "f", metaKey: true, keyCode: 70, bubbles: true, cancelable: true }));
    };
    const findInput = doc.querySelector(".find__input");
    const wait = (ms) => { const end = performance.now() + ms; while (performance.now() < end); };
    const send = (field, key, init = {}) =>
      field.dispatchEvent(new KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init }));
    const compose = (field, type) => field.dispatchEvent(new CompositionEvent(type, { bubbles: true, data: "你好" }));
    for (const [name, openIt, field, attr] of [
      ["⌘P", () => openWith(6), search, "data-switcher"],
      ["⌘K", () => { if (!doc.querySelector(".pane").hasAttribute("data-actions")) doc.getElementById("open-actions").click(); }, actionsSearch, "data-actions"],
      ["find", openFind, findInput, "data-find"],
    ]) {
      const open = () => doc.querySelector(".pane").hasAttribute(attr);
      openIt();
      field.focus();
      const head = view.state.selection.main.head;
      compose(field, "compositionstart");
      send(field, "Enter", { isComposing: true });
      check(`(204) ${name}: ⏎ during a composition leaves the panel open`, "open", open() ? "open" : "closed", open());
      check(`(204) ${name}: …and does nothing else`, head, view.state.selection.main.head, view.state.selection.main.head === head);
      send(field, "Escape", { isComposing: true });
      check(`(204) ${name}: Esc during a composition leaves it open`, "open", open() ? "open" : "closed", open());
      compose(field, "compositionend");
      send(field, "Enter");
      check(`(204) ${name}: ⏎ just after compositionend is the composition's too`, "open", open() ? "open" : "closed", open());
      wait(150);
      send(field, "Escape");
      check(`(204) ${name}: a later Esc closes it`, "closed", open() ? "open" : "closed", !open());
    }
  }

  // ---- (213) ⌘P holds search during IME composition, and CJK snippets keep the hit in frame ----
  {
    const queries = [];
    const host = (window.webkit ??= {});
    const handlers = (host.messageHandlers ??= {});
    const real = handlers.pane;
    handlers.pane = {
      postMessage: (m) => {
        if (m.type === "requestNotes") queries.push(m.query);
        real?.postMessage?.(m);
      },
    };

    openWith(6);
    queries.length = 0;
    search.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true, data: "" }));
    search.value = "ni hao";
    search.dispatchEvent(new Event("input", { bubbles: true }));
    check("(213) ⌘P sends no query while Pinyin is composing", "", queries.join(","), queries.length === 0);

    search.value = "你好";
    search.dispatchEvent(new CompositionEvent("compositionend", { bubbles: true, data: "你好" }));
    search.dispatchEvent(new Event("input", { bubbles: true }));
    check("(213) ⌘P queries once with the committed Chinese text", "你好", queries.join(","), queries.length === 1 && queries[0] === "你好");

    // A 12-character CJK lead (matching PaneKit's 24-column budget) keeps the highlighted match
    // completely inside the row's visible preview box, never clipped past the right ellipsis.
    window.paneHost.showNotes([
      {
        filename: "2026-11-28-1000-cjk.md",
        title: "中文笔记标题",
        time: "now",
        preview: "",
        match: { pre: "…" + "甲".repeat(12), hit: "目标词", post: "乙".repeat(24) + "…" },
      },
    ], 1, "目标词");
    const preview = list.querySelector(".switcher__preview");
    const match = list.querySelector(".switcher__match");
    const pb = preview.getBoundingClientRect();
    const mb = match.getBoundingClientRect();
    check(
      "(213) a CJK body match sits visibly inside the preview box",
      `match right <= preview right (${Math.round(pb.right)}px)`,
      `match ${Math.round(mb.left)}..${Math.round(mb.right)}px inside ${Math.round(pb.left)}..${Math.round(pb.right)}px`,
      mb.width > 0 && mb.left >= pb.left - 1 && mb.right <= pb.right + 1
    );

    if (real) handlers.pane = real;
    else delete handlers.pane;
    press("Escape");
  }

  // ---- (225) Paged ⌘P delivery, query generations, and selection following the note -------------
  {
    const sent = [];
    const host = (window.webkit ??= {});
    const handlers = (host.messageHandlers ??= {});
    const real = handlers.pane;
    handlers.pane = {
      postMessage: (m) => {
        sent.push(m);
        real?.postMessage?.(m);
      },
    };

    press("Escape");
    sent.length = 0;
    doc.getElementById("browse").click();
    const openReq = sent.find((m) => m.type === "requestNotes");
    check(
      "(225) opening ⌘P requests a disk refresh with a positive generation",
      "refresh=true, generation>0",
      `refresh=${openReq?.refresh}, generation=${openReq?.generation}`,
      openReq?.refresh === true && openReq?.generation > 0
    );

    const openGen = openReq.generation;
    sent.length = 0;
    const twoPages = notes(196);
    window.paneHost.showNotes(twoPages.slice(0, 100), 196, "", openGen, 196, true, 196, true);
    for (let i = 0; i < 90; i++) press("ArrowDown");
    check("(236) no duplicate request during native prefetch", 0, sent.length,
      !sent.some(m => m.type === "requestMoreNotes"));
    window.paneHost.appendNotes(twoPages.slice(100), openGen, false);
    for (let i = 0; i < 90; i++) press("ArrowUp");
    const fullHeight = list.scrollHeight;
    for (let i = 0; i < 90; i++) press("ArrowDown");
    check("(236) crossing row 86 retains the full scroll range", fullHeight, list.scrollHeight,
      list.querySelectorAll(".switcher__row").length === 196 && list.scrollHeight === fullHeight);
    for (let i = 0; i < 90; i++) press("ArrowUp");
    sent.length = 0;
    const page1 = notes(25);
    const page2 = Array.from({ length: 10 }, (_, i) => ({
      filename: `2026-07-${String(20 - i).padStart(2, "0")}-1200-extra-${i}.md`,
      title: `Extra note ${i}`,
      time: "Jul 20",
      preview: `body ${i}`,
      // First 3 continue the last band from page1 ("June"), remaining 7 start a new band ("May").
      band: i < 3 ? page1[page1.length - 1].band : "May",
    }));

    window.paneHost.showNotes(page1, 35, "", openGen, 35, true);
    check("(236) without native prefetch, wait for navigation", 0, sent.length, !sent.some(m => m.type === "requestMoreNotes"));
    check(
      "(225) fade stays visible while more pages remain",
      "shown",
      fadeShown() ? "shown" : "hidden",
      fadeShown()
    );

    // Stale generation reply is ignored.
    window.paneHost.showNotes(notes(2), 2, "", openGen - 1, 2, false);
    check(
      "(225) stale showNotes generation is ignored",
      "25 rows preserved",
      `${list.querySelectorAll(".switcher__row").length} rows`,
      list.querySelectorAll(".switcher__row").length === 25
    );

    // Keyboard near end requests the next page from the frozen query.
    sent.length = 0;
    for (let i = 0; i < 12; i++) press("ArrowDown");
    const moreReq = sent.find((m) => m.type === "requestMoreNotes");
    check(
      "(225) arrowing near the loaded end requests the next page",
      `generation=${openGen}, offset=25`,
      moreReq ? `generation=${moreReq.generation}, offset=${moreReq.offset}` : "none",
      moreReq?.generation === openGen && moreReq?.offset === 25
    );

    // Appending page 2 merges continuing band without duplicating its header and keeps fade last.
    const groupsBefore = [...list.querySelectorAll(".switcher__group")].map((g) => g.textContent);
    window.paneHost.appendNotes(page2, openGen, false);
    const groupsAfter = [...list.querySelectorAll(".switcher__group")].map((g) => g.textContent);
    check(
      "(225) appendNotes adds rows seamlessly without duplicating the continuing band header",
      "35 rows, only 'May' band added",
      `${list.querySelectorAll(".switcher__row").length} rows, added [${groupsAfter.slice(groupsBefore.length).join(", ")}]`,
      list.querySelectorAll(".switcher__row").length === 35 &&
        groupsAfter.length === groupsBefore.length + 1 &&
        groupsAfter[groupsAfter.length - 1] === "May" &&
        list.lastElementChild?.classList.contains("switcher__fade")
    );

    // Selection follows the note when an in-place same-query update reorders it (e.g. pinning).
    const selectedNote = page1[12];
    const reordered = [{ ...selectedNote, pinned: true, band: "Pinned" }, ...page1.filter((n) => n.filename !== selectedNote.filename)];
    window.paneHost.showNotes(reordered, 35, "", openGen, 35, true);
    const selAfterPin = list.querySelector('[aria-selected="true"]');
    check(
      "(225) selection follows the selected note after an in-place reorder",
      `row 0 (${selectedNote.title})`,
      `row ${selAfterPin?.dataset.index} (${selAfterPin?.querySelector(".switcher__title")?.textContent})`,
      Number(selAfterPin?.dataset.index) === 0 &&
        selAfterPin?.querySelector(".switcher__title")?.textContent === selectedNote.title
    );

    // Typing a query sends refresh=false, bumps generation, and blocks actions until rows arrive.
    sent.length = 0;
    search.value = "alpha";
    search.dispatchEvent(new Event("input", { bubbles: true }));
    const queryReq = sent.find((m) => m.type === "requestNotes");
    check(
      "(225) search keystroke sends refresh=false and increments generation",
      `refresh=false, generation=${openGen + 1}`,
      `refresh=${queryReq?.refresh}, generation=${queryReq?.generation}`,
      queryReq?.refresh === false && queryReq?.generation === openGen + 1
    );

    sent.length = 0;
    press("Enter");
    check(
      "(225) Enter before new query rows arrive does not open a stale row",
      "no openNote sent",
      sent.map((m) => m.type).join(", ") || "none",
      !sent.some((m) => m.type === "openNote")
    );

    // Capped search response shows exact totalMatches in footer.
    window.paneHost.showNotes(notes(10), 1000, "alpha", queryReq.generation, 250, false);
    const footerText = doc.getElementById("switcher-footer").textContent ?? "";
    check(
      "(225) capped search footer prints exact totalMatches of totalNotes",
      "250 of 1000 notes match",
      footerText,
      footerText.includes("250 of 1000 notes match")
    );

    // D5: partial first-launch background index reports "Searched X of Y" on both hits and misses.
    window.paneHost.showNotes(notes(5), 10000, "alpha", queryReq.generation, 5, false, 3200);
    const partialHitFooter = doc.getElementById("switcher-footer").textContent ?? "";
    check(
      "(D5) partial-index search footer prints 'Searched 3,200 of 10,000' on hits",
      "Searched 3,200 of 10,000",
      partialHitFooter,
      partialHitFooter.includes("Searched 3,200 of 10,000")
    );

    window.paneHost.showNotes([], 10000, "alpha", queryReq.generation, 0, false, 3200);
    const partialMissFooter = doc.getElementById("switcher-footer").textContent ?? "";
    check(
      "(D5) partial-index search footer stays visible on 0 hits so a miss reads honestly",
      "Searched 3,200 of 10,000",
      partialMissFooter,
      getComputedStyle(doc.getElementById("switcher-footer")).display !== "none" &&
        partialMissFooter.includes("Searched 3,200 of 10,000")
    );

    if (real) handlers.pane = real;
    else delete handlers.pane;
    press("Escape");
  }

  // (249) The letters that matched are marked in the title, and the title stays text.
  {
    if (!doc.querySelector(".pane").hasAttribute("data-switcher")) doc.getElementById("browse").click();
    search.value = "note"; search.dispatchEvent(new Event("input", { bubbles: true }));
    window.paneHost.showNotes([
      { filename: "t.md", title: "new <b>notes</b>", time: "1:00", preview: "x", titleHits: [7, 11] },
      { filename: "u.md", title: "Plain", time: "1:00", preview: "x" },
    ], 2, "note");
    const titles = [...doc.querySelectorAll(".switcher__title")];
    const marked = titles.map((t) => [...t.querySelectorAll(".switcher__match")].map((m) => m.textContent).join("|"));
    check("(249) the matched letters are marked", "note,", marked.join(","), marked.join(",") === "note,");
    check("(249) and the title is still what it was", "new <b>notes</b>", titles[0].textContent, titles[0].textContent === "new <b>notes</b>");
    search.value = ""; search.dispatchEvent(new Event("input", { bubbles: true }));
    press("Escape");
  }

  // (252) Browse Notes… and Actions… from the menu bar summon a hidden pane and open the panel in
  // one go, and the summon's own focus call lands after the panel took it.
  for (const [name, open, close, field] of [["⌘P", "openSwitcher", "openSwitcher", search], ["⌘K", "openActions", "openActions", doc.querySelector(".actions__search")]]) {
    window.paneHost[open]();
    window.paneHost.focusEditor();
    check(`(252) a late summon does not take the keyboard from ${name}`, true, doc.activeElement === field, doc.activeElement === field);
    window.paneHost[close]();
    window.paneHost.focusEditor();
    check(`(252) …and with ${name} closed it reaches the note`, true, view.contentDOM === doc.activeElement, view.contentDOM === doc.activeElement);
  }

  // ---- (268) ⌘P opens on the note before this one --------------------------------------------------
  {
    const listEl = doc.getElementById("switcher-list") ?? doc.querySelector(".switcher__list");
    const at = () => listEl.querySelector('.switcher__row[aria-selected="true"]')?.dataset.index ?? "none";
    const opens = (rows, before, then) => {
      window.paneHost.openSwitcher();
      window.paneHost.showNotes(rows, rows.length, "", undefined, undefined, false, undefined, false, before);
      const got = then ? then() : at();
      doc.querySelector(".switcher__search").dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
      return got;
    };
    const rows = notes(40).map((note, k) => ({ ...note, filename: `n${k}.md`, current: k === 0 || undefined }));
    const same = (name, want, got) => check(`(268) ${name}`, want, got, want === got);
    same("on the note before", "3", opens(rows, "n3.md"));
    same("with none, on the first that is not open", "1", opens(rows, null));
    same("nor when it is gone", "1", opens(rows, "deleted.md"));
    same("with the open note further down, on the first", "0", opens(rows.map((note, k) => ({ ...note, current: k === 5 || undefined })), null));
    same("with one note, on that one", "0", opens(rows.slice(0, 1), null));
    same("the order of the rows stays", "Note number 0,Note number 1,Note number 2",
      opens(rows, "n3.md", () => [...listEl.querySelectorAll(".switcher__title")].slice(0, 3).map((el) => el.textContent.trim()).join(",")));
    same("far down the list it is on screen", true, opens(rows, "n33.md", () => {
      const row = listEl.querySelector('.switcher__row[aria-selected="true"]').getBoundingClientRect(), box = listEl.getBoundingClientRect();
      return row.top >= box.top - 1 && row.bottom <= box.bottom + 1;
    }));
    // The pane is still the note's height when the rows arrive, and grows after.
    const pane = doc.querySelector(".pane"), tall = pane.style.height;
    pane.style.height = "240px";
    window.paneHost.openSwitcher();
    window.paneHost.showNotes(rows, rows.length, "", undefined, undefined, false, undefined, false, "n2.md");
    pane.style.height = "627px";
    await new Promise((resolve) => setTimeout(resolve, 80));
    same("a pane that grows under it shows the list from its top", 0, listEl.scrollTop);
    doc.querySelector(".switcher__search").dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
    pane.style.height = tall;
    same("a row that arrives again does not move the selection back", "4", opens(rows, "n3.md", () => {
      doc.querySelector(".switcher__search").dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true }));
      window.paneHost.showNotes(rows, rows.length, "", undefined, undefined, false, undefined, false, "n3.md");
      return at();
    }));
  }

  // ---- (271) ⌘K finds an action by another word for it ----------------------------------------------
  {
    const field = doc.querySelector(".actions__search");
    const finds = (word) => {
      field.value = word;
      field.dispatchEvent(new Event("input", { bubbles: true }));
      return [...doc.querySelectorAll(".actions__label")].map((el) => el.textContent).join(", ");
    };
    const same = (name, want, got) => check(`(271) ${name}`, want, got, want === got);
    window.paneHost.openActions();
    same("trash is Recently Deleted, then Delete Note", "Recently Deleted, Delete Note", finds("trash"));
    same("undo", "Recently Deleted", finds("undo"));
    same("remove", "Delete Note", finds("remove"));
    same("search", "Browse Notes, Find in Note", finds("search"));
    same("title", "Rename File…", finds("title"));
    same("share", "Copy as Markdown, Export…", finds("share"));
    same("font", "Settings…", finds("font"));
    same("theme", "Settings…", finds("theme"));
    same("folder", "Reveal in Finder", finds("folder"));
    same("a name comes before another word for it", "Copy as Markdown, Duplicate Note", finds("copy"));
    same("only the start of a word counts", "", finds("rash"));
    window.paneHost.setAutoSizing(false);
    same("the name on screen is the one searched", "Enable Window Auto-sizing", finds("enable"));
    window.paneHost.setAutoSizing(true);
    same("a search has no lines between its rows", 1, (finds("note"), doc.querySelectorAll(".actions__group").length));
    finds("");
    window.paneHost.openActions();
  }

  for (const field of doc.querySelectorAll('input:not([type="checkbox"])')) {
    const accent = doc.createElement("i"); accent.style.color = "var(--accent)"; doc.body.append(accent);
    const [want, got] = [getComputedStyle(accent).color, getComputedStyle(field).caretColor];
    check(`(284) the caret in ${field.className} is the accent`, want, got, want === got);
    accent.remove();
  }

  return { checked, failures };
}
