/*
 * The space above a block (251). `|` stands on the line being asked about; the answer is the gap
 * above it, or what a blank line stands for.
 */

import { EditorState } from "@codemirror/state";
import { markdown, markdownLanguage } from "@codemirror/lang-markdown";
import { paneDialect } from "../../src/dialect";
import { blankGap, gapAbove, isBlank } from "../../src/rhythm";
import type { Case } from "./harness";

export function press(doc: string): string {
  const at = doc.indexOf("|");
  const state = EditorState.create({
    doc: doc.slice(0, at) + doc.slice(at + 1),
    extensions: [markdown({ base: markdownLanguage, extensions: [paneDialect] })],
  });
  const line = state.doc.lineAt(at);
  return isBlank(state, line.number) ? `blank ${blankGap(state, line.number)}` : gapAbove(state, line.number);
}

export const cases: Case[] = [
  { name: "(275) text under an h2", doc: "## h\n|p", want: "item" },
  { name: "(275) text under an h1", doc: "# h\n|p", want: "block" },
  { name: "(275) a blank line under an h3", doc: "### h\n|\np", want: "blank item" },
  { name: "(275) a blank line under an h1", doc: "# h\n|\np", want: "blank block" },
  { name: "(275) a blank line between two headings", doc: "## h\n|\n### i", want: "blank block" },
  { name: "(275) a blank line in a quote", doc: "> a\n|>\n> b", want: "blank block" },
  { name: "(275) one with a space", doc: "> a\n|> \n> b", want: "blank block" },
  { name: "(275) one under a list in a quote", doc: "> - a\n|>\n> b", want: "blank after" },
  { name: "(275) an empty quote is not one", doc: "p\n\n|> \n\np", want: "block" },
  { name: "the next item", doc: "- a\n|- b", want: "item" },
  { name: "an item of another kind of list", doc: "- a\n|1. b", want: "item" },
  { name: "a nested item", doc: "- a\n|  - b", want: "item" },
  { name: "back out of a nested item", doc: "- a\n  - b\n|- c", want: "item" },
  { name: "an item under a wrapped item's own second line", doc: "- a\n  more\n|- b", want: "item" },
  { name: "the next item inside a quote", doc: "> - a\n|> - b", want: "item" },
  { name: "a list under a paragraph", doc: "p\n|- a", want: "block" },
  { name: "a fence under a paragraph", doc: "p\n|```\nx\n```", want: "block" },
  { name: "a fence under a list", doc: "- a\n|```\nx\n```", want: "after" },
  { name: "a quote under a list", doc: "- a\n|> q", want: "after" },
  { name: "a heading under a list", doc: "- a\n|## h", want: "after" },
  { name: "text under a code block", doc: "```\nx\n```\n|p", want: "after" },
  { name: "a list under a quote", doc: "> q\n|- a", want: "after" },
  { name: "a blank line under a list", doc: "- a\n|\np", want: "blank after" },
  { name: "a blank line under a quote", doc: "> q\n|\np", want: "blank after" },
  { name: "a blank line under a code block", doc: "```\nx\n```\n|\np", want: "blank after" },
  { name: "the second blank line under a list", doc: "- a\n\n|\np", want: "blank block" },
  { name: "a blank line under a list with nothing below", doc: "- a\n|\n", want: "blank after" },
  { name: "a blank line between a list and a heading", doc: "- a\n|\n## h", want: "blank block" },
  { name: "a blank line between a list and a rule", doc: "- a\n|\n---", want: "blank block" },
  { name: "a blank line between two paragraphs", doc: "p\n|\nq", want: "blank block" },
  { name: "a blank line between items", doc: "- a\n|\n- b", want: "blank after" },
];
