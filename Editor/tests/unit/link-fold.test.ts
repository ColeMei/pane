/* What a bare link shows of itself (278). */

import { foldOf } from "../../src/link-fold";
import type { Case } from "./harness";

export function press(doc: string): string {
  let out = "";
  let at = 0;
  for (const fold of foldOf(doc)) {
    out += doc.slice(at, fold.from) + (fold.dots ? "…" : "");
    at = fold.to;
  }
  return out + doc.slice(at);
}

export const cases: Case[] = [
  { name: "a site", doc: "https://x.com", want: "x.com" },
  { name: "a site and a slash", doc: "https://x.com/", want: "x.com" },
  { name: "one part", doc: "http://www.x.com/a", want: "x.com/a" },
  { name: "many parts", doc: "https://x.com/a/b/c", want: "x.com/…/c" },
  { name: "a slash at the end", doc: "https://x.com/a/b/", want: "x.com/…/b" },
  { name: "a query and a place", doc: "https://x.com/a/b?q=/z#top", want: "x.com/…/b" },
  { name: "a query alone", doc: "https://x.com?q=1", want: "x.com" },
  { name: "a port", doc: "http://localhost:3000/a/b", want: "localhost:3000/…/b" },
  { name: "a name before the site stays", doc: "https://bank.com@evil.com/a/b", want: "bank.com@evil.com/…/b" },
  { name: "Chinese in it", doc: "https://zh.x.org/wiki/京都", want: "zh.x.org/…/京都" },
  { name: "no scheme", doc: "www.x.com/a/b", want: "x.com/…/b" },
  { name: "capitals", doc: "HTTPS://X.com/a/b", want: "X.com/…/b" },
  { name: "an address", doc: "a@b.com", want: "a@b.com" },
  { name: "mail", doc: "mailto:a@b.com", want: "mailto:a@b.com" },
];
