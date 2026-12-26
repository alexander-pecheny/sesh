# Sesh

A terminal for iOS and the Mac that reaches remote machines over SSH or mosh. On the
phone nothing runs locally; on the Mac a Tab may also run on the Mac itself.

## Language

**Host**:
A saved way to reach one remote machine: address, user, transport, key, flags. On the
phone Hosts live in Settings, where any of them also opens a plain shell outside every
Task; the Mac names a Host by its ssh alias instead.
_Avoid_: server, connection, profile

**Key**:
An SSH private key the app holds, imported by the user. A Host names the Key it uses.
_Avoid_: identity, credential

**Transport**:
How a Host's Terminals reach it: SSH or mosh. A Host has one Transport; its Link is always SSH.
_Avoid_: protocol, mode

**Link**:
The one SSH connection a device keeps to a Host, dialed the same way on the Mac and the phone.
Every command, stream, Upload and Terminal for that Host runs on it.
_Avoid_: connection, channel

**Extra flags**:
Free-text options the user appends to a Host's ssh or mosh command line. Parsed
against a documented subset; anything else is rejected before connecting.
_Avoid_: custom command, arguments

**Remote command**:
An optional command a Host runs instead of the login shell, such as attaching to tmux.
_Avoid_: startup command, initial command

**Agent forwarding**:
A per-Host option under which the app answers the remote side's agent requests with its
own Keys. There is no separate agent. Applies to the SSH Transport only, since mosh's
SSH session ends once the server starts.

**Session**:
One live terminal on a Host's Link, shown in one Tab. Ends when the remote shell exits, the
Link drops or the user closes it.
_Avoid_: terminal, connection

**Tab**:
One thing open at a time in Sesh. Inside a Task a Tab is the Journal, a Document, a
Terminal, an Agent session or, on the Mac, Files, and every Tab but the Journal can move to another Task. A
Terminal is a shell in a sesh-mux pane of the Task's Workspace: it outlives the app, and
closing its Tab ends it. An Agent session Tab shows the Conversation or the Agent's own
terminal. The phone has the same Tabs; its Terminal, like the Mac's, is a Session that attaches
the sesh-mux pane. A Task's open Tabs are kept in its Vault, so every device
shows the same ones, though each shows its own in front and a subagent's stays where it opened.
_Avoid_: pane, page

**UI mode**, **Projects**:
Retired. The phone once opened a Host in a Terminal or a Projects Tab; its main screen
is now the Tasks, as on the Mac.

**Simple mode**:
A phone setting that replaces the Tasks with one list of the Claude sessions this phone
started on a Host. Each runs in its own sesh-mux Workspace in a folder picked on the Host,
always with remote control, and opens in the Claude app; Sesh shows no Conversation for it.
_Avoid_: lite mode, easy mode

**Agent**:
The coding agent behind an Agent session: Claude, Codex, pi, or one an agent file on the Host
adds. Other coding agents running on the Host are not Agents, and Sesh does not show them.
_Avoid_: model, tool, kind

**Agent file**:
A TOML file that describes one Agent: how to start and resume it, where it keeps its
Transcripts and what its screen shows. Claude's, Codex's and pi's ship in `mux/agents`; others
go in `~/.config/sesh/agents` on the Host (ADR 0025).

**Plugin**:
A program an Agent file names to read that Agent's Transcripts and menus where the file alone
cannot. One copy runs per Host.
_Avoid_: extension, adapter

**Agent session**:
One conversation with one Agent, running on the Host in one folder, optionally on its own
branch. It outlives every Session and Tab. When the Agent
clears or resumes, it moves to another Transcript but stays the same Agent session.
Always "Agent session" in full; a bare Session is the SSH or mosh connection.
Every Agent session belongs to one Task once adopted, and keeps belonging after
its Tab closes and its Agent exits. It can move to another Task but never back to Unfiled.
_Avoid_: Claude session, thread, agent pane

**Ended**, **Resume**:
An Agent session is ended once its Agent has stopped, whether the user ended it or the Agent
exited. Closing its Tab never ends it. An ended session keeps its Conversation, read from the
Vault's copy, and Resume starts the Agent again on the same conversation.
Resume may also start the Agent on another machine, which gets a copy of the Transcript
in the same folder or the same place under its home, or Fork it under a new session id.
_Avoid_: closed, killed, dead

**New Tab**, **Unsent**:
A new Tab opens at once as a message box, with its kind, Agent, machine and folder
chosen under it. Behind it an unsent Agent session warms up, and starts again whenever a
choice changes. The first message makes it an ordinary Agent session in the same Tab. Closing
the Tab, choosing another kind, or quitting first takes the unsent session back, with the
Worktree, branch and Workspaces its start made. A quit keeps the Tab itself, its choices and
what was written in it, and warms a new unsent session when the app opens again. No list
shows an unsent session.
_Avoid_: draft session, pending session

