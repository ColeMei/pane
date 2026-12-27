/*
 * How the parser reads links, and how long it takes over a note that is nothing but brackets (265).
 * `press` answers with each link's words and address, or with whether it was quick.
 */

import { markdownLanguage } from "@codemirror/lang-markdown";
import { paneDialect } from "../../src/dialect";
import type { Case } from "./harness";

const parser = markdownLanguage.parser.configure(paneDialect);
const LONG: Record<string, string> = {
  "100 KB of []": "[]".repeat(50000),
  "100 KB of tasks": "[ ] todo\n".repeat(11000),
  "100 KB of [[4]](u)": "[[4]](u) ".repeat(11000),
};

export const cases: Case[] = [
  ...Object.keys(LONG).map((doc) => ({ name: `(265) ${doc} is read at once`, doc, want: "quick" })),
  { name: "(265) brackets in a link's words", doc: "a [[4]](u) b", want: "[[4]](u) u" },
  { name: "(265) an address in a link's words is not its target", doc: "[www.a.com [1]](u)", want: "[www.a.com [1]](u) u" },
];

export function press(doc: string): string {
  const started = performance.now();
  const text = LONG[doc] ?? doc;
  const tree = parser.parse(text);
  if (LONG[doc]) {
    const ms = performance.now() - started;
    return ms < 1500 ? "quick" : `${Math.round(ms)} ms`;
  }
  const found: string[] = [];
  tree.iterate({ enter: (node) => { if (node.name === "Link" || node.name === "URL") found.push(text.slice(node.from, node.to)); } });
  return found.join(" ");
}
