/*
 * How the parser reads links, and how long it takes over a note that is nothing but brackets (265).
 * `press` answers with each link's words and address, or with whether it was quick: next to the parser it
 * extends, on the same machine, since GitHub's Mac can be half the speed of this one.
 */

import { markdownLanguage } from "@codemirror/lang-markdown";
import { paneDialect } from "../../src/dialect";
import type { Case } from "./harness";

const parser = markdownLanguage.parser.configure(paneDialect);
const LONG: Record<string, string> = {
  "100 KB of []": "[]".repeat(50000),
  "100 KB of tasks": "[ ] todo\n".repeat(11000),
  "100 KB of [[4]](u)": "[[4]](u) ".repeat(11000),
  "50 KB of [ and then [a]": "[".repeat(10000) + "[a] ".repeat(10000),
};

export const cases: Case[] = [
  ...Object.keys(LONG).map((doc) => ({ name: `(265) ${doc} is read at once`, doc, want: "quick" })),
  { name: "(265) brackets in a link's words", doc: "a [[4]](u) b", want: "[[4]](u) u" },
  { name: "(265) an address in a link's words is not its target", doc: "[www.a.com [1]](u)", want: "[www.a.com [1]](u) u" },
];

/** The faster of two reads, in ms, so one pause on a busy machine is not the answer. */
const time = (read: typeof parser, text: string): number =>
  Math.min(...[0, 1].map(() => { const started = performance.now(); read.parse(text); return performance.now() - started; }));

export function press(doc: string): string {
  const text = LONG[doc] ?? doc;
  if (LONG[doc]) {
    const [stock, pane] = [time(markdownLanguage.parser, text), time(parser, text)];
    return pane < stock * 2 + 100 ? "quick" : `${Math.round(pane)} ms, against ${Math.round(stock)}`;
  }
  const tree = parser.parse(text);
  const found: string[] = [];
  tree.iterate({ enter: (node) => { if (node.name === "Link" || node.name === "URL") found.push(text.slice(node.from, node.to)); } });
  return found.join(" ");
}
