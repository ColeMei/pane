/**
 * The accent as text (253). A fill or a bullet can be any accent; words in it have to be readable,
 * and none of the four offered reaches 4.5:1 on both a light and a dark pane.
 */

/** The hardest backgrounds the translucent pane puts behind text: light over a black window, dark
 * over a white one. Measured off the screen, 2026-12-22 (LAB). */
export const SURFACE = { light: "#d7d7d9", dark: "#424244" } as const;

type RGB = [number, number, number];

export function parseHex(hex: string): RGB | null {
  const m = /^#?([0-9a-f]{3}|[0-9a-f]{6})$/i.exec(hex.trim());
  if (!m) return null;
  const full = m[1]!.length === 3 ? [...m[1]!].map((c) => c + c).join("") : m[1]!;
  return [0, 2, 4].map((i) => Number.parseInt(full.slice(i, i + 2), 16)) as RGB;
}

function luminance(rgb: RGB): number {
  const [r, g, b] = rgb.map((v) => (v / 255 <= 0.04045 ? v / 255 / 12.92 : ((v / 255 + 0.055) / 1.055) ** 2.4)) as RGB;
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

export function contrast(a: string, b: string): number {
  const [x, y] = [parseHex(a), parseHex(b)];
  if (!x || !y) return 1;
  const [hi, lo] = [luminance(x), luminance(y)].sort((p, q) => q - p) as [number, number];
  return (hi + 0.05) / (lo + 0.05);
}

/** The accent itself when it can be read, otherwise mixed with black or white just until it can. */
export function accentText(accent: string, mode: keyof typeof SURFACE): string | null {
  const from = parseHex(accent);
  if (!from) return null;
  const end = mode === "light" ? 0 : 255;
  let text = accent;
  for (let step = 0; step <= 100; step++) {
    const mixed = from.map((v) => Math.round(v + ((end - v) * step) / 100));
    text = step === 0 ? accent : `#${mixed.map((v) => v.toString(16).padStart(2, "0")).join("")}`;
    if (contrast(text, SURFACE[mode]) >= 4.5) break;
  }
  return text;
}
