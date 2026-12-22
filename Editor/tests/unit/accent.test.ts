/* An accent as text (253): `mode accent` in, whether it can be read out. */
import { accentText, contrast, SURFACE } from "../../src/accent";
import type { Case } from "./harness";

export function press(doc: string): string {
  const [mode, accent] = doc.split(" ") as ["light" | "dark", string];
  const text = accentText(accent, mode);
  if (text === null) return "not a colour";
  return `${contrast(text, SURFACE[mode]) >= 4.5 ? "readable" : `${text} is not`}${text === accent ? ", unchanged" : ""}`;
}

const accents = ["#c98a1f", "#5b67d8", "#2f9e8f", "#6e7480", "#ff0000"];
export const cases: Case[] = [
  ...(["light", "dark"] as const).flatMap((mode) =>
    accents.map((accent) => ({ name: `${accent} on a ${mode} pane`, doc: `${mode} ${accent}`, want: "readable" }))),
  { name: "yellow is readable on a dark pane as it is", doc: "dark #ffff00", want: "readable, unchanged" },
  { name: "…and is darkened on a light one", doc: "light #ffff00", want: "readable" },
  { name: "black is left alone on a light pane", doc: "light #000000", want: "readable, unchanged" },
  { name: "…and lightened on a dark one", doc: "dark #000000", want: "readable" },
  { name: "a short hex works", doc: "dark #fff", want: "readable, unchanged" },
  { name: "anything else is refused", doc: "light tomato", want: "not a colour" },
];