**Life**:
Whether an Agent session's Agent runs, as Sesh shows it: unknown while its machine does not
answer, starting, resuming, running or ended. The follower on its machine decides running and
ended; a device adds only what it set going itself. A machine that does not answer ends nothing.

**Workspace**:
sesh-mux's group of Agent sessions, usually one per folder or branch copy. Each Task is one
Workspace named after its title.
_Avoid_: project, group

**Transcript**:
The record an Agent writes of one conversation, held on the Host. An Agent session has
one current Transcript; a Conversation shows only that one, marking each switch. The Vault
of the Agent session's Task keeps its own copy of every Transcript, so the Conversation can
be read when its Host is off and survives the Agent deleting old Transcripts.
_Avoid_: log, history

**Session log**:
The ordered record of everything a Conversation shows for one Agent session, kept on the
machine the Agent runs on and written there once, from its Transcript and its screen. Every
device shows the same Session log; the Vault keeps a copy for search and offline reading.
_Avoid_: event stream, feed

**Conversation**:
The screen that shows one Agent session as chat and takes the user's messages. It is one
face of an Agent session Tab; the other face is the Agent's own terminal, switched by one
shortcut on the Mac and one button on the phone.
_Avoid_: chat view, thread

**Session restore**:
Bringing a mosh Session back after iOS has terminated the app, from state the client
saved on the way to the background. Planned, not in the first build. Never applies to
SSH.
_Avoid_: reconnect (that is a new Session in the same Tab)

**Upload**:
One image or video sent from the phone's library to the Host. It keeps a name carrying the
moment it was sent, and its remote path is inserted into the terminal or the Draft being
written, so the remote program is told where to find it. An image Upload is downscaled
unless the user turns that off, so it need not match the photo in the library; a video
always does. Uploads outlive the Session and the app never deletes them.
_Avoid_: attachment, transfer, image

## Tasks

**Task**:
One piece of the user's work, with its Journal and its Tabs, known by a title in plain
words, such as "Fix the flaky login test". Tasks sit in folders and subfolders, in the
order the user puts them. The Tabs of one Task may run on different Hosts, and some only on the Mac.
Every Task belongs to one Vault. A Task usually has a main Worktree, where its new Tabs
start; a Task without one starts them in the home folder.
_Avoid_: project, ticket, note

**Scratchpad**:
A Task every Vault has from the start, for quick one-off work, shown above its folders and
Tasks. It is never renamed, moved or closed. A new Agent session there starts at once, with
no questions, in a fresh folder under ~/.sesh/scratch on the Vault's Host, taking remote control from the
Vault's settings; a new Terminal starts in the home folder.
_Avoid_: inbox, sandbox, quick task

**Worktree**:
A git worktree a Task works in, on a Vault Host or on the Mac, usually on its own
branch. A Task has one main Worktree, where its new Tabs start by default, and may have
more, each made for an Agent session that works in parallel on its own branch. The main
one's branch and folder are suggested from the Task's title; no Worktree is ever renamed.
The main one's sesh-mux Workspace carries the title itself, and a session's own Worktree
opens its Tab in that Workspace too.
_Avoid_: branch copy, checkout, project

**Close**:
To finish a Task: its Transcripts are copied into the Vault one last time, its Agents are
stopped, every one of its Worktrees is removed with its branch kept, and the Task is
archived. Its Journal, Documents and Conversations stay readable and searchable, and it can
be reopened. Uncommitted work in a Worktree is given up only when the user says so.
_Avoid_: delete, archive, done

**Vault**:
A store of Tasks, folders and notes, kept on one Host, with a copy on each Mac and phone
that opens it. The user keeps separate Vaults for separate lives, such as work and hobby.
A Vault lists the Hosts its Agent sessions run on, starting with its own; a Host is in at
most one Vault. The Mac is in none, and serves every Vault. The phone opens a Vault by its
name and the Host from its own list that answers to the Mac's ssh alias for it; the phone
cannot reach the Mac, so the Mac's own Terminals and files stay off its strip.
_Avoid_: workspace, library, database

**Move**:
To give a Vault another Host, from the Mac. The Vault's database and Transcript copies go along,
and so do its open Tasks' Worktrees, with their uncommitted work. Their Agent sessions come back
ended on the new Host, ready to resume. The old Host keeps its files, marked as moved, so
every device that still reaches it follows the Vault to the new one.
_Avoid_: migrate, transfer

**Unfiled**:
The Agent sessions on a Vault's Hosts that no Task has adopted yet, usually because they
were started outside Sesh. The Mac's own unadopted sessions form one more Unfiled list,
shared by every Vault.

**Found**:
A Transcript on the Mac or a Vault's Host that search turned up outside every Vault, whether
its Agent still runs or not. It opens read-only in the Task on screen, or the Scratchpad, and
becomes an Agent session of that Task once it is resumed or forked.
_Avoid_: thread, orphan

