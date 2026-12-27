/*
 * The ⌘P switcher — design frame 1c, all five states.
 *
 * Holds no note data of its own: Swift sends rows already ordered, banded and time-formatted by
 * PaneKit, and this file draws them. Ordering rules that matter (the ~8-note grouping threshold, the
 * recency bands, the relative-time format) live in Swift where they are unit-tested.
 */

import { desiredOverlayHeight, OVERLAY_PANEL_HEIGHT, pointerMotion, markOverflow } from "./overlay";
import { composing } from "./ime";

export interface NoteSummary {
  filename: string;
  title: string;
  /** Preformatted by PaneKit: "now", "42m", "2h", "Thu", "Jul 30", "May 12, 2025". */
  time: string;
  preview: string;
  /** "Pinned", "Today", "Yesterday", "This week", "July"… Absent when the list is flat. */
  band?: string;
  pinned?: boolean;
  current?: boolean;
  /** Set when the query matched the body: the snippet replaces the preview, highlighted. */
  match?: { pre: string; hit: string; post: string };
  /** Where the query matched the title: UTF-16 `from, to` pairs in one flat list (249). */
  titleHits?: number[];
}

export interface SwitcherPaintSample {
  seq: number;
  query: string;
  isOpen: boolean;
  renderMs: number;
  raf1Ms: number;
  paintMs: number;
  rows: number;
  total: number;
}

interface SwitcherOptions {
  root: HTMLElement;
  pane: HTMLElement;
  onQuery: (query: string, generation: number, refresh: boolean) => void;
  onLoadMore: (generation: number, offset: number) => void;
  onOpen: (filename: string, generation: number) => void;
  onCreate: (title: string, generation: number) => void;
  onPin: (filename: string, generation: number) => void;
  onDelete: (filename: string, generation: number) => void;
  /** Delete Note's binding in force, so ⌃X deletes the selected row and its ✕ names the key (182). */
  isDeleteKey: (event: KeyboardEvent) => boolean;
  deleteKeyCaps: () => string;
  /** Recently Deleted (decision 20). `storedName` is the timestamped name in the holding folder. */
  onRestore: (storedName: string) => void;
  onRequestDeleted: () => void;
  /** Permanent removal from the holding folder, per row. No undo behind this one. */
  onForgetDeleted: (storedName: string) => void;
  /** Carries the height the panel wants, so the pane can grow to hold it (decision 45). */
  onVisibilityChange: (open: boolean, height: number) => void;
  /** Scratch-only in-page ⌘P paint timing for the bench harness (PLAN-0.8.0 §7). */
  onBenchPaint?: (sample: SwitcherPaintSample) => void;
}

/**
 * Which list is on screen.
 *
 * Recently Deleted is the same list with a different source and one different verb, so it is a mode
 * here rather than a second component: the rows, the bands, the keyboard model, the fade and the
 * stylesheet are all already right, and a second near-identical list is the kind of thing that
 * drifts out of step one fix at a time.
 */
type Mode = "notes" | "deleted";

const PIN_SVG = `<svg width="11" height="11" viewBox="0 0 14 14" aria-hidden="true"><circle cx="7" cy="5" r="3.4" fill="currentColor"/><line x1="7" y1="8" x2="7" y2="13.5" stroke="currentColor" stroke-width="1.8"/></svg>`;
const TRASH_SVG = `<svg width="12" height="12" viewBox="0 0 14 14" aria-hidden="true"><path d="M3 4h8l-.7 8.5H3.7zM2 4h10M5.5 4V2.5h3V4" fill="none" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round"/></svg>`;
const PIN_OUTLINE_SVG = `<svg width="12" height="12" viewBox="0 0 14 14" aria-hidden="true"><circle cx="7" cy="5" r="3" fill="none" stroke="currentColor" stroke-width="1.5"/><line x1="7" y1="8" x2="7" y2="13" stroke="currentColor" stroke-width="1.5"/></svg>`;

