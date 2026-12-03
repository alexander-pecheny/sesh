---
status: accepted
---

# The code editor colours with tree-sitter, and chat keeps highlight.js

Files opens whatever lies on a Machine, logs of tens of megabytes included. The code editor
coloured text with Highlightr, which runs highlight.js over the whole text on the main thread
after every change, so a large file froze the app.

The code editor now colours with tree-sitter through ChimeHQ's Neon. The file is parsed on a
background thread and parsed again only where it changed, and only the lines on screen are
coloured. Sesh compiles in the grammars of a chosen set of languages, listed in
`Grammars/grammars.tsv`. A file in any other language keeps highlight.js if it is under
512 KB, and opens uncoloured if it is longer.

Neon's own `TextViewHighlighter` colours the whole text after every parse, which held up a
20 MB file for minutes, so Sesh assembles Neon's parts itself and colours only what is on
screen. Neon is pinned to a commit of its main branch, because no release builds with a
SwiftTreeSitter release.

Code blocks in a Conversation keep Highlightr. They are short and never edited, and
highlight.js knows far more languages than Sesh carries grammars for.

We weighed colouring a window around the visible lines with highlight.js. It needs no new
dependency, but text inside a comment or string opened far above the window comes out wrongly
coloured.
