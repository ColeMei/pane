/*
 * What is typed plain and drawn set: quotes, ` -- `, `...` and the `x` of `3x` (279).
 *
 * `Typeset.swift` answers the same for an exported page, and the two share a corpus. The rules look past markup, so
 * `**"Hi"**` opens and closes like `"Hi"`.
 */

export interface Glyph { at: number; length: number; glyph: string }

const MARKUP = /[*_~=]/;
const OPENER = /[\s([{“‘—–\-/（「『【《]/u;
const CJK = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\u3000-\u303f\uff00-\uffef]/u;
const LETTER = /\p{L}/u;
const DIGIT = /\d/;
const CLOSER = /[\s\p{P}]/u;

/** The glyphs of one line. `skip` says which characters are code, an address or a tag. */
export function typeset(line: string, skip: (at: number) => boolean = () => false): Glyph[] {
  const found: Glyph[] = [];
  const beside = (at: number, step: 1 | -1) => {
    let k = at + step;
    while (k >= 0 && k < line.length && MARKUP.test(line[k]!)) k += step;
    return line[k] ?? "";
  };
  const open = { '"': false, "'": false };

  for (let at = 0; at < line.length; at++) {
    const c = line[at]!;
    if (line[at - 1] === "\\" || !`"'-.x`.includes(c) || skip(at)) continue;

    if (c === '"' || c === "'") {
      const before = beside(at, -1);
      const after = beside(at, 1);
      const starts = before === "" || OPENER.test(before);
      const ends = after === "" || CLOSER.test(after);
      let opens: boolean;
      if (c === "'" && LETTER.test(before) && !CJK.test(before)) opens = false; // don't, dogs'
      else if (DIGIT.test(before) && !open[c]) {
        if (c === '"' || !LETTER.test(after)) continue; // 6" and 5'10" are measures; 1990's is not
        opens = false;
      } else if (c === "'" && starts && DIGIT.test(after)) opens = false; // '90s
      else if (starts && !ends) opens = true;
      else if (ends && !starts) opens = false;
      else opens = !open[c];
      if (opens || CLOSER.test(after) || after === "" || CJK.test(before) || CJK.test(after)) open[c] = opens;
      found.push({ at, length: 1, glyph: c === '"' ? (opens ? "“" : "”") : opens ? "‘" : "’" });
    } else if (c === "-") {
      if (line.slice(at - 1, at + 3) === " -- " && at > 0) found.push({ at, length: 2, glyph: "—" });
    } else if (c === ".") {
      if (line[at - 1] !== "." && line.startsWith("...", at) && line[at + 3] !== ".") found.push({ at, length: 3, glyph: "…" });
    } else if (/(?:^|[^\p{L}\d_])[1-9]\d*$/u.test(line.slice(0, at)) && /^(?:$|[\s\d]|\p{Script=Han})/u.test(line.slice(at + 1))) {
      found.push({ at, length: 1, glyph: "×" });
    }
  }
  return found;
}
