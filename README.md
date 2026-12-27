<p align="center">
  <img src="artifacts/pane-icon.png" alt="Pane app icon" width="120">
</p>

<h1 align="center">Pane</h1>

<p align="center">
  A sheet of glass over whatever you're doing, that you can write on.
</p>

<p align="center">
  <b>A floating Markdown notes panel for macOS that never switches you out of your app.</b><br>
  Native Swift, plain <code>.md</code> files. No Electron, no AI, no account.<br>
  Works like Raycast Notes, without Raycast.
</p>

<p align="center">
  English · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/ColeMei/pane?style=flat-square" alt="License"></a>
  <img src="https://img.shields.io/badge/built_with-Swift-orange?logo=swift&style=flat-square" alt="Built with Swift">
  <img src="https://img.shields.io/badge/platform-macOS_14+-lightgrey?style=flat-square" alt="Platform: macOS 14+">
  <a href="https://github.com/ColeMei/pane/releases"><img src="https://img.shields.io/github/v/release/ColeMei/pane?style=flat-square" alt="Latest release"></a>
</p>

<p align="center">
  <img src="artifacts/pane-hero.png" alt="The Pane panel floating above a code editor, showing a markdown note rendered live" width="760">
</p>

Press <kbd>⌃⌥Space</kbd> and a note floats over the app you're in, with the caret right where you
left it. Your active app never loses focus behind the panel — press the hotkey again and you're
straight back where you were typing. Markdown renders as you type, <kbd>⌘P</kbd> switches notes,
and every note is an ordinary `.md` file in a folder you own.

<p align="center">
  <a href="https://github.com/ColeMei/pane/releases/latest"><b>Download for macOS</b></a>
  · <a href="#install">Install via Homebrew</a>
  · <a href="#key-shortcuts">Key shortcuts</a>
</p>

## What it does

<p align="center">
  <img src="artifacts/pane-switcher.png" alt="The note switcher, showing notes grouped into recency bands" width="46%">
  <img src="artifacts/pane-actions.png" alt="The action panel, listing actions with their keyboard shortcuts" width="46%">
</p>

- **Pick up where you left off.** Summon the panel over any app (including fullscreen apps and
  across Spaces) with a global hotkey. The underlying app stays active, and dismissing puts your
  caret right back in it. Pane remembers your last note and each note's caret position.
- **Typora-style live preview built for writing feel.** Headings, lists, quotes and code blocks
  never show raw syntax; inline styles (`**bold**`, links, `->` arrows) reveal only under the
  caret. Paste a URL over selected text to turn it into a link, use <kbd>⇧⌥⌘V</kbd> for plain
  paste, and enjoy proper CJK word counting and search.
- **Stay in one panel.** <kbd>⌘P</kbd> switches notes with recency bands, fuzzy title matching and
  full-text search — press <kbd>⏎</kbd> on a miss to create a note with that title. <kbd>⌘K</kbd>
  opens find, HTML export, reveal in Finder, file renaming, screen-capture privacy and recently
  deleted notes.
- **Fits your workspace.** Optional auto-sizing (<kbd>⇧⌘/</kbd>) grows height with the note until
  you resize manually. Lives in the menu bar, supports light/dark mode and custom CSS themes, and
  can launch at login.
- **Safe with external edits and deletions.** Edits made in other apps reload automatically; if a
  file changes underneath an unsaved edit, Pane saves your version to a sibling conflict file
  instead of overwriting. Deleted notes stay recoverable for 7, 30 or 90 days outside your vault so
  they never sync back.

## Install

```bash
brew install --cask ColeMei/pane/pane
```