export function mountSwitcher(options: SwitcherOptions) {
  const { root, pane } = options;
  const search = root.querySelector<HTMLInputElement>(".switcher__search")!;
  const list = root.querySelector<HTMLElement>(".switcher__list")!;
  const footer = root.querySelector<HTMLElement>(".switcher__footer")!;

  let rows: NoteSummary[] = [];
  let selected = 0;
  /** Filename currently selected, so in-place list updates follow the note (225). */
  let selectedFilename: string | null = null;
  let query = "";
  let mode: Mode = "notes";
  /** Every deleted note, unfiltered. Searching this list is done here — see `applyQuery`. */
  let deleted: NoteSummary[] = [];
  /** Whether this opening has told Swift how tall it wants the pane — see `reportHeight`. */
  let heightReported = false;
  /** Suppresses premature queries while an input method is composing raw letters (213). */
  let composingQuery = false;
  let lastQuery = "";
  /** Monotonic generation incremented on every open, close, and search keystroke (225). */
  let queryGeneration = 0;
  /** Generation of the rows currently painted in the DOM; stale replies and actions are dropped. */
  let activeGeneration = 0;
  let totalMatches = 0;
  let totalNotes = 0;
  let indexedNotes = 0;
  let hasMore = false;
  let loadingMore = false;
  let lastRenderedBand: string | undefined;
  /** Scratch-only bench timing: armed only when Swift enables it in a bench scratch build. */
  let benchPaintEnabled = false;
  let paintSeq = 0;
  let pendingPaint: { seq: number; generation: number; query: string; isOpen: boolean; startedAt: number } | null = null;

  function setBenchPaintEnabled(enabled: boolean): void {
    benchPaintEnabled = enabled;
    if (!enabled) pendingPaint = null;
  }

  function isOpen(): boolean {
    return pane.hasAttribute("data-switcher");
  }

  function show(): void {
    pane.setAttribute("data-switcher", "");
    search.value = "";
    query = "";
    lastQuery = "";
    composingQuery = false;
    selected = 0;
    search.focus();
    heightReported = false;
    // Deliberately no height yet: the rows are a round trip away, so there is nothing to measure
    // until the first render. `reportHeight` does it then.
    options.onVisibilityChange(true, 0);
  }

  /**
   * Tells Swift how tall a pane this list wants — **once per opening**, at the first render.
   *
   * Swift used to work this out from a constant: `54 + 430 + 34` handed to
   * `paneHeight(forOverlay:)`, which adds the 54 again. So ⌘P grew the pane to 691pt whatever was
   * in it, and a six-note vault got a 370pt panel floating in the middle of it.
   *
   * Once, rather than on every keystroke: this list can go from 200 notes to three as you type, and
   * a window that resizes on every keystroke of a search is a window that will not sit still. The
   * panel keeps its own max-height, so a list that outgrows the pane scrolls (decision 45).
   *
   * ⌘K used to re-report on every keystroke and now does not — see the note on its `input` handler.
   * Once is enough for both, and for the same reason: an unfiltered list is the tallest either panel
   * can be, so the height asked for at opening already covers every filter that follows.
   */
  function reportHeight(): void {
    if (!isOpen() || heightReported) return;
    heightReported = true;
    options.onVisibilityChange(true, desiredOverlayHeight(root, list));
  }

  function open(): void {
    if (isOpen()) return;
    mode = "notes";
    queryGeneration += 1;
    selectedFilename = null;
    hasMore = false;
    loadingMore = false;
    lastRenderedBand = undefined;
    if (benchPaintEnabled) {
      paintSeq += 1;
      pendingPaint = {
        seq: paintSeq,
        generation: queryGeneration,
        query: "",
        isOpen: true,
        startedAt: performance.now(),
      };
    }
    pointer.reset();
    show();
    options.onQuery("", queryGeneration, true);
  }

  /**
   * Recently Deleted, in the switcher's clothes.
   *
   * Always opens rather than toggling: this arrives from a ⌘K row, and a row that sometimes closes
   * the thing it names is a row that does nothing half the time.
   */
  function openDeleted(): void {
    mode = "deleted";
    queryGeneration += 1;
    selectedFilename = null;
    hasMore = false;
    loadingMore = false;
    lastRenderedBand = undefined;
    pointer.reset();
    deleted = [];
    show();
    options.onRequestDeleted();
  }

  function close(): void {
    if (!isOpen()) return;
    queryGeneration += 1;
    hasMore = false;
    loadingMore = false;
    rows = [];
    selected = 0;
    selectedFilename = null;
    if (benchPaintEnabled) {
      paintSeq += 1;
      pendingPaint = null;
    }
    pane.removeAttribute("data-switcher");
    // Release row DOM while hidden so re-opening ⌘P never lays out stale rows before fresh ones arrive.
    list.innerHTML = "";
    footer.innerHTML = "";
    options.onVisibilityChange(false, 0);
  }

  /// What both entry points actually want. Pressing ⌘P or the switcher button a second time means
  /// "put this away" — the old `open()`-only binding made the button a one-way door.
  function toggle(): void {
    isOpen() ? close() : open();
  }

  // Escape, wherever the focus happens to be.
  //
  // The search field's own keydown handler covers the normal case, but focus inside the pane can sit
  // on a row, on a button, or nowhere at all after a click — and then Escape fell through to
  // CodeMirror's binding, which dismisses the whole pane instead of the list. Capture phase so it
  // wins before the editor sees it.
  document.addEventListener(
    "keydown",
    (event) => {
      if (event.key !== "Escape" || !isOpen() || composing(event)) return;
      event.preventDefault();
      event.stopPropagation();
      close();
    },
    true
  );

  /** The title with the matched letters marked, as a body match marks its snippet (249). */
  function titleHtml(note: NoteSummary): string {
    if (!note.title) return "Untitled";
    let html = "";
    let at = 0;
    const hits = note.titleHits ?? [];
    for (let i = 0; i + 1 < hits.length; i += 2) {
      html += escapeHtml(note.title.slice(at, hits[i]));
      html += `<span class="switcher__match">${escapeHtml(note.title.slice(hits[i], hits[i + 1]))}</span>`;
      at = hits[i + 1]!;
    }
    return html + escapeHtml(note.title.slice(at));
  }

  function escapeHtml(text: string): string {
    return text.replace(
      /[&<>"']/g,
      (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]!
    );
  }

  function render(
    notes: NoteSummary[],
    total: number,
    forQuery: string,
    generation?: number,
    matchCount?: number,
    more?: boolean,
    indexed?: number,
    prefetch = false,
    before: string | null = null
  ): void {
    // A `requestNotes` already in flight when Recently Deleted opened would otherwise land here and
    // replace the deleted list with the vault's — the two share one panel and one round trip.
    if (mode !== "notes") return;

    // Latest-only: ignore stale replies from a superseded query or closed opening (225).
    const gen = generation ?? queryGeneration;
    if (gen !== queryGeneration) return;

    const preserveSelection = forQuery === query && activeGeneration === gen && selectedFilename !== null;
    activeGeneration = gen;
    rows = notes;
    query = forQuery;
    totalMatches = matchCount ?? notes.length;
    totalNotes = total;
    indexedNotes = indexed ?? total;
    hasMore = Boolean(more);
    loadingMore = prefetch; // Swift owns the final page until append (236).
    lastRenderedBand = undefined;

    if (preserveSelection && selectedFilename) {
      const idx = rows.findIndex((n) => n.filename === selectedFilename);
      if (idx >= 0) {
        selected = idx;
      } else if (selected >= rows.length) {
        selected = Math.max(0, rows.length - 1);
      }
    } else if (!forQuery) {
      // On the note before this one, so ⌘P ⏎ goes back and forth; with none, the first that is not open (268).
      const at = rows.findIndex((n) => n.filename === before);
      selected = Math.max(0, at >= 0 ? at : rows.findIndex((n) => !n.current));
    } else if (selected >= rows.length) {
      selected = Math.max(0, rows.length - 1);
    }
    selectedFilename = rows[selected]?.filename ?? null;

    search.placeholder = total === 0 ? "Search notes…" : `Search ${total} notes…`;

    // Below the grouping threshold the bands are suppressed. Swift decides by omitting `band`;
    // the attribute is a belt-and-braces so a stray header cannot render.
    root.toggleAttribute("data-flat", !notes.some((n) => n.band));

    if (total === 0) {
      renderEmptyVault();
    } else if (rows.length === 0) {
      renderNoResults();
    } else {
      renderRows(total);
      if (!preserveSelection && !forQuery) {
        opening = true;
        showFromTop();
      }
    }

    if (
      benchPaintEnabled &&
      pendingPaint &&
      pendingPaint.generation === gen &&
      pendingPaint.query === forQuery
    ) {
      const { seq, isOpen: openTiming, startedAt } = pendingPaint;
      pendingPaint = null;
      // Force synchronous layout so `renderMs` measures input/open -> DOM updated AND laid out.
      void list.offsetHeight;
      const renderMs = performance.now() - startedAt;
      const renderedRows = rows.length;
      requestAnimationFrame(() => {
        if (seq !== paintSeq || !isOpen() || mode !== "notes") return;
        const raf1Ms = performance.now() - startedAt;
        requestAnimationFrame(() => {
          if (seq !== paintSeq || !isOpen() || mode !== "notes") return;
          options.onBenchPaint?.({
            seq,
            query: forQuery,
            isOpen: openTiming,
            renderMs,
            raf1Ms,
            paintMs: performance.now() - startedAt,
            rows: renderedRows,
            total,
          });
        });
      });
    }
  }

  /** Appends the next page of the frozen empty-query list without disturbing existing DOM or scroll (225). */
  function append(moreRows: NoteSummary[], generation: number, more: boolean): void {
    if (mode !== "notes" || !isOpen()) return;
    if (generation !== queryGeneration || generation !== activeGeneration) return;
    loadingMore = false;
    hasMore = more;
    if (moreRows.length === 0) {
      updateFade();
      return;
    }

    const startIndex = rows.length;
    rows = rows.concat(moreRows);
    const html = buildRowsHtml(moreRows, startIndex);
    const fade = list.querySelector(".switcher__fade");
    if (fade) {
      fade.insertAdjacentHTML("beforebegin", html);
    } else {
      list.insertAdjacentHTML("beforeend", html);
    }
    updateFade();
  }

  /**
   * The deleted list arrives whole and is searched here rather than in Swift.
   *
   * The vault's search is in Swift because it is full-text over 200 notes and needs the index
   * (decision 23). This one is a title match over a handful of rows that are already in hand, and
   * routing every keystroke through the bridge to do it would be slower and more code.
   */
  function renderDeleted(notes: NoteSummary[]): void {
    if (mode !== "deleted") return;
    deleted = notes;
    applyQuery();
  }

  function applyQuery(): void {
    const needle = query.toLowerCase().trim();
    rows = needle
      ? deleted
          .filter((n) => n.title.toLowerCase().includes(needle))
          .map((n) => {
            const at = n.title.toLowerCase().indexOf(needle);
            const sameLength = n.title.toLowerCase().length === n.title.length;
            return sameLength ? { ...n, titleHits: [at, at + needle.length] } : n;
          })
      : deleted.slice();

    if (selected >= rows.length) selected = Math.max(0, rows.length - 1);
    root.toggleAttribute("data-flat", true);
    // Naming the place rather than offering to search nothing — the empty panel below already says
    // what is going on, and "Search 0 deleted notes…" reads like a bug.
    search.placeholder =
      deleted.length === 0
        ? "Recently Deleted"
        : deleted.length === 1
          ? "Search 1 deleted note…"
          : `Search ${deleted.length} deleted notes…`;

    if (deleted.length === 0) {
      renderNothingDeleted();
      return;
    }
    if (rows.length === 0) {
      list.innerHTML = `<div class="switcher__noresults">No deleted notes match “${escapeHtml(query)}”</div>`;
      footer.innerHTML = "";
      footer.style.display = "none";
      return;
    }
    renderRows(deleted.length);
  }

  function renderNothingDeleted(): void {
    list.innerHTML = `
      <div class="switcher__empty">
        <div class="switcher__empty-title">Nothing deleted</div>
      </div>`;
    footer.innerHTML = "";
    footer.style.display = "none";
    reportHeight();
  }

  function renderEmptyVault(): void {
    list.innerHTML = `
      <div class="switcher__empty">
        <div class="switcher__empty-title">No notes yet</div>
      </div>`;
    footer.innerHTML = "";
    footer.style.display = "none";
    reportHeight();
  }

  function formatCount(n: number): string {
    return n.toLocaleString("en-US");
  }

  /** A dead end becomes capture: ⏎ creates a note whose first line is the query. */
  function renderNoResults(): void {
    list.innerHTML = `
      <div class="switcher__noresults">No notes match “${escapeHtml(query)}”</div>
      <div class="switcher__create" data-create>
        <span>Create note <strong>“${escapeHtml(query)}”</strong></span>
        <span class="switcher__create-spacer"></span>
        <kbd>⏎</kbd>
      </div>`;
    if (mode === "notes" && query && indexedNotes < totalNotes) {
      // D5 + decision 76: while first-launch background indexing is still catching up, say how
      // much of the vault has been searched so a miss reads honestly.
      footer.style.display = "";
      footer.innerHTML = `<span class="switcher__count">Searched ${formatCount(indexedNotes)} of ${formatCount(totalNotes)}</span><span class="switcher__hint">⏎ create</span>`;
    } else {
      footer.innerHTML = "";
      footer.style.display = "none";
    }
    reportHeight();
  }

  function actionsHtml(): string {
    return mode === "deleted"
      ? `<span class="switcher__actions"><button class="switcher__action switcher__action--danger" data-forget aria-label="Delete permanently" data-tip="Delete permanently">${TRASH_SVG}</button></span>`
      : `<span class="switcher__actions"><button class="switcher__action" data-pin aria-label="Pin" data-tip="Pin ⌘⏎">${PIN_OUTLINE_SVG}</button><button class="switcher__action" data-delete aria-label="Delete" data-tip="Delete ${options.deleteKeyCaps()}">✕</button></span>`;
  }

  function buildRowsHtml(slice: NoteSummary[], startIndex: number): string {
    let html = "";
    const actions = actionsHtml();
    for (let i = 0; i < slice.length; i += 1) {
      const note = slice[i]!;
      const index = startIndex + i;
      if (note.band && note.band !== lastRenderedBand) {
        html += `<div class="switcher__group">${escapeHtml(note.band)}</div>`;
        lastRenderedBand = note.band;
      }

      // A body match replaces the first-line preview with the matched snippet.
      const preview = note.match
        ? `<span class="switcher__preview">${escapeHtml(note.match.pre)}<span class="switcher__match">${escapeHtml(note.match.hit)}</span>${escapeHtml(note.match.post)}</span>`
        : `<span class="switcher__preview">${escapeHtml(note.preview)}</span>`;

      // While searching, the time moves to the right edge and the separator dot goes with it.
      // `time · preview` reads as one phrase, which is right when the preview is the note's own first
      // line — but a search snippet is an answer to the query, not a continuation of the timestamp,
      // and leading with the date buries it. Swift suppresses recency bands during a search for the
      // same reason: the list is ordered by relevance, so a date is metadata, not structure.
      const meta = query
        ? `${preview}<span class="switcher__time">${escapeHtml(note.time)}</span>`
        : `<span class="switcher__time">${escapeHtml(note.time)}</span><span class="switcher__dot">·</span>${preview}`;

      const isSelected = index === selected;
      // Only the selected row carries `.switcher__actions` (moved in O(1) on selection change);
      // `.switcher__row-top` keeps `min-height: 22px` so every row has identical height while
      // avoiding ~600 hidden button/SVG nodes across a 100-row page.
      // On large pages (> 35 rows), rows past index 15 (> 2 full viewports below the fold) defer
      // off-screen layout/paint via `content-visibility: auto` while staying in the real DOM (227).
      const deferOffscreen = rows.length > 35 && index >= 16;
      const rowClass = deferOffscreen ? "switcher__row switcher__row--deferred" : "switcher__row";
      html += `<div class="${rowClass}" role="option" data-index="${index}" aria-selected="${isSelected}"><div class="switcher__row-top"><span class="switcher__title">${titleHtml(note)}</span>${note.pinned ? `<span class="switcher__pin">${PIN_SVG}</span>` : ""}${note.current ? `<span class="switcher__badge">CURRENT</span>` : ""}${isSelected ? actions : ""}</div><div class="switcher__meta${query ? " switcher__meta--search" : ""}">${meta}</div></div>`;
    }
    return html;
  }

  function renderRows(total: number): void {
    lastRenderedBand = undefined;
    const html = buildRowsHtml(rows, 0);

    // Batch all DOM writes before layout reads so WebKit runs one layout pass instead of three.
    list.innerHTML = html + `<div class="switcher__fade" aria-hidden="true"></div>`;

    footer.style.display = "";
    const hints =
      mode === "deleted"
        ? `<span class="switcher__count">${total} deleted</span><span class="switcher__hint switcher__hint--navigate">↑↓ navigate</span><span class="switcher__hint">⏎ restore</span>`
        : query
          ? indexedNotes < total
            ? `<span class="switcher__count">Searched ${formatCount(indexedNotes)} of ${formatCount(total)}</span><span class="switcher__hint">⏎ open</span>`
            : `<span class="switcher__count">${totalMatches} of ${total} notes match</span><span class="switcher__hint">⏎ open</span>`
          : total < 8
            ? `<span class="switcher__count">${total} notes</span><span class="switcher__hint">⏎ open</span><span class="switcher__hint">⌘N new</span>`
            : `<span class="switcher__count">${total} notes</span><span class="switcher__hint switcher__hint--navigate">↑↓ navigate</span><span class="switcher__hint">⏎ open</span><span class="switcher__hint">⌘⏎ pin</span>`;
    footer.innerHTML = hints;

    // Single layout read block BEFORE toggling `data-overflows`/`data-at-end`.
    const scrollHeight = list.scrollHeight;
    const clientHeight = list.clientHeight;
    const scrollTop = list.scrollTop;
    if (isOpen() && !heightReported) {
      heightReported = true;
      const chrome = root.offsetHeight - clientHeight;
      options.onVisibilityChange(true, Math.min(chrome + scrollHeight, OVERLAY_PANEL_HEIGHT));
    }

    const overflows = scrollHeight > clientHeight + 1;
    root.toggleAttribute("data-overflows", overflows);
    root.toggleAttribute(
      "data-at-end",
      overflows && !hasMore && scrollTop + clientHeight >= scrollHeight - 1
    );
    if (selected !== 0 || scrollTop !== 0) {
      scrollSelectedIntoView();
    }
  }

  /**
   * Whether the fade is drawn, and whether there is still anything under it.
   *
   * The fade says "there is more below". With a short list there is not, and it was washing out the
   * last row's preview instead — visible with as few as three notes, and reading as a rendering
   * fault rather than an affordance. The same is true at the end of a long list, which the old
   * absolutely-positioned fade hid by accident: it scrolled away with the content. Now that it is
   * pinned it would sit over the last row forever, so the end of the scroll has to be watched.
   */
  function updateFade(): void {
    // While more pages remain on an empty query, the fade stays: there is more below.
    markOverflow(root, list, hasMore);
  }

  function maybeLoadMore(): void {
    if (mode !== "notes" || !isOpen() || query !== "" || !hasMore || loadingMore) return;
    if (activeGeneration !== queryGeneration) return;
    loadingMore = true;
    options.onLoadMore(activeGeneration, rows.length);
  }

  /** The list from its top, or only as far down as the selected note needs. The pane grows after the rows arrive,
   *  so this is done again at its new height, until the list is used (268). */
  let opening = false;
  function showFromTop(): void {
    list.scrollTop = 0;
    scrollSelectedIntoView();
  }
  new ResizeObserver(() => { if (opening) showFromTop(); }).observe(list);
  for (const used of ["wheel", "pointerdown"]) list.addEventListener(used, () => { opening = false; }, { passive: true });
  search.addEventListener("input", () => { opening = false; });

  function scrollSelectedIntoView(): void {
    list
      .querySelector<HTMLElement>(`[data-index="${selected}"]`)
      ?.scrollIntoView({ block: "nearest" });
  }

  /**
   * Arrow keys stop at the ends. They do not wrap.
   *
   * Measured against Raycast Notes, which is the reference this panel is built to: ArrowDown on its
   * last row moves nothing at all — not the selection, not the scroll offset — and ArrowUp on its
   * first behaves the same. Fourteen notes, four presses past the end, and every reading identical.
   *
   * The modulo that used to be here made the list a carousel, and a carousel is a surprise in a list
   * you are reading top to bottom: the one keystroke that should do nothing threw you back to the
   * first note instead, which reads as the panel having jumped rather than as having stopped.
   */
  function move(delta: number): void {
    if (rows.length === 0) return;
    opening = false;
    select(Math.min(rows.length - 1, Math.max(0, selected + delta)), { scroll: true });
    if (delta > 0 && selected >= rows.length - 15) {
      maybeLoadMore();
    }
  }

  /** One selected row, and the pointer moves it — see the note on `select` in action-panel.ts. */
  function select(index: number, selectOpts: { scroll?: boolean } = {}): void {
    if (index === selected && !selectOpts.scroll) return;
    const prevRow = list.querySelector<HTMLElement>(`.switcher__row[data-index="${selected}"]`);
    const nextRow = list.querySelector<HTMLElement>(`.switcher__row[data-index="${index}"]`);
    const actionsEl = prevRow?.querySelector<HTMLElement>(".switcher__actions");
    if (prevRow && prevRow !== nextRow) {
      prevRow.setAttribute("aria-selected", "false");
    }
    selected = index;
    selectedFilename = rows[selected]?.filename ?? null;
    if (nextRow) {
      nextRow.setAttribute("aria-selected", "true");
      const top = nextRow.querySelector<HTMLElement>(".switcher__row-top");
      if (top && !top.querySelector(".switcher__actions")) {
        if (actionsEl) {
          top.appendChild(actionsEl);
        } else {
          top.insertAdjacentHTML("beforeend", actionsHtml());
        }
      }
    }
    if (selectOpts.scroll) scrollSelectedIntoView();
  }

  function activate(): void {
    if (mode === "deleted") {
      // No "create from the query" fallback here: the point of this list is getting something
      // specific back, and inventing a new note out of a failed search for an old one is a
      // different intention wearing the same keystroke.
      const row = rows[selected];
      if (row) {
        options.onRestore(row.filename);
        close();
      }
      return;
    }

    if (activeGeneration !== queryGeneration) return;

    if (rows.length === 0) {
      // Empty vault or no results — either way, ⏎ makes a note.
      options.onCreate(query, activeGeneration);
      close();
      return;
    }
    options.onOpen(rows[selected]!.filename, activeGeneration);
    close();
  }

  // ---- Events -------------------------------------------------------------------------------

  function submitQuery(): void {
    const startedAt = benchPaintEnabled ? performance.now() : 0;
    const value = search.value;
    if (value === lastQuery) return;
    lastQuery = value;
    selected = 0;
    selectedFilename = null;
    if (mode === "deleted") {
      query = value;
      applyQuery();
    } else {
      queryGeneration += 1;
      hasMore = false;
      loadingMore = false;
      if (benchPaintEnabled) {
        paintSeq += 1;
        pendingPaint = { seq: paintSeq, generation: queryGeneration, query: value, isOpen: false, startedAt };
      }
      options.onQuery(value, queryGeneration, false);
    }
  }

  // Wait for an input method to commit before querying, so typing Pinyin does not flash
  // "No notes match 'ni hao'" on every keystroke (213).
  search.addEventListener("compositionstart", () => {
    composingQuery = true;
  });

  search.addEventListener("compositionend", () => {
    composingQuery = false;
    submitQuery();
  });

  search.addEventListener("input", () => {
    if (composingQuery) return;
    submitQuery();
  });

  search.addEventListener("keydown", (event) => {
    // An input method's ⏎ and Esc are its own (204).
    if (composing(event)) return;
    // Decision 182: Delete Note's key acts on the selected row here, as ⌘⏎ pins it. Not in Recently
    // Deleted, where the row's only delete has no undo behind it.
    if (mode === "notes" && rows.length > 0 && options.isDeleteKey(event)) {
      event.preventDefault();
      if (activeGeneration === queryGeneration) {
        options.onDelete(rows[selected]!.filename, activeGeneration);
      }
      return;
    }
    switch (event.key) {
      case "ArrowDown":
        event.preventDefault();
        move(1);
        break;
      case "ArrowUp":
        event.preventDefault();
        move(-1);
        break;
      case "Enter":
        event.preventDefault();
        if (event.metaKey && mode === "notes" && rows.length > 0) {
          if (activeGeneration === queryGeneration) {
            options.onPin(rows[selected]!.filename, activeGeneration);
          }
        } else {
          activate();
        }
        break;
      case "Escape":
        event.preventDefault();
        close();
        break;
    }
  });

  // Programmatic scrolls fire this too, so the arrow keys are covered by the same line as the wheel.
  list.addEventListener("scroll", () => {
    updateFade();
    if (list.scrollTop + list.clientHeight >= list.scrollHeight - 400) {
      maybeLoadMore();
    }
  });

  // Only a pointer that moved takes the selection (183).
  const pointer = pointerMotion();
  list.addEventListener("mousemove", (event) => {
    if (!pointer.moved(event)) return;
    const row = (event.target as HTMLElement).closest<HTMLElement>(".switcher__row");
    if (row?.dataset.index) select(Number(row.dataset.index));
  });

  list.addEventListener("mousedown", (event) => {
    const target = event.target as HTMLElement;

    if (target.closest("[data-create]")) {
      event.preventDefault();
      if (activeGeneration === queryGeneration) {
        options.onCreate(query, activeGeneration);
        close();
      }
      return;
    }

    const row = target.closest<HTMLElement>(".switcher__row");
    if (!row) return;
    const index = Number(row.dataset.index);
    const note = rows[index];
    if (!note) return;

    event.preventDefault();
    selected = index;
    selectedFilename = note.filename;
    // The row's own buttons come first, and `data-forget` in particular *must*: in deleted mode a
    // bare row click restores, so testing that branch first swallows every click on the trash and
    // silently does the opposite of what the button says. Measured — the note came back into the
    // vault and opened.
    if (target.closest("[data-forget]")) {
      options.onForgetDeleted(note.filename);
    } else if (mode === "deleted") {
      options.onRestore(note.filename);
      close();
    } else if (activeGeneration !== queryGeneration) {
      return;
    } else if (target.closest("[data-pin]")) {
      options.onPin(note.filename, activeGeneration);
    } else if (target.closest("[data-delete]")) {
      options.onDelete(note.filename, activeGeneration);
    } else {
      options.onOpen(note.filename, activeGeneration);
      close();
    }
  });


  return { open, close, toggle, render, append, renderDeleted, openDeleted, isOpen, setBenchPaintEnabled };
}
