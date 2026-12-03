---
status: accepted
---

# The code editor colours with tree-sitter, and chat keeps highlight.js

Files opens whatever lies on a Machine, logs of tens of megabytes included. The code editor
coloured text with Highlightr, which runs highlight.js over the whole text on the main thread
after every change, so a large file froze the app.

The code editor now colours with tree-sitter through ChimeHQ's Neon. The file is parsed on a
background thread and parsed again only where it changed, and only the lines on screen are
coloured. Sesh compiles in the grammars of a chosen set of languages; a file in any other
language opens uncoloured.

Code blocks in a Conversation keep Highlightr. They are short and never edited, and
highlight.js knows far more languages than Sesh carries grammars for.

We weighed colouring a window around the visible lines with highlight.js. It needs no new
dependency, but text inside a comment or string opened far above the window comes out wrongly
coloured.
