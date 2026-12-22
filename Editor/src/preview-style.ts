/**
 * What the note in Settings › Appearance looks like (258): a short sample laid out by this page, with its
 * theme, accent, size and appearance, and handed over as places and colours. Settings draws it, so a
 * theme somebody wrote shows as itself and not as a guess.
 */

export interface PreviewText {
  text: string; x: number; y: number; size: number; weight: number; italic: boolean;
  families: string[]; color: number[]; kern: number; strike: boolean;
}
export interface PreviewShape { x: number; y: number; w: number; h: number; radius: number; line: number; color: number[] }
export interface PreviewStyle { background: number[]; texts: PreviewText[]; shapes: PreviewShape[] }

/** The lines as live preview draws them, without the widgets that draw nothing. */
const SAMPLE = `
<div class="cm-line pane-line-h1">Trip to Kyoto</div><div class="cm-line pane-line-blank"><br></div>
<div class="cm-line pane-line-li-1"><span class="pane-list-marker pane-bullet-1"><i></i></span>Hotel near <span class="pane-link">the station</span></div>
<div class="cm-line pane-line-li-1 pane-line-gap pane-line-gap-item"><span class="pane-task pane-task--done"></span><span class="pane-task-done-text">Ask Dana about the budget</span></div>
<div class="cm-line pane-line-blank pane-line-blank-after"><br></div>
<div class="cm-line pane-line-quote pane-line-quote-first">Trains stop at midnight.</div>`.replace(/\n/g, "");

/** Any CSS colour as sRGB, by painting it: `color-mix()` computes to a space nothing else reads. */
function painter(): (color: string) => number[] {
  const canvas = document.createElement("canvas");
  canvas.width = canvas.height = 1;
  const context = canvas.getContext("2d", { willReadFrequently: true })!;
  return (color) => {
    context.clearRect(0, 0, 1, 1);
    context.fillStyle = "transparent";
    context.fillStyle = color;
    context.fillRect(0, 0, 1, 1);
    const [r, g, b, a] = context.getImageData(0, 0, 1, 1).data;
    return [r! / 255, g! / 255, b! / 255, a! / 255];
  };
}

export function previewStyle(editor: HTMLElement, width: number): PreviewStyle {
  const host = document.createElement("div");
  host.setAttribute("aria-hidden", "true");
  host.style.cssText = `position:absolute;left:0;top:0;width:${width}px;visibility:hidden;pointer-events:none;contain:layout`;
  host.innerHTML = `<div class="${editor.className}"><div class="cm-scroller"><div class="cm-content cm-lineWrapping" style="padding:0">${SAMPLE}</div></div></div>`;
  editor.parentElement!.append(host);
  try {
    const rgba = painter();
    const origin = host.getBoundingClientRect();
    const texts: PreviewText[] = [];
    const shapes: PreviewShape[] = [];
    const shape = (rect: { left: number; top: number; width: number; height: number }, color: string, radius: number, line = 0) =>
      shapes.push({ x: rect.left - origin.left, y: rect.top - origin.top, w: rect.width, h: rect.height, radius, line, color: rgba(color) });

    const walker = document.createTreeWalker(host, NodeFilter.SHOW_TEXT);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      const el = node.parentElement!;
      const style = getComputedStyle(el);
      const range = document.createRange();
      range.selectNodeContents(node);
      const rect = range.getBoundingClientRect();
      texts.push({
        text: node.nodeValue!,
        x: rect.left - origin.left,
        y: rect.top - origin.top,
        size: Number.parseFloat(style.fontSize),
        weight: Number.parseFloat(style.fontWeight),
        italic: style.fontStyle !== "normal",
        families: style.fontFamily.split(",").map((name) => name.trim().replace(/^["']|["']$/g, "")),
        color: rgba(style.color),
        kern: Number.parseFloat(style.letterSpacing) || 0,
        strike: style.textDecorationLine.includes("line-through"),
      });
    }

    const bullet = host.querySelector<HTMLElement>(".pane-list-marker i")!;
    const dot = getComputedStyle(bullet);
    shape(bullet.getBoundingClientRect(), dot.backgroundColor, Number.parseFloat(dot.borderTopLeftRadius) || 0);

    const box = host.querySelector<HTMLElement>(".pane-task")!;
    const outline = getComputedStyle(box), fill = getComputedStyle(box, "::after");
    const at = box.getBoundingClientRect();
    shape(at, outline.borderTopColor, Number.parseFloat(outline.borderTopLeftRadius) || 0, Number.parseFloat(outline.borderTopWidth) || 0);
    const w = Number.parseFloat(fill.width) || 0, h = Number.parseFloat(fill.height) || 0;
    shape({ left: at.left + (at.width - w) / 2, top: at.top + (at.height - h) / 2, width: w, height: h }, fill.backgroundColor, Number.parseFloat(fill.borderTopLeftRadius) || 0);

    const quote = host.querySelector<HTMLElement>(".pane-line-quote")!;
    const bar = quote.getBoundingClientRect();
    const style = getComputedStyle(quote);
    const probe = document.createElement("i");
    probe.style.color = "color-mix(in oklab, var(--accent) 55%, transparent)";
    quote.append(probe);
    const edge = Number.parseFloat(style.getPropertyValue("--text-edge")) || 0;
    shape({ left: bar.left + edge, top: bar.top, width: 2, height: bar.height }, getComputedStyle(probe).color, 0);

    probe.style.color = "var(--panel-bg)";
    return { background: rgba(getComputedStyle(probe).color), texts, shapes };
  } finally {
    host.remove();
  }
}
