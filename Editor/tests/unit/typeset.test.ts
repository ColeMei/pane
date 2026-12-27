/* What is typed plain and drawn set (279). The same corpus is in `TypesetTests.swift`. */

import { typeset } from "../../src/typeset";
import type { Case } from "./harness";

export function press(line: string): string {
  let out = "";
  let at = 0;
  for (const set of typeset(line)) {
    out += line.slice(at, set.at) + set.glyph;
    at = set.at + set.length;
  }
  return out + line.slice(at);
}

export const cases: Case[] = [
  { name: "the picture", doc: `"It's done" -- she said, and left... The new box is 3x wider`, want: "“It’s done” — she said, and left… The new box is 3× wider" },
  { name: "single quotes", doc: `he said 'yes' and 'no'`, want: "he said ‘yes’ and ‘no’" },
  { name: "a quote in a quote", doc: `"he said 'yes'"`, want: "“he said ‘yes’”" },
  { name: "round markup", doc: `**"Hi"** and *'so'*`, want: "**“Hi”** and *‘so’*" },
  { name: "markup inside", doc: `"**Hi**" she said`, want: "“**Hi**” she said" },
  { name: "in brackets", doc: `("a") ["b"]`, want: "(“a”) [“b”]" },
  { name: "at a line's start", doc: `- "a"`, want: "- “a”" },
  { name: "round Chinese", doc: `他说"你好"的时候,"再见"。`, want: `他说“你好”的时候,“再见”。` },
  { name: "single round Chinese", doc: `他说'你好'的`, want: "他说‘你好’的" },
  { name: "one left open", doc: `"so it goes`, want: "“so it goes" },
  { name: "one closed from the line above", doc: `it goes" she said`, want: "it goes” she said" },
  { name: "possessives", doc: `the dogs' bowl, James's, y'all'd've`, want: "the dogs’ bowl, James’s, y’all’d’ve" },
  { name: "years", doc: `the '90s, the 1990's`, want: "the ’90s, the 1990’s" },
  { name: "measures", doc: `a 6" pipe, 5'10" tall`, want: `a 6" pipe, 5'10" tall` },
  { name: "a number closing a quote", doc: `"room 6" is free`, want: "“room 6” is free" },
  { name: "an escaped one", doc: `\\"a\\"`, want: `\\"a\\"` },
  { name: "dashes that are not one", doc: `a--b --flag --- x -- y`, want: "a--b --flag --- x — y" },
  { name: "a dash at the start", doc: `-- y`, want: "-- y" },
  { name: "dots that are not three", doc: `a.. b.... c... d`, want: "a.. b.... c… d" },
  { name: "times", doc: `3x 10x 2.5x 1920x1080 3x`, want: "3× 10× 2.5× 1920×1080 3×" },
  { name: "an x that is not times", doc: `0x1F v3x 3xl x3 3x+1 ab3x_`, want: "0x1F v3x 3xl x3 3x+1 ab3x_" },
];