**Adopt**:
To make an Unfiled Agent session part of a Task. A session started from a Task is adopted
from birth.
_Avoid_: import, attach, link

**Journal**:
A Task's working log and its first Tab, which never closes or moves. It is a list of
Entries, newest first. The user writes, edits and deletes
every entry; Sesh never adds one on its own.
_Avoid_: log, timeline, history

**Entry**:
One item in a Journal: Markdown text stamped with a moment.
_Avoid_: note, post, record

**Document**:
A file shown in a Tab of a Task, for reading and editing. It lives either in the Vault, as
Markdown, or on a Host, as a file an Agent wrote.
Clicking a path in a Conversation opens it as a Document in the same Task; on the Mac a
folder opens in the Task's Files Tab instead. Markdown and
HTML switch between reading and editing; any other text file opens in a code editor, and
every other file is shown read-only, on the Mac in whatever form it can preview. A Task
keeps every Document it has opened, so a closed one can be reopened.
_Avoid_: note, page, file

**Files**:
A Tab on the Mac with two Sides, for moving, copying and looking at files across Machines,
as in Total Commander. Like any Tab it belongs to a Task and is kept in its Vault, but the
phone never shows it.
_Avoid_: file manager, commander, explorer

**Side**:
One half of a Files Tab: one folder on one Machine, listed, with the file picked in it.
Each Side picks its own Machine and keeps it while that Machine is away. One Side has the
focus at a time.
_Avoid_: pane, panel

**Folder tab**:
One of the folders a Side keeps open, of which it shows one. Each has its own Machine,
selection and order, and the Vault keeps them with the Files Tab.
_Avoid_: tab (on its own); a Tab is the Task's

**Machine**:
Somewhere Sesh reaches files: the Mac, a Host, or an iPhone or iPad the Mac can see, plugged
in or on its Wi-Fi. Only the Mac and Hosts run shells and Agents; an iPhone or iPad only
holds files, and of those a Side reaches two folders: Media, where the camera's originals can
be read but not changed, and Apps, one folder for each app that shares its files. The phone
Sesh runs on is not a Machine to itself.
_Avoid_: place, location, device (a device is a Mac or phone running Sesh)

**Preview**:
The one Document Tab a Files Tab opens files in, showing whichever file was opened last
from either Side. It becomes an ordinary Document, kept by its Task, once the user edits or
keeps it; until then the Task does not remember it and the phone does not show it.
_Avoid_: quick view, peek

**Transfer**:
One copy or move of files between Machines, run in the background on the Mac. A download to
the Mac's Downloads folder is a Transfer too. Every Transfer sits on one list, kept until
the user clears it or quits, and a file whose name is taken at its target gets a number
added instead of replacing the one there. Quitting stops a running Transfer.
_Avoid_: job, operation, download (on its own); an Upload is the phone's own

**Conflict copy**:
The losing text kept when two devices edited the same Entry or Document. It sits beside the
winner until the user deletes it.

**Bookmark**:
A quick way to add an Entry that quotes one item of a Conversation, or a passage of it,
and links to it. The Entry is ordinary afterwards, and the same link works in any Entry or
Document. Following it opens that Agent session at that item, switching to its Task if it
belongs to another. A bookmarked item shows a red bookmark in its Conversation; removing it
deletes each Bookmark Entry the user has not edited since.

## Touch

**Touch mode**:
One of three ways the terminal treats fingers: Type, Click or Select. Chosen with a
selector in the Keys row; the app remembers the last one.

**Type mode**:
The default Touch mode. A tap is a mouse click for the remote program and the on-screen
keyboard is up; a drag scrolls; nothing selects text.
_Avoid_: keyboard mode

**Click mode**:
Like Type mode but the on-screen keyboard stays down, for working a TUI by touch.
_Avoid_: tap mode, navigation mode

**Select mode**:
The Touch mode in which a drag selects text to copy, a tap clears the selection, the
keyboard stays down, and the remote program sees no mouse events at all.
_Avoid_: copy mode, selection mode

**Keys row**:
The strip above the keyboard holding modifiers, arrows, symbols, paste, the Editor button
and the Touch mode selector. It stays on screen in every Touch mode.
_Avoid_: toolbar, accessory bar, mini keys

**Modifier**:
A keys-row key that changes the next key or tap: ctrl, alt, shift, cmd and right-click.
One tap arms it for the next input; two taps lock it until tapped again.
_Avoid_: sticky key

**Editor**:
A plain, proportional-font place to compose long input and send it to the active Tab.
It holds a list of Drafts.
_Avoid_: composer, scratchpad, notes

**Draft**:
One saved text in the Editor. Sending a Draft to a Tab leaves it in place.
_Avoid_: note, snippet, prompt