Or download the `.dmg` from the [latest release](https://github.com/ColeMei/pane/releases/latest)
and drag `Pane.app` into `Applications`.

> [!IMPORTANT]
> **First launch (unsigned build):** Pane is not notarized with an Apple Developer ID, so macOS
> Gatekeeper may report it as "damaged" after a fresh install. Clear the quarantine flag once:
>
> ```bash
> xattr -dr com.apple.quarantine /Applications/Pane.app
> ```

After first launch, Pane updates itself in place: choose **Update to …** from the menu bar item or
**Settings → About**.

## Coming from Raycast Notes

Pane matches familiar Raycast Notes habits and shortcuts as a standalone native app — no Raycast
required.

|                    | Raycast Notes                | Pane                                                                             |
| ------------------ | ---------------------------- | -------------------------------------------------------------------------------- |
| **Where they live** | Raycast's own storage        | Plain `.md` files in any folder you pick                                         |
| **Sync**           | Cloud Sync, on Pro           | Sync your folder with iCloud Drive, Syncthing, or git                            |
| **Cost**           | Free tier + Pro subscription | Free, MIT open source, no account                                                |
| **App & runtime**  | Part of Raycast              | Standalone native Swift + AppKit app; no Raycast, no Electron, no AI             |
| **Permissions**    | Raycast permissions          | Zero privacy permissions (hotkey needs no Accessibility access)                  |

**Deliberate limits:** Pane has no cloud service, no iPhone/iPad app, and no images in notes.
Folder sync carries your notes between Macs; local settings and window state stay on each Mac.

Raycast plan details: [pricing](https://www.raycast.com/pricing) and
[Raycast Notes](https://www.raycast.com/core-features/notes), checked November 28, 2026.
*Not affiliated with or endorsed by Raycast Technologies.*

## Key shortcuts

| Action | Shortcut |
| --- | --- |
| Summon / dismiss pane | <kbd>⌃⌥Space</kbd> |
| Browse & search notes | <kbd>⌘P</kbd> |
| Action panel | <kbd>⌘K</kbd> |
| New note | <kbd>⌘N</kbd> |
| Find / Find & replace | <kbd>⌘F</kbd> / <kbd>⌥⌘F</kbd> |
| Toggle formatting bar | <kbd>⌥⌘,</kbd> |
| Export note as HTML | <kbd>⇧⌘E</kbd> |
| Paste as plain text | <kbd>⇧⌥⌘V</kbd> |
| Settings | <kbd>⌘,</kbd> |

Panel and navigation shortcuts can be rebound in **Settings → Shortcuts** (and any built-in
shortcut can be overridden in `settings.json`).

## Your notes

Notes are plain Markdown files in a folder you choose (`~/Documents/Pane` by default), with no
added frontmatter and no database. A note's title is its first line. Open or edit them in Obsidian,
VS Code, or any text editor — Pane picks up external changes automatically.

Caret positions, pins, and window geometry live in `~/Library/Application Support/Pane/`, outside
your vault and never synced.

<details>
<summary>File naming and sync details</summary>

While a new note is open, its filename follows its first line, e.g.
`2026-08-11-1453-first-few-words.md`. Once you leave the note, automatic renaming stops and the
timestamp stays fixed — avoiding churn for sync tools. Use **Rename File…** in <kbd>⌘K</kbd>
whenever you want to rename it yourself.

To sync notes between Macs, pick **iCloud Drive** under **Settings → Storage** (recommended), or
choose a folder managed by Syncthing or git. Pane reads and writes the files; your sync tool
carries them between Macs. Pane normalizes trailing newlines when saving.

</details>

## Settings & Themes

<p align="center">
  <img src="artifacts/pane-settings.png" alt="The Appearance tab of the Settings window" width="46%">
  <img src="artifacts/pane-dark.png" alt="The same note in dark mode" width="46%">
</p>

Press <kbd>⌘,</kbd> from any pane to configure the global hotkey, notes folder and iCloud sync,
switcher sort order, accent colour, text size, translucency, and shortcuts. Everything lives in
plain JSON (`settings.json`) and reloads live when edited by hand, over SSH, or from dotfiles.

A **theme is just a CSS file**. Drop one in `~/Library/Application Support/Pane/Themes` and select
it under Appearance:

```css
:root {
  --font-ui: "iA Writer Quattro", Georgia, serif;     /* text, in notes and menus */
  --font-serif: "iA Writer Quattro", Georgia, serif;  /* headings and quotes */
  --font-mono: "JetBrains Mono", monospace;           /* code */
  --line-height: 1.6;
}
```

Any other CSS rules in the file apply over Pane's own, and the pane updates as you save. Accent colour
and text size are set in Settings. Themes live outside your notes folder, so they never sync with it.

## Privacy

Pane requests **no privacy permissions at all** — the global hotkey needs no Accessibility access.
No telemetry, no account, no server, and no AI. The only network call it ever makes is asking
GitHub whether a newer release exists (when you click **Check for Updates** in Settings → About,
and at most once a day on summon). Nothing about you or your machine is sent, and you can switch
the daily check off under **Settings → General**.

Pane downloads and installs an update only when you choose **Update to …**, and only if it carries
the project's update signature — anything else is refused.

## Build from source

A SwiftPM package plus a web bundle. No Xcode project, on purpose — everything builds with the
Command Line Tools alone.

```bash
Scripts/test-all.sh            # every test suite, against one bundle build
Scripts/build-app.sh --debug   # assemble build/Pane.app
```

Swift + AppKit owns the panel, hotkey and file I/O; the editor is CodeMirror 6 in a `WKWebView`.
No Node runtime, no Rust core, no Electron. The buffer *is* the Markdown source — live preview
changes presentation without converting notes to a rich-text model.

See [CONTRIBUTING.md](CONTRIBUTING.md) for architecture notes and what Pane deliberately won't do.

## License

MIT

## Acknowledgement

Special thanks to [linux.do](https://linux.do)
