/*
 * What is painted, read off the pixels, run once at 1x and once at 2x (`PROBE_SCALE`).
 *
 * The style can be right and the paint wrong: WebKit floors a border to whole device pixels but
 * places an absolutely positioned child at the fraction it was given, so a box that is centred at
 * 2x was off by half a pixel at 1x (205's checkbox, LAB 2026-10-09). Only the pixels say so.
 */

export async function run(view, _bar, doc) {
  const failures = [];
  let checked = 0;
  const check = (name, want, got) => {
    checked += 1;
    if (JSON.stringify(want) !== JSON.stringify(got)) failures.push({ case: `${devicePixelRatio}x · ${name}`, want: JSON.stringify(want), got: JSON.stringify(got) });
  };

  const shot = async (rect, pad) => {
    const r = await window.webkit.messageHandlers.probeShot.postMessage({
      x: rect.left - pad, y: rect.top - pad, width: rect.width + 2 * pad, height: rect.height + 2 * pad,
    });
    const bytes = Uint8Array.from(atob(r.rgba), (c) => c.charCodeAt(0));
    return { width: r.width, height: r.height, at: (x, y) => [...bytes.subarray((y * r.width + x) * 4, (y * r.width + x) * 4 + 3)] };
  };
  const rgb = (css) => css.match(/\d+(\.\d+)?/g).slice(0, 3).map(Number);
  const near = (p, a, b) => {
    const d = (q) => q.reduce((s, v, i) => s + (v - p[i]) ** 2, 0);
    return d(a) < d(b);
  };
  /** Runs of "paint" and "not paint" along a line through the box: [ring, gap, fill, gap, ring]. */
  const runs = (img, points, paint, ground) => {
    const out = [];
    let last = null;
    for (const [x, y] of points) {
      const on = near(img.at(x, y), paint, ground);
      if (on === last) out[out.length - 1]++;
      else out.push(1);
      last = on;
    }
    return out.slice(1, -1); // the ground outside the box on either side
  };

  // ---- (205) The done checkbox's fill is centred in its ring --------------------------------------
  window.paneHost.loadNote("pixels.md", "top\n\n- [x] done item\n\nend\n", 0, false);
  view.contentDOM.blur();
  await new Promise((resolve) => setTimeout(resolve, 100));
  const box = doc.querySelector(".pane-task--done");
  if (!box) {
    check("(205) a done checkbox is drawn", "a box", "none");
    return { checked, failures };
  }
  const paint = rgb(getComputedStyle(box).borderTopColor);
  const pad = 2;
  const img = await shot(box.getBoundingClientRect(), pad);
  const ground = img.at(0, 0);
  const s = devicePixelRatio;
  const mid = Math.floor(img.height / 2), centre = Math.floor(img.width / 2);
  const across = runs(img, Array.from({ length: img.width }, (_, x) => [x, mid]), paint, ground);
  const down = runs(img, Array.from({ length: img.height }, (_, y) => [centre, y]), paint, ground);
  check("(205) across the done box: ring, gap, fill, gap, ring, the gaps equal", [across[0], across[1], across[2], across[1], across[0]], across);
  check("(205) down the done box: the same", [down[0], down[1], down[2], down[1], down[0]], down);
  check("(205) the box is as wide as it is tall", across, down);
  // At 2x the box is as it always was: a 3px ring, 5px gaps, a 12px fill.
  if (s === 2) check("(205) at 2x the done box is unchanged", [3, 5, 12, 5, 3], across);
  // At 1x the fill keeps 2x's share of the box (12 of 28 is 6 of 14), and the ring is WebKit's 1px.
  if (s === 1) check("(205) at 1x the fill keeps its share of the box", [1, 3, 6, 3, 1], across);

  // ---- (250) The bar, the fill and the rule are painted, and start where the text does ------------
  window.paneHost.loadNote("edge.md", "top\n\n> quote\n\n```\ncode\n```\n\n---\n\n> ---\n\nend\n", 0, false);
  view.contentDOM.blur();
  await new Promise((resolve) => setTimeout(resolve, 100));
  const lines = [...view.contentDOM.querySelectorAll(".cm-line")];
  /** Where the first and last pixels unlike the page stand along a line's middle, in points from its left. */
  const extent = async (el) => {
    const b = el.getBoundingClientRect();
    const got = await shot({ left: b.left, top: Math.ceil(b.top), width: b.width, height: Math.floor(b.height) }, 0); // whole points: a part of one doubles the picture at 1x
    const page = got.at(0, 1);
    const y = Math.floor(got.height / 2);
    const off = [];
    for (const row of [y - 1, y, y + 1]) for (let x = 0; x < got.width; x++) {
      if (got.at(x, row).some((v, k) => Math.abs(v - page[k]) > 3)) off.push(x);
    }
    return off.length ? [Math.min(...off) / s, Math.round((got.width - 1 - Math.max(...off)) / s)] : "nothing painted";
  };
  check("(250) a quote's bar starts on the text edge", 6, (await extent(lines[2]))[0]);
  check("(250) a code block's fill runs from the text edge to the text's right", [6, 2], await extent(lines[5]));
  check("(250) so does a rule", [6, 2], await extent(lines[8]));
  check("(250) a quoted rule keeps the bar", 6, (await extent(lines[10]))[0]);

  // ---- (270) An open task is in the accent, a done one is grey --------------------------------------
  for (const mode of ["light", "dark"]) {
    window.paneHost.applySettings({ appearance: mode, accent: "#c98a1f" });
    window.paneHost.loadNote("tasks.md", "top\n\n- [ ] open\n- [x] done `code` words\n\nend\n", 0, false);
    view.contentDOM.blur();
    await new Promise((resolve) => setTimeout(resolve, 120));
    const colour = (el, pseudo, prop) => rgb(getComputedStyle(el, pseudo)[prop]).join();
    const token = (name) => {
      const el = doc.createElement("i");
      el.style.color = `var(${name})`;
      doc.querySelector(".pane").append(el);
      const got = rgb(getComputedStyle(el).color).join();
      el.remove();
      return got;
    };
    const open = doc.querySelector(".pane-task--todo"), done = doc.querySelector(".pane-task--done");
    const middle = async (el) => { const m = await shot(el.getBoundingClientRect(), 0); return [m.at(Math.floor(m.width / 2), Math.floor(m.height / 2)), m.at(0, Math.floor(m.height / 2))]; };
    const close = (a, b) => a.slice(0, 3).every((v, k) => Math.abs(v - b.split(",")[k]) <= 12);
    check(`(270) ${mode}: the open box's ring is painted in the accent`, true, close((await middle(open))[1], token("--accent")));
    const [dot, ring] = await middle(done);
    check(`(270) ${mode}: the done box's ring is painted grey`, true, close(ring, token("--checkbox-border")));
    check(`(270) ${mode}: and so is its dot`, true, close(dot, token("--text-quaternary")));
    const words = doc.querySelector(".pane-task-done-text"), code = [...doc.querySelectorAll(".pane-code")].find((el) => el.textContent.includes("code"));
    check(`(270) ${mode}: code in a done task is as grey as its words`, colour(words, null, "color"), colour(code.querySelector("*") ?? code, null, "color"));
  }
  window.paneHost.applySettings({ appearance: "system", accent: "#c98a1f" });

  // ---- (272) ⌘P draws the pin and the trash ⌘K draws ------------------------------------------------
  {
    window.paneHost.openSwitcher();
    window.paneHost.showNotes([{ filename: "a.md", title: "A", time: "now", preview: "a", pinned: true }, { filename: "b.md", title: "B", time: "now", preview: "b" }], 2, "");
    const drawing = (svg) => [...svg.querySelectorAll("path")].map((el) => el.getAttribute("d")).join(" ");
    const row = {}, menu = {};
    for (const [name, selector] of [["pin", "[data-pin] svg"], ["trash", "[data-delete] svg"], ["mark", ".switcher__pin svg"]]) row[name] = doc.querySelector(selector);
    const bar = doc.querySelector("#pin svg");
    window.paneHost.openSwitcher();
    window.paneHost.openActions();
    for (const el of doc.querySelectorAll(".actions__row")) menu[el.querySelector(".actions__label").textContent] = drawing(el.querySelector("svg"));
    window.paneHost.openActions();
    check("(272) the row's pin", menu["Pin Note"] ?? menu["Unpin Note"], row.pin ? drawing(row.pin) : "none");
    check("(272) the row's trash", menu["Delete Note"], row.trash ? drawing(row.trash) : "none");
    check("(272) the mark on a pinned row", menu["Pin Note"] ?? menu["Unpin Note"], row.mark ? drawing(row.mark) : "none");
    check("(272) the title bar's pin", menu["Pin Note"] ?? menu["Unpin Note"], bar ? drawing(bar) : "none");
    check("(272) at 14 px, on whole pixels in its button", "14 14", row.pin ? `${row.pin.getAttribute("width")} ${row.pin.getAttribute("height")}` : "none");
  }

  return { checked, failures };
}
