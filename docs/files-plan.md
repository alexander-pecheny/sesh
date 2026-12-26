# Files: a two-sided file manager on the Mac

Files is a Tab kind inside a Task, on the Mac only, with two Sides. Each Side shows one folder
on one Machine: the Mac, a Host, or an iPhone or iPad the Mac can see. The terms are in
`CONTEXT.md`; the iPhone protocols are ADR 0026 and the editor's colouring ADR 0027.

## Decisions

- Return opens a file in the Preview, one Document Tab that Files reuses. The Task keeps it
  only once the user edits it or presses ⌘Return.
- Marta's keys, with Total Commander's F-keys as aliases: Tab switches Side, Return opens, ⌫
  goes up, F5 copies, F6 moves, ⇧F6 or ⌘R renames, F7 or ⌘⇧N makes a folder, F8 or ⌘⌫
  deletes, Space opens Quick Look, Insert marks, Shift-↑ and Shift-↓ select, ⌘P picks the Machine, ⌘L edits the path, ⌘= sends the other
  Side to this folder, ⌘⇧. shows hidden files, and typing jumps to a name.
- On the Mac a folder path opens in the Task's Files Tab, making one if it has none. The phone
  keeps its folder Document.
- Copy, move, rename, new folder, new file and delete work on every Machine. Delete moves to
  the Trash on the Mac and asks first elsewhere. A copy between two Hosts passes through the
  Mac.
- Rows drag like Finder's, to Finder, another app, the other Side or a folder's row, and files
  drop in from either. A drop moves on the same Machine, and on the Mac on the same disk, and
  copies otherwise; Option copies and Command moves, and the pointer shows which. A folder or
  Folder tab the drag rests on opens. Another Machine's file is fetched as it drops.
- A Side has Folder tabs: while its list has the focus ⌘T opens one, ⌘W closes it, ⌃Tab
  and ⌃⇧Tab switch, and ⌘ with a double click opens a folder in a new one. With one left, ⌘W
  closes the Files Tab.
- Going up a folder picks the one just left and centres it. A Folder tab keeps its scroll place.
- Every copy, move and download is a Transfer on one list, opened from a ring in the toolbar.
  A taken name at the target gets " 2" added.
- Files Sesh cannot edit preview through Quick Look. A remote file is fetched into a cache
  first; above 100 MB the Preview asks before fetching, and a file Quick Look cannot show
  gets a hex view of its first 64 KB.
- The code editor colours with tree-sitter through Neon, knows a language from a file's name
  or shebang, goes to a line, lets the user pick the language, and shows a file over 20 MB
  read-only, cut at 20 MB.
- An iPhone shows Media, with `DCIM` read-only, and Apps, one folder per app that shares
  files. A Side remembers its device by UDID and asks the user to tap Trust when the phone
  wants it.

## Steps

Each step merges into `main` once it builds.

1. Files with Mac and Host Sides: a file interface per kind of Machine, the two Sides, the
   keys, the Preview, and folder paths opening in Files.
2. Transfers: the operations, marking, and `Downloads` becoming the Transfer list.
3. Quick Look previews, with the cache, the 100 MB question and the hex view.
4. The editor: Neon and 17 grammars (Swift, Rust, Python, TypeScript, TSX, JavaScript, Go, C,
   C++, Bash, TOML, YAML, JSON, Markdown, HTML, CSS, Dockerfile), detection by name and
   shebang, Go to line, the language menu and the 20 MB limit. SQL was dropped because its
   grammar ships no generated parser.
5. iPhone and iPad: usbmux, lockdown, AFC and house_arrest in Swift, proved first by a
   command-line spike against a real phone.
