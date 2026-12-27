lvi(1)

; EDITING TRAP: never let a wrapped continuation line start with `-` -- scdoc
; parses it as a list entry and the build breaks ("Expected space before start
; of list entry"). Rewrap so `--` sits mid-line or at a line's end. Check your
; work with `scdoc < lvi.1.scd > /dev/null`.

# NAME

lvi - a minimal, POSIX-vi-style modal editor with a control socket

# SYNOPSIS

*lvi* [*-R*] [*-q* _errorfile_] [_file_...]++
*lvi* *-w* _wid_ [*-d*] *--* _command_...++
*lvi* *-l*

# DESCRIPTION

*lvi* is a small modal text editor in the spirit of "UNIX as IDE": rather than
growing features inward, it stays lean and leans on the command-line tools you
already have. Its one deliberate deviation from POSIX vi is a per-view *control
socket*, so any program -- a shell script, a Makefile, a linter -- can drive a
running editor and read back its state.

It runs on LuaJIT alone: no compiler, no build step, and no C dependency to
install, on Linux, macOS, BSD, and WSL.

Invoked with file arguments (or none), *lvi* starts the interactive editor; the
first file becomes the current buffer. A _file_ of *-* reads that buffer from
standard input (*printf 'x\\n' | lvi -*); *lvi* still opens on the terminal for
editing. That buffer is unnamed, so *:w* needs a target. Invoked with *-w* it is
instead a client that sends ex commands to an already-running view (see *THE
CONTROL SOCKET*).

# OPTIONS

*-w*, *--wid* _wid_
	Client mode: send the ex commands given after *--* to the view whose id is
	_wid_. The special id *auto* selects the sole running view. Payloads print
	to standard output, errors to standard error.

*-d*, *--detach*
	Client mode: send without waiting for replies (fire-and-forget). Use this
	when a command driven from inside the same editor would otherwise deadlock
	the single-threaded loop. Without it, a client run by a shell-out of the
	view it targets fails after two seconds, rather than wait forever on a
	view that is waiting on it (see *LVI_BUSY*).

*-l*, *--list*
	List running views as _wid_<TAB>_socket-path_<TAB>_file_, one per line, and
	exit. _file_ is what that view is editing (empty for a pathless buffer),
	read from a sidecar the editor maintains -- no per-view round-trip that a
	hung view could stall.

*-q*, *--quickfix* _errorfile_
	Editor mode: export _errorfile_ as *LVI_QUICKFIX* and fire the *ready* event
	at startup (see *on*). *lvi* itself does nothing more with it -- the core has
	no list machinery. An rc hook turns it into a loaded quickfix list; the one
	in *contrib/lvirc.sample.vim* runs *lvi-list load "$LVI_QUICKFIX" quickfix* when
	*LVI_QUICKFIX* is set (see *contrib/lvi-list*). _errorfile_ is not opened as a
	buffer.

*-R*, *--readonly*
	Editor mode: open the _file_ arguments read-only. A *:w* to a file's own path
	then fails unless forced with *:w!*; writing elsewhere is allowed. It is
	per-buffer and clearable in-session with *:set noreadonly*. (POSIX vi's *-R*.)

# NORMAL MODE

Commands are literal characters. Most accept a leading count, e.g. *3dw*.

POSIX vi specifies no arrow keys, and lvi decodes none. An arrow key arrives as
*Esc* plus a few bytes, and telling that apart from a typed *Esc* takes a timeout
on every *Esc* press. Without arrows there is nothing to wait for, so *Esc* acts
at once.

## Motions

*h* *j* *k* *l*
	Left, down, up, right (character- and line-wise). *j* and *k* aim at the
	column you last chose, not the one the cursor sits in, so short lines and
	empty lines on the way past don't shorten it. The column is measured in
	display columns, so tabs don't drag the cursor sideways.

*0* *^* *$*
	First column, first non-blank, end of line. After *$* it's the end of the
	line that sticks: *j* and *k* follow each line's last character until some
	other motion picks a real column.

*w* *b* *e*
	Next word, previous word, end of word (cross line boundaries). As an
	operator target, *cw*/*cW* stop at the end of the word and keep the
	trailing blanks (so *cw* over a rebase todo's *pick* leaves the space),
	while *dw*/*yw* take them.

*f*_x_ *t*_x_ *F*_x_ *T*_x_ *;* *,*
	Find _x_ forward/backward on the line; *;* and *,* repeat it.

*G* *gg*
	Last line, first line (or line _count_ with a count).

*gj* *gk*
	Down/up one screen row (within a wrapped line), holding the screen column
	the same way *j* and *k* hold theirs.

*+* *-* *\_* *<CR>*
	To the first non-blank of another line. *+* and *<CR>* go _count_ lines
	down, *-* goes _count_ up, and *\_* goes _count_-1 down (so *\_* is the
	current line, *2\_* the next). Linewise, so they double as operator targets
	(*d+*).

*N|*
	Go to display column _N_.

*`*_m_ *'*_m_
	Jump to mark _m_ (exact position / first non-blank of its line). The mark
	*`.* is set automatically to the position of your last change, so *`.*
	returns to where you were typing. The marks *`* and *'* (as in *``* and
	*''*) are the previous-context mark, set automatically to where the last
	jump left from -- so *``* returns there, and a second *``* toggles back.
	(*contrib/lvi-pos* adds a cross-session *`"* -- where you last were when the
	file was closed.)

*Ctrl-O* *Ctrl-I*
	Go to an older / newer position in the jumplist -- a per-buffer rolling
	record of where each _jump-class_ motion left from. A jump is any motion
	that can move far: *G* and *gg*, *%*, the mark jumps (*`* *'*),
	paragraph/section (*{* *}* *[[* *]]*), sentence (*(* *)*), and the screen
	positions (*H* *M* *L*). Plain moves (*h j k l*, *w*, *f*) are not jumps,
	and neither are the display-row steps *gj*/*gk*. *Ctrl-I* is *Tab*.
	*:jumps* shows it.

*g;* *g,*
	Go to an older / newer position in the changelist -- a per-buffer rolling
	record of where your keyboard edits landed (one stop per line, newest
	last). *g;* from the resting position lands on your most recent change;
	*g,* walks back toward newer ones. A count repeats (*3g;*). This is the
	list behind the *`.* mark, which is just its head; *:changes* lists it.

## Operators and edits

*d* *c* *y*
	Delete, change, yank over a motion (e.g. *dw*, *c$*, *y`a*). Doubled
	(*dd* *cc* *yy*) they act on whole lines. Over the paragraph and section
	motions (*{* *}* *[[* *]]*) an operator stays charwise, so *d}* deletes to
	the boundary rather than promoting to whole lines the way POSIX vi can.

_operator_*i*_object_, _operator_*a*_object_
	Text objects: in place of a motion an operator may take an _object_ around
	the cursor, with *i* for the inner object and *a* for the "a"/around form
	(delimiters, or a trailing blank, included). Objects are *w* *W*
	(word/WORD), *p* (paragraph, linewise), the bracket pairs *(* *)* *b* and
	*{* *}* *B* and *[* *]* and *<* *>*, and the quoted strings *"* *'* *`*
	(single-line). So *diw* deletes a word, *ci(* changes inside the
	parentheses, *ya"* yanks a string with its quotes, and *dap* deletes a
	paragraph. Unlike a motion, an object does not depend on where within it the
	cursor sits. This is a vi extension; with no visual mode an object is
	meaningful only after an operator.

*>* *<*
	Shift lines right/left by one *shiftwidth* (see *set*). Always linewise,
	even over a charwise motion; doubled (*>>* *<<*) they shift the current
	line.

*gu* *gU* *g~*
	Lowercase, uppercase, toggle case over a motion or text object (*guiw*,
	*gU$*, *g~ip*); doubled (*guu* *gUU* *g~~*) they act on the current line.

*!*
	Filter the lines a motion spans through a shell command: *!*_motion_ opens
	the *:* prompt seeded with the address range and a *!*, so you type the
	command and press Enter (*!ip sort*, *!G column -t*); *!!* filters the
	current line. It rides ex's *:*_range_*!*_cmd_ delegation. This is the
	normal-mode face of "UNIX as IDE": any range, any tool. It composes with
	text objects, so *!ap awk '{print NR". "$0}'* numbers a list -- the job you
	might reach for a visual block to do.

*gq*
	Reflow the lines a motion or text object spans by filtering them through
	the *fmtprg* option (default *fmt*(1), seeded from *$LVI_FMT*; see *set*).
	*gqq* reflows the current line. Just *!* with a fixed command, so *gqip*
	is *!ip fmt*.

*g@*
	Hand the span of a motion or text object to the external *operatorfunc*
	command (see *set*), spawned in the background as *:bg* does. Where *!* and
	*gq* filter the lines through a command and splice its output back, *g@*
	exports the span through the environment and lets the tool edit over the
	socket, so it can reach part of a line. *g@@* acts on the current line
	(*3g@@* on three). Nothing happens until *operatorfunc* is set; then it is
	the seam an external operator plugs into. This is the motion-driven sibling
	of *:*_range_*bg*: *contrib* ships *lvi-surround* and *lvi-comment* on it,
	and *lvi-stagediff* arms it for motion-scoped staging.

*x* *r*_x_ *p* *P*
	Delete character, replace character with _x_, put after/before.

*i* *a* *A* *I* *o* *O*
	Enter insert mode: before/after cursor, end/first-non-blank of line, open
	line below/above.

*m*_m_
	Set mark _m_ at the cursor. Lowercase marks are per-buffer; *:marks* lists
	them. Uppercase marks _A_-_Z_ are the seam for global, cross-file marks: with
	*contrib/lvi-gmark* wired up (*on markset* / *on markjump*) they remember a
	file as well as a position, so *`*_A_ jumps to that file from anywhere; with
	no such hook they fall back to ordinary buffer-local marks.

*u* *Ctrl-R*
	Undo, redo (multi-level).

*U*
	Restore the current line to its state when the cursor moved onto it (POSIX
	vi), so a run of edits on one line reverts in one stroke and a second *U*
	toggles. Distinct from *u*: line-scoped and self-inverse, not the change log.

*.*
	Repeat the last change.

*&*
	Repeat the last *:s* substitute on the current line. Substitution runs
	through the system *ex* (see *EX COMMANDS*); *&* reapplies the most recent
	one here, so it lands where the cursor is rather than on the original range.

*q*_r_ *@*_r_ *@@*
	Record keystrokes into register _r_ until *q*; replay register _r_; replay
	the last replayed register.

## Registers

Registers *a*-*z* and the unnamed register (") hold deletes and yanks. A macro is
just register text, so a yanked register can be replayed with *@*.

A delete or change with no named register also feeds the automatic delete
registers, as in vi: a whole-line or multi-line delete shifts the numbered stack
*"1* to *"9* down one and lands in *"1* (so *"1* is the most recent, *"2* the one
before it); a delete of less than a line goes to the small-delete register *"-*.
Naming a register (*"a*) leaves both untouched, and yanks never touch them.
Naming it with the *uppercase* letter appends instead of replacing (POSIX vi), so
*"Ayy* tacks the yank onto whatever *"a* holds and *qA* appends to a recorded
macro; reading (*"Ap*) is the same as the lowercase register.
*"\_* is the black-hole: text deleted or yanked into it goes nowhere -- no named
register, no unnamed mirror, no numbered stack, no clipboard backend (the ex
spelling is *d \_*, see below).

A register may instead be backed by shell commands with *register* (below): a
yank or delete into it pipes the text out and a put reads fresh in. Backing *+*
with the system clipboard tools is the idiom, so *"+y* copies and *"+p* pastes.
Backing the unnamed register (") instead fires its *write* on every yank and
delete, since ") mirrors them all, giving an external history or clipboard tool
one capture point to hang off without remapping keys. In an rc file name it *""*
(doubled): a lone *"* there begins a comment, so *register "" write* _cmd_ backs
it without being truncated. *contrib/lvi-yankring* is built on exactly this.

*registers* (*reg*) lists every register and its contents (map it for a quick
glance, e.g. *map \\r :registers<CR>*).

## Scrolling

*Ctrl-F* *Ctrl-B*
	Forward/backward one page.

*Ctrl-D* *Ctrl-U*
	Down/up half a page (a count sets the scroll size).

*Ctrl-E* *Ctrl-Y*
	Scroll one line down/up, keeping the cursor in view.

*z*_CR_ *z.* *z-*
	Reposition the window so the current line (or line _count_) sits at the top,
	center, or bottom, moving the cursor to that line's first non-blank.

*zt* *zz* *zb*
	Like *z*_CR_ / *z.* / *z-*, but leave the cursor in its current column.

## Folding

A fold collapses a range of lines to a single summary row (*+-- N lines: ...*);
the lines are only hidden, never altered, so *:w* and every ex command still see
the whole buffer. Folds are per-view and transient (they are not saved). *j*/*k*
and the scroll commands treat a closed fold as one row, so navigation skips its
interior; the cursor never rests on a hidden line (a motion or *`*_mark_ that
lands inside a closed fold snaps to its head). The summary row is themed by the
*Folded* highlight group when set (*:hi Folded fg=cyan italic*), otherwise it
draws as plain text.

Folding changes what you can see, not where an edit lands: every command puts
text exactly where it would with folding off, so *o* on a closed fold opens a
line inside it and *dd* deletes only the head line. Entering insert or replace
mode opens every fold covering the cursor line (the same reveal as *zO*) so
that an edit in progress is visible; the fold stays open afterwards, like any
*zo*. Motions work from the view instead, so *dj* on a closed fold deletes the
fold and the line after it: the two rows you could see.

Nothing folds automatically: lvi ships the fold *mechanism* only. A tool
computes *where* the folds go and pushes *:foldset* over the socket, exactly as
external search feeds *:hl* -- see *contrib/lvi-fold* (by marker or by indent).
A re-push keeps the open/closed state of every range it re-lists, so a
recomputing tool never re-closes the folds you opened. The ranges themselves
belong to the tool, though: a fold you deleted (*zd*, *zE*) comes back closed
on its next push. To keep folds out of the way under a re-pushing hook, open
them all (*zR*) or stop honoring them (*zi*); both survive any push.

*zf*_motion_
	Create a closed fold over the lines the _motion_ spans (e.g. *zf3j*, *zfG*,
	*zf}*). Also available as *:fold* (see *EX COMMANDS*).

*zo* *zc* *za*
	Open, close, or toggle the innermost fold at the cursor. *zO* opens every
	fold covering the cursor at once (all nesting levels), so a line buried in
	nested folds is revealed in one keystroke.

*zd*
	Delete (remove) the fold at the cursor, leaving its lines unfolded.

*zR* *zM* *zE*
	Open all folds, close all folds, or eliminate every fold in the view.

*zi*
	Toggle whether folds are honored at all (the *foldenable* option). While
	off, every line shows and the cursor moves freely, but the folds are kept
	untouched -- so a tool that re-pushes them (an *on bufenter* fold hook) has
	no visible effect until you turn folding back on. Also settable as
	*:set foldenable* / *nofoldenable*.

*zj* *zk*
	Move to the start of the next fold, or the end of the previous fold.

## Other

*:*
	Begin an ex command (see *EX COMMANDS*). At the prompt, *Ctrl-P* and *Ctrl-N*
	step back and forward through command history, and *Ctrl-F* opens the command
	window (*:cmdwin*), carrying any half-typed line in. The prompt itself stays
	deliberately minimal (type, Backspace, *Ctrl-W* to erase a word, and *Ctrl-U*
	to erase the line); reach for the command window when a command grows long
	enough to want real editing.
	A *.* that repeats a command whose line came from history replays the line
	itself, so it runs the same text even after the history has moved on.

*Q*
	Unbound. POSIX vi's *Q* leaves visual mode for ex's line-oriented command
	mode, and lvi has no ex mode to leave for: the ex layer here is one
	dispatcher shared by the *:* prompt, the socket, and the rc file (see *EX
	COMMANDS*), not a second interactive editor carrying its own screen and line
	editing. What *Q* is reached for, a run of ex commands, is *:cmdwin*, where
	the commands are buffer text you edit and run with the whole editor; one
	command with the system ex's exact semantics is *:sysex*; and ex itself is
	one *:sh* away (*ex* _file_, then *exit*).

	Open mode -- ex's *open*, POSIX's one-line visual editor for terminals that
	cannot address the screen -- is absent for that reason and one more: lvi
	draws a full screen and needs a terminal that can. *:visual* and *:open* are
	not lvi commands, so both fall through to the system ex, which edits a temp
	copy in its own process and cannot reach lvi's terminal. Typing either
	changes nothing.

*Ctrl-^*
	Switch to the alternate buffer -- the one edited before the current (same as
	*:b #*).

*ZZ* *ZQ*
	Write (if modified) and quit; quit without writing. Same as *:x* and *:q!*.

*Ctrl-Z*
	Suspend the editor to the shell (resume with fg).

# INSERT MODE

Typed characters are inserted; *Esc* returns to normal mode. Line editing:

*Ctrl-H*, Backspace
	Erase the character before the cursor.

*Ctrl-W*
	Erase the word before the cursor.

*Ctrl-U*
	Erase from the cursor to the start of the line.

*Ctrl-V*, *Ctrl-Q*
	Insert the next character literally, stripping whatever meaning it has
	here: a tab under *expandtab*, an *Esc*, any byte you need. A quoted
	_Enter_ still breaks the line, since POSIX exempts it and an lvi line never
	holds a newline. It works at the *:* prompt too, which is how a control
	character reaches a delegated *:s* replacement, and there nothing is
	exempt: a quoted _Enter_ or *Ctrl-J* goes into the command line as a
	carriage return (shown *^M*) or a newline (*^J*). lvi passes it to the
	system *ex* untouched, so you spell a line break the way your *ex* reads
	one. The traditional ex (nvi, the heirloom ex-vi) takes the classic
	*:%s/x/\\*^V^M*/g*, as well as POSIX's backslash and newline
	(*:%s/x/\\*^V^J*/g*). Vim's *ex* reads neither as a line break, so there
	use its *\\r* (*:%s/x/\\r/g*). lvi checks before it sends: the first time
	a command carries a quoted *^M* or backslash-*^J* it tries that spelling on
	a scratch line, and if no line break comes back the command is refused with
	a message and the buffer is untouched. *sysex* skips the check.
	POSIX asks for a *^* on
	screen while it waits for the character; lvi shows nothing, because the
	renderer has no way to draw a glyph that isn't in the buffer.

	Control bytes display in caret notation, two columns wide (*^[* for
	_Esc_, *^M* for a carriage return, *^?* for _Del_), so a file full of
	escape sequences can't take the terminal over. They draw in the
	*SpecialKey* group, which unlike other groups is styled by default
	(cyan), so a control byte never reads as a typed *^* and letter; *:hi
	SpecialKey* restyles it and *:hi SpecialKey NONE* makes it plain. A byte that is
	not part of a valid UTF-8 character draws as *�*, one stand-in per byte, so
	damage shows on screen instead of reading as a blank; the bytes are left
	alone in the buffer, so *x* deletes them one at a time. This keeps the
	screen safe, and is not *:set list*: for tab and line-end notation (*^I*,
	*$*, *M-*) use *contrib/lvi-invis*.

*Ctrl-T*, *Ctrl-D*
	Indent / un-indent the current line by one *shiftwidth*, from anywhere in
	the line. These are *>>* and *<<* on the line you are typing, and lay the
	same blanks: spaces under *expandtab*, tabs otherwise.

	Two deviations. POSIX scopes *Ctrl-D* to indentation the editor inserted,
	acting only while the cursor sits right after it, and adds the prefixed
	forms *0 Ctrl-D* and *^ Ctrl-D*. lvi takes vim's reading instead. The POSIX
	rule leaves the indent adjustable only before you type anything on the line,
	and autoindent's guess is usually worth correcting later than that; the
	prefixed forms are gone with it. lvi also skips POSIX's rewrite of leading
	indentation to the fewest possible blanks on *Esc*, which would undo
	*expandtab*.

*NUL* (*Ctrl-@*)
	As the first character of an insert, re-enter the text of the previous
	insert literally and return to normal mode.

*Ctrl-A*, *Ctrl-E*
	Move to the start / end of the line (a readline convenience; not POSIX vi).

*Ctrl-N*, *Ctrl-P*
	Complete the word before the cursor. Both run the command registered with
	*on complete* (nothing happens if none is), handing it the token and every
	open buffer's text and splicing its choice in; *contrib/lvi-complete* is the
	shipped completer (a fuzzy pick of the buffers' words, plus file paths).
	*Ctrl-N*/*Ctrl-P* pass a forward/backward hint the completer may use, and
	leave the SOURCE to the completer, which classifies the token itself.

*Ctrl-X*_c_
	Complete as above, but force the source the char _c_ names instead of
	letting the completer classify. *Ctrl-X*_c_ and *Ctrl-X Ctrl-*_c_ are the
	same key; *<ESC>* backs out. lvi does not interpret _c_ -- it is handed to
	the completer in *LVI_COMPL_KIND*, so which letters mean anything is the
	completer's business, and a new source needs no change to lvi.
	*contrib/lvi-complete* answers to *f* (file paths) and *w* (buffer words):
	*Ctrl-X f* completes a bare _READ_ to _README.md_, where an unprefixed
	*Ctrl-P* would read it as a word and search the buffers instead.

	The completer runs as one process per keypress and keeps nothing between
	them, so unlike vim there is no completion mode to cycle inside: each
	press stands alone, and a forced source carries no direction.

# EX COMMANDS

Typed at the *:* prompt and sent over the socket alike -- the same dispatcher
serves both. At the interactive *:* prompt, *Ctrl-P*/*Ctrl-N* step through
command history and *Ctrl-F* opens the command window; see the *:* command under
*NORMAL MODE*. A leading address or _a_,_b_ range may precede a command. An
address is a line number, *.* (current), *$* (last), or *'*_x_ (mark _x_), with
optional *+*_n_ / *-*_n_ offsets (a bare *+*/*-* is one line); *%* is shorthand
for *1,$*. Two addresses join with *,* or *;* (*;* reads the second relative to
the first). A bare address moves the cursor there. Addresses lvi cannot resolve
itself, notably */re/* search addresses, go to the system *ex* along with the
command.

Any command lvi does not implement itself is delegated to the system *ex*(1)
(override with *$LVI_EX*) -- that is where *s*, *g*, *m*, *t*, *j* and the rest of
the address grammar come from. The command names documented in this section are the
ones lvi OWNS: for these, lvi's semantics apply, shadowing ex's command of the
same name (lvi's *d* is not ex's *d*). A future lvi release may claim further
names; a script that must have the system ex's reading of a line regardless
should pin it with *sysex*.

In any command that names a _file_ (*e*, *w*, *wq*, *x*, *r*), an argument
containing one of *~ { [ \* ? $ " ' ` \\* is expanded by the shell, as POSIX ex
specifies: lvi hands it to the shell to expand and reprint, so tilde,
variables, and globs mean exactly what *sh*(1) says. The cursor context is in
that shell's environment, so *:w $LVI_FILE.bak* and *:w ${LVI_FILE%.md}.html*
work -- lvi's substitute for ex's *%* and *#* (see *ENVIRONMENT*). The
expansion must yield exactly one name; the reprint is one word per line
(*printf '%s\\n'* rather than the spec's *echo*, whose XSI backslash handling
would mangle names), so quoting protects whitespace -- *:w "foo bar.txt"*
works. And it is the shell: *:w $(cmd)* executes _cmd_ -- the same power *!*
already grants. A script splicing a picked or stored name into a command line
skips all of this with the literal spelling *-- *_name_: the rest of the
argument is taken verbatim, no expansion (*:e -- foo $bar.txt* opens exactly
that file). Without it the script must backslash-escape every metacharacter,
spaces and tabs included.

\[_range_]*w*[*!*] [[*>>*]_file_ | *!*_cmd_], \[_range_]*wq*[*!*], \[_range_]*x*[*!*]
	Write (to _file_ or the current path); write and quit; write and quit but
	only if the buffer is modified (so *x* leaves an unchanged file's timestamp
	untouched). *ZZ* is *x*. If the file on disk changed since lvi last read or
	wrote it (another writer), the write is refused; *w!* overrides. Every write
	that _replaces_ a file first puts the full new text in a sibling _file.lvi~_
	safety copy, removed when the write completes -- a surviving _.lvi~_ means
	the write was cut short and holds the intended contents. An append has
	nothing to lose, so it skips the copy.

	*>>* appends to _file_ rather than replacing it, and *!*_cmd_ pipes the lines
	to _cmd_'s standard input rather than to a file. _range_ defaults to the whole
	buffer. A blank separates the two bangs: *w!*_file_ is a forced write,
	*w !*_cmd_ is a pipe. On a terminal _cmd_ owns the screen while it runs, so it
	can prompt. That is how you write a file you forgot to open as root:

		:w !sudo tee -- "$LVI_FILE" > /dev/null

	Then *e!* to re-read it, since a pipe does not tell lvi what it wrote.

	Only writing the whole buffer to a file saves the buffer *as* that file: it
	takes the name and clears the modified flag. A partial range, an append, and
	a pipe write bytes elsewhere, so they leave the buffer's name and modified
	flag untouched.

	*wq* and *x* take the range too, but refuse a partial one unless forced
	(*1,2wq!*): the lines outside it are not written, and quitting would discard
	them. They also reject *>>* and *!*_cmd_, which are write-only forms -- an
	append leaves the buffer modified, so *wq >>* would quit and discard your
	changes.

	One deviation: *w* _file_ renames the buffer to _file_ (vim's *saveas*), where
	POSIX leaves the current pathname alone; use *f* _file_ to rename without
	writing. Either way the rename fires *bufenter*, so anything keyed to the
	file name recomputes.

*wa*[*!*], *xa*[*!*]
	Write every modified buffer to its own path (*wa*, alias *wall*), or write
	them all and then quit (*xa*, aliases *xall* *wqa* *wqall*). Changed-only,
	like *x*: a clean buffer's file is left untouched. A modified buffer with no
	name, or a file changed on disk since last read (see *w!*), is an error and
	no quit happens; *!* forces past changed-on-disk files.

*wbuf*
	Snapshot the live buffer (unsaved edits and all) to *$LVI_BUFFER*, a per-view
	scratch file in the child environment. Leaves the buffer's own file and
	modified state untouched -- it just hands the current text to a child. The
	companion to *silent !* for a tool that needs both the terminal and the live
	buffer; see *Shelling out* below and *contrib/lvi-tags*.

*q*, *q!*, *qa*[*!*]
	Quit (current view / all views); *!* discards unsaved changes.

*cq* [_N_]
	Quit unconditionally (discarding changes) and exit with a non-zero status
	(_N_, default 1). Lets a script driving lvi as its editor -- *git commit*,
	and the like -- signal "abort": a non-zero editor cancels the operation.

*e*[*!*] [_file_|*#*]
	Edit _file_, reload the current one (no argument), or switch to the alternate
	buffer (*#*).

*bn*, *bp*, *b* {_N_|_name_|*#*}, *ls*, *bd*[*!*]
	Next/previous buffer, switch to buffer _N_, by name, or the alternate (*#*),
	list buffers, delete the current buffer. *bn* and *bp* step cyclically and skip
	scratch buffers (see *set scratch*), so the walk covers the files you are
	editing and an ephemeral view like the command window or a man page never
	interrupts it. Reach one of those with *b* _N_ or *b#*. Stepping out of a
	scratch buffer still works, and a list of nothing but scratch buffers steps
	plainly rather than wedging.

	*ls* is machine-readable: one buffer per line as _index_<TAB>_flags_<TAB>_path_.
	_flags_ holds one fixed slot per attribute, blank where the attribute is off:
	*%* current, *+* modified, *s* scratch, *=* readonly. The *s* slot is how you
	tell which buffers the walk above skips. Slots are positional, so read one by
	index or match it with a glob; a later release may append a slot, but will not
	move one. The same field reaches a hook as *$LVI_FLAGS*, and the whole listing
	reaches a child as *$LVI_BUFS* (see *ENVIRONMENT*), which is how
	*contrib/lvi-buf* puts the buffer list in a fuzzy picker.

*n* [_file_...], *N*, *rew*, *last*, *args*
	The ex file-walk commands, which in lvi are the buffer walk above: *n* (also
	*next*) and *N* (*prev*, *previous*) are *bn* and *bp*, *rew* (*rewind*,
	*first*) and *last* go to the first and last file, and *args* (*ar*) is *ls*.
	lvi keeps one list where vim keeps two. The files named on the command line
	*are* the buffer list, in order, and *e* appends to it, so ex's argument list
	and vim's buffer list are the same object here. There is no second list for
	*args* to show. Vim needs the split because its buffer list fills up with views
	you never asked for; lvi has the walk skip scratch buffers instead. Two
	deviations from POSIX: the walk is cyclic, where ex stops with an error at the
	end of the list, and it skips those scratch views. *args*, being *ls*, still
	lists them, flagged *s*.

	*n* _file_... opens the named files as buffers and goes to the first. That is
	POSIX's "replace the argument list, edit the first file" minus the discard:
	with no separate list to replace, discarding would mean closing resident
	buffers and throwing away modified text. The names expand as in *e*, so *n*
	\*.c opens every match.

*cmdwin*
	Open the command window: a scratch buffer holding recent command history, one
	command per line, with the cursor on a blank last line. Edit any line with the
	full editor (motions, operators, undo, your own *:s*), then run the line under
	the cursor with a bare *:w*; *:bd* cancels without running anything. Only that
	bare *:w* is special (the buffer is otherwise ordinary), so *:w* _file_ still
	writes the list to disk. Also reachable with *Ctrl-F* at the *:* prompt.
	A buffer line cannot hold a newline, so a command holding one (see
	*Ctrl-V*) shows it in the window as a NUL (*^@*), and running the line turns
	each NUL back into a newline. *Ctrl-V* *Ctrl-@* types one. So a command
	cannot carry a real NUL through the window; it runs with a newline in its
	place. Type that one at the *:* prompt.

*d* [_buffer_], *p*
	Delete or print the addressed lines. *d* saves the deleted lines to a
	register, like the *d* operator: the unnamed register (") always, plus
	_buffer_ when a single-letter name follows. The buffer *\_* is the
	black-hole: the delete touches no register at all, so a tool pushing
	deletes over the socket does not rotate the delete history or feed a
	command-backed clipboard. (A mark or search address makes the line fall
	through to the system ex, whose registers lvi cannot see.)

*r* {_file_|*!*_cmd_}
	Read a file, or the output of a shell _cmd_, after the addressed line.

\[_range_]*!*_cmd_
	Filter the range through shell _cmd_, replacing it with the output.

*!*_cmd_
	Run a shell _cmd_ with the terminal (interactive programs work). The
	cursor's context is in the environment (*LVI_FILE*/*LINE*/*COL*/*CWORD*; see
	*ENVIRONMENT*), so e.g. *!grep -n "$LVI_CWORD" "$LVI_FILE"*.

*sh*
	Run an interactive shell (*$SHELL*, else *sh*; alias *shell*); exit it to
	return to the editor. Because the view's id is in the environment, this
	doubles as the path-completion escape hatch: build a path with your shell's
	own completion and history, queue a write for the editor you came from --
	*lvi -w "$LVI_WID" -d -- "w $PWD/notes.txt"* -- and *exit*; it executes
	the moment you return. The *-d* (detach) matters: like every terminal
	shell-out, *sh* freezes the event loop while it runs, so a synchronous
	*lvi -w* would sit waiting on an editor that answers only after you exit.
	_contrib/lvi-shell.sh_ wraps that pattern in ready-made functions
	(*lvi-saveas*, *lvi-mv*, *lvi-rm*, and friends; *lvi-help* lists them), tags
	the shell prompt -- *(lvi foo.txt)* -- and says on the way in that the editor
	is parked, so it is never forgotten.

\[_range_]*bg* _cmd_
	Run a shell _cmd_ detached, output discarded, WITHOUT handing over the
	terminal -- so, unlike *!*/*silent !*, no alt-screen flash. For
	non-interactive tools driven by a map that may fire repeatedly (e.g.
	*map n :bg lvi-list next<CR>*); a _cmd_ needing the tty must use *!*. A
	leading address range is resolved and exported as *LVI_LINE1*/*LVI_LINE2*
	(the non-mutating counterpart to the *!* filter), so a tool can act on a
	typed line span; without a range both are empty.

*prompt* _prompt_ _cmd_
	Read a line from the keyboard, showing _prompt_ before it, then run _cmd_
	with the typed line in *$LVI_INPUT*. It is how a map asks the user for
	something: the editor does the prompting, so its own line editor applies
	(*Esc* or *Ctrl-C* cancels, Backspace erases a whole multibyte character,
	*Ctrl-V* quotes the next key), and the prompt draws on the status line. A
	tool prompting for itself would need the terminal handed over first.
	Cancelling runs nothing and is not an error.

	*Ctrl-P* and *Ctrl-N* step through earlier lines typed at the same _prompt_
	string. Each string keeps its own history, apart from the ex command
	history, so */* recalls patterns and *?* recalls its own. A prompting
	*motion* on the same key shares that history.

	The typed line reaches _cmd_ only through the environment, never spliced
	into the command line. Quote the expansion and a pattern holding spaces,
	quotes or *$(...)* arrives as itself.

	```
	map / :prompt / bg lvi-search -- "$LVI_INPUT"<CR>
	```

	That leaves the tool with nothing interactive to do, so it can run under
	*bg*, with no terminal handover at all. _prompt_ is usually one character
	but may be any run of non-blanks (*match/*). Keyboard only: a
	*prompt* arriving over the socket or from the rc file is an error, since
	there is no one there to type.

*normal* _keys_
	Feed _keys_ as normal-mode keystrokes -- the escape hatch that gives the
	socket full editing power (e.g. *normal 2dw*). With an address range
	(*:%normal A;*, *:2,5normal @a*) the keys run once per line, top to bottom
	(vi's line-wise order), each line positioned first and any open insert
	auto-closed at its end. Keys that add or delete lines are the caller's
	responsibility -- *:normal* is for per-line edits; use *:g*/*:d*/*:m* to
	change the line count. _keys_ are RAW BYTES, not the *<CR>*/*<Esc>* notation
	*map* takes: to submit a prompt, send an actual carriage return.

	Trailing WHITESPACE is stripped from _keys_, so prefix a line via *:s*
	(*:%s/^/# /*) rather than *:normal I* -- and a trailing carriage return goes
	with it. So keys that END by submitting a prompt need something after the
	return: send *:normal /pat*<CR>*0*, not *:normal /pat*<CR>. Without it the
	prompt is left open, and since a prompt is mid-command, every later *:normal*
	is held behind it forever -- only a keystroke at the terminal can close it.

	Over the socket, _keys_ run immediately only when the interpreter is parked
	between commands; if they arrive mid-command (an operator awaiting its motion,
	insert mode, a prompt) they are held and replayed at the next command
	boundary, so a background tool can never turn a half-typed *d* into *dG*.

*u*, *redo*
	Undo, redo.

*undojoin*
	Join the next change with the last undo group, as in vim: the following
	command's edits revert together with it under one *u*. One-shot; a socket
	tool interleaves it between commands so a multi-command edit (a hunk move's
	delete + read) is one user-level change. Declined right after an undo.

*set* _option_...
	Set editor options. A boolean toggles with a *!* suffix and reports with a
	*?* suffix (*set wrap!*, *set wrap?*); a numeric or string option takes
	*=*_value_ and reports with *?*. One *set* may list several options, except
	the space-bearing string options (*fmtprg*, *operatorfunc*), which take the
	rest of the line and want a *set* to themselves. The options:

	*wrap*, *nowrap*
		Soft-wrap long lines onto the next screen row, or truncate them at the
		right edge.
	*gutter*=_list_
		The left margin's columns, innermost last: a comma-separated list of
		names, empty (the default) for no margin at all. Two names are the
		editor's own. *number* draws the absolute line number;
		*relativenumber* (*rnu*) draws the distance from the cursor, with the
		cursor's own line showing its absolute number. Either one widens with
		the buffer's line count, and they are two spellings of one column, not
		two columns. Every other name is a one-cell column a tool fills with
		the *gutter* command. Nothing validates a name: a column no producer
		writes to draws blank.

		The margin costs text width, so it is off by default, and everything
		lvi measures in screen columns (wrapping, horizontal scroll, *Ctrl-F*
		and friends) measures against what is left. Colors come from *hi*:
		*LineNr* and *CursorLineNr* for the numbers, the column's own name for
		a tool column. Selecting text with the mouse picks the margin up with
		it, so *set gutter=* before copying, as in vi's cousins.
	*number*, *nonumber* (*nu*, *nonu*), *relativenumber*, *norelativenumber* (*rnu*, *nornu*)
		vi's line-number option, and vim's relative spelling of it. Both act on
		the *gutter* list above rather than carrying a flag of their own, so
		*set nu* and *set gutter=* can never tell different stories: *set nu*
		adds the numeric column innermost, *set nonumber* removes it whichever
		spelling it wears, and *set rnu* swaps the spelling without moving the
		margin. lvi has ONE numeric column, so *relativenumber* is the hybrid
		vim gets from setting both: distances, with the cursor's own line
		showing its absolute number.

		POSIX's *number* also numbers the output of the print commands. lvi's
		does not, deliberately: *p* here is a socket API (*:%p* hands a script
		the buffer's raw text), so a line-number prefix would corrupt every
		reader of it. The margin is where lvi puts the numbers.
	*linebreak*, *nolinebreak* (*lbr*, *nolbr*)
		When wrapping, break at the last whitespace that fits instead of
		mid-word; a single word wider than the screen still breaks mid-word.
	*foldenable*, *nofoldenable* (*fen*, *nofen*)
		Whether folds are honored. Off shows every line and lets the cursor
		move freely while keeping the folds intact, so a tool that re-pushes
		folds has no visible effect until you re-enable. The *zi* key toggles it
		(see *Folding*).
	*tabstop*=_N_ (*ts*)
		How many columns a literal tab renders as.
	*shiftwidth*=_N_ (*sw*)
		The indent step for *>>*/*<<* (and *>*/*<*, and insert mode's
		*Ctrl-T*/*Ctrl-D*). *:>* and *:<* use it too: lvi passes *shiftwidth*,
		*tabstop* and *expandtab* to the system *ex* that runs them. An *ex*
		with no *expandtab* option indents with tabs.
	*expandtab*, *noexpandtab* (*et*, *noet*)
		Indent with spaces, one *shiftwidth*, instead of a tab for *>>* and the
		insert-mode *<Tab>* key; *tabstop* then only sets how wide a literal tab
		renders.
	*autoindent*, *noautoindent* (*ai*, *noai*)
		A new line from *o*/*O*/*<CR>* copies the current line's leading
		whitespace; a line left holding only that auto-indent is trimmed back to
		empty.
	*fmtprg*=_command_ (*fp*)
		The filter *gq* reflows through: default *fmt*(1), seeded from *$LVI_FMT*
		at startup but live-settable here, so *set fmtprg=fmt -w 72* rewraps at
		72. Point it at *lvi-reflow*(_contrib_) to reflow lists, marker and
		hanging indent kept. There is no *textwidth* and no *colorcolumn*: to set
		the width per file type see *lvi-ftype*(_contrib_), and to mark what runs
		past it, *lvi-hl-col*(_contrib_).
	*operatorfunc*=_command_ (*opfunc*)
		The shell command *g@*_motion_ spawns over the span (empty by default,
		so *g@* is a no-op until set). Run detached like *:bg*, with the span in
		the environment: *$LVI_LINE1* and *$LVI_LINE2* (the line span, always),
		plus *$LVI_COL1*/*$LVI_COL2* (1-based byte columns, inclusive) and
		*$LVI_KIND* (*char* or *line*) for a charwise motion. The value runs
		through the shell, so quote a special character (*set opfunc=lvi-surround
		'('*). Usually bound: *map s( :set opfunc=lvi-surround paren<CR>g@*.
	*scratch*, *noscratch*
		Mark the current buffer ephemeral: it never counts as modified, so
		*q*/*bd* never nag, *wa* skips it, and a crash does not preserve it.
		Per-buffer, unlike the others (like a command window's buffer).
	*readonly*, *noreadonly* (*ro*, *noro*)
		Guard the current buffer's file: *:w* to its own path fails unless forced
		with *:w!*; writing to a different name is allowed. Per-buffer; *lvi -R* at
		startup sets it for the named files. (POSIX vi's *readonly*.)

*map* [_lhs_ [_rhs_]], *unmap* _lhs_
	Map/unmap keys. Notation: *<CR>* *<Esc>* *<Space>* *<Tab>* *<Bar>*
	*<Bslash>* *<lt>* and *<C-x>* for control keys. There is no wait-for-more
	timeout: a _lhs_ fires the instant it completes, so one mapping cannot be a
	prefix of another (map *gc* and *gcc* is unreachable) -- give the longer one
	a distinct key.

	With no _rhs_, *map* is a display instead: bare it lists every binding as
	_lhs_<TAB>_rhs_ rows sorted by _lhs_, and *map* _lhs_ shows the one row.
	Rows come back in the notation above, so one pastes straight into an rc.
	Children get the same rows in *$LVI_MAPS* (see *ENVIRONMENT*);
	*contrib/lvi-cmd* is a picker over them.

*hl* _group_ [_L_:_C1_-_C2_ ...]
	Paint _group_ over the given byte ranges (bare _L_ = whole line); no ranges
	clears it. The overlay external search and syntax highlighting build on.
	A line inserted or deleted above a range slides the range with it, so what is
	painted stays on the text it was painted on while you type. A range whose line
	the edit rewrote or removed is dropped rather than sliding onto a surviving
	line, which would paint text that never matched. Undo does not bring a dropped
	range back; the producer's next push does.

*hi* _group_ [_spec_...]
	Give _group_ a color. _spec_ is *fg*=_color_, *bg*=_color_ (an 8-color name
	or a 0-255 index), attributes *bold* *dim* *italic* *underline* *reverse*,
	*sgr*=_params_ (raw SGR), or *pri*=_N_. No spec renders the group as plain
	text. *pri* sets the group's z-order (default 0): where two groups cover the
	same cell the higher _pri_ draws on top, so an overlay that must show through
	syntax highlighting (which sits at 0) sets a positive _pri_ -- search uses 10.

*nohl*
	Clear all highlight ranges (styles set by *hi* persist).

*gutter* _column_ [_L_:_CHAR_[:_group_] ...]
	Put marks in a left-margin _column_, replacing whatever it held; no marks
	clears it. _CHAR_ is the glyph to draw on line _L_, and the optional
	_group_ colors that one mark (default: the column's name), so a column can
	carry a green *+* and a red *-* at once. The column shows on screen only
	when *set gutter=* named it -- the tool owns what a column says, the rc
	owns whether and where it sits. Marks are transient view state and follow the
	text as you edit, like *hl* ranges.

*fold*
	With an address range, create a closed fold over it (*:3,6fold*). With no
	range, _args_ may carry one or more _L1_,_L2_ specs
	(*:fold 1,2 5,7*) -- the form an external tool uses to push many folds in one
	command. Folds hide lines only in this view; the buffer is unchanged. See
	*Folding* in *NORMAL MODE* for the *z* keys.

*foldopen*, *foldclose*, *foldclear*
	Open every fold, close every fold, or remove all folds (the tool-facing
	spellings of *zR* / *zM* / *zE*).

*foldset*
	Replace the fold set wholesale: _args_ carry the same _L1_,_L2_ specs as
	*fold*, and no specs means no folds. A range that survives the replacement
	keeps its open/closed state; new ranges arrive closed. The re-push spelling
	for a fold tool that recomputes where the folds go (*contrib/lvi-fold*), so
	an *on bufenter* re-fold never re-closes what you opened.

*on*[*!*] _event_ [_cmd_]
	Run shell _cmd_ when _event_ fires (debounced/non-blocking); no _cmd_ clears
	that event's hooks. *on!* _event_ _cmd_ instead removes the one hook whose
	command is exactly _cmd_ and leaves the event's others alone, which is the
	retraction a tool that arms a hook temporarily needs (*contrib/lvi-send*
	disarms its on-write runner this way; clearing the event would take down
	your linter and everything else on it). Removing a hook that was never
	registered is a no-op, but *on!* with no _cmd_ is an error, not a synonym
	for the clear-all. Re-registering an identical _cmd_ is a no-op, so a
	script that wires hooks can be re-run without stacking duplicates. _event_ is *change* (a keyboard edit settled -- for live
	highlighting), *write* (after a successful *w*/*wq*/*x*), *scroll* (a keyboard
	action moved the viewport top -- fired at once, undebounced, with the new top
	line in *LVI_TOP*; the seam an external tool uses to mirror one view's scroll
	onto another, see *contrib/lvi-diff*), *ready* (once at startup, socket live
	and rc loaded -- the analog of vim's *VimEnter*, e.g. to load a *-q* list), or
	*bufenter*/*bufleave*/*bufdelete* (buffer switches, with that buffer's path in
	*LVI_FILE* -- the glue for repainting per-buffer list overlays; see
	*contrib/lvi-list*; *bufenter* also fires on a rename, *f* _file_ or a
	save-as, since that too changes which file the buffer is), or
	*markset*/*markjump* (an uppercase mark *m*_A-Z_ was
	set, or *`*_A-Z_ / *'*_A-Z_ jumped to, with the letter in *LVI_MARK* -- the
	seam *contrib/lvi-gmark* uses for global, cross-file marks), or *exit*
	(a clean quit, the analog of vim's *VimLeave* -- the moment to save state
	or reap sidecars; the socket is closing, so an exit hook reads *LVI_\** and
	the disk rather than calling back). *complete* is
	special: not auto-fired but run
	synchronously by insert-mode *Ctrl-N*/*Ctrl-P*/*Ctrl-X* (above), and is a
	single completer that replaces on re-register instead of composing (two
	pickers cannot merge; a completer that serves several sources dispatches on
	*LVI_COMPL_KIND*). Socket-driven
	changes never fire *change*/*scroll* (only keyboard input does), so a hook's
	own edits or a scroll pushed onto a view can't loop back.

*hooks* [_event_ ...]
	List the registered *on* hooks as _event_<TAB>_cmd_ rows, optionally
	filtered to the named events. A display for debugging your wiring; a script
	that wants its hook installed just re-registers it (identical
	re-registration is a no-op).

*textobj* _key_ [_cmd_]
	Register a custom text object on the single character _key_, used after
	*i*/*a* in operator-pending mode (*di*_key_, *ca*_key_); no _cmd_
	unregisters it, and a builtin object of the same key always wins. _cmd_ is a
	filter lvi runs synchronously -- the same blocking discipline as a *s* sent
	to the system ex -- so the operator (including *c*, which enters insert
	mode) applies through the ordinary path, exactly like a builtin object. It
	is invoked *cmd TMPFILE i|a LINE COL* (buffer text in a private temp file,
	cursor 1-based in bytes) and prints one line: *char L1 C1 L2 C2* for a
	charwise inclusive byte range, *line L1 L2* for whole lines, or nothing for
	no object. The view's marks are in *LVI_MARKS* (see *ENVIRONMENT*).
	*contrib/lvi-textobj-tag* implements HTML *it*/*at* this way,
	teaching lvi no HTML; see *contrib/README.md*.

*motion* _key_ [*prompt*] [_cmd_]
	Register an external motion on the single character _key_, run by a filter the
	same synchronous way *textobj* is. It then behaves like any other motion:
	pressed alone it moves, and it is jump-class, so *Ctrl-O* and *``* come back;
	after an operator it supplies the range, so *d*_key_ and *y*_key_ compose for
	free. No _cmd_ unregisters it, and a builtin binding of the same key always
	wins -- this fills unclaimed keys such as */ ? n N \**, never *w*.

	*prompt* (the literal word, before _cmd_) makes the key read a line first,
	using _key_ itself as the prompt character, which is what makes */* feel like
	*/*. The editor prompts, not the tool: a filter is a child of an editor
	holding the terminal in raw mode, so a read of its own would take raw
	keystrokes with no echo. *Ctrl-P*/*Ctrl-N* at that prompt walk the history
	of _key_, the same list a *prompt* with that prompt string uses. A key without *prompt* works from the cursor
	(*contrib/lvi-search --motion --word* for *\**) and gets an empty argument.

	It is invoked *cmd TMPFILE COUNT LINE COL ARG* (buffer text in a private temp
	file, cursor 1-based in bytes, _ARG_ the prompted line or empty), with the
	view's marks in *LVI_MARKS*, and prints one line:

	- *char L C* -- a charwise target, byte column. Exclusive, like vi's search,
	  so *d/*_pat_ stops before the match; a trailing *incl* makes it inclusive.
	- *line L* -- a linewise target: whole lines, and the cursor lands on _L_'s
	  first non-blank.
	- *err TEXT* -- no target, with _TEXT_ on the message line (vi's "Pattern not
	  found").
	- Nothing at all -- no target and nothing to say, a silent no-op.

	*contrib/lvi-search --motion* is search as a motion, in POSIX BREs; see
	*contrib/README.md*. A *map* on the same key does not conflict with it. Maps
	expand only for the FIRST key of a command, so a bare press takes the map and
	an operator-pending press takes the motion, and one key can be both: */*
	builds a list to walk, *d/* takes a target. The sample rc binds */ ? \* #*
	that way.

*register* _name_ [*read* _cmd_] [*write* _cmd_]
	Back the single-character register _name_ with shell commands: a yank or
	delete into it also pipes the register text to the *write* command, and a put
	reads fresh from the *read* command instead of the in-memory copy. This is the
	system-clipboard seam -- *register + read wl-paste write wl-copy* (or
	*pbpaste*/*pbcopy*, or *xclip*) makes *"+y*/*"+p* copy and paste, and lvi
	learns nothing about clipboards: which command is pure config, and any
	register name may be backed. _name_ with no clause clears the backend; the two
	directions are independent, set on one line or two in either order (a later
	call merges them). Each command runs to the other keyword or end of line, so it
	may hold spaces and pipes. The shell-out is synchronous and tty-free (a
	clipboard tool returns instantly); a put of text carrying newlines pastes
	linewise.

*registers* [_names_], *reg*, *display*
	List registers and their contents, one line each as _type_ *"*_name_
	_value_: _type_ is *l* (linewise) or *c* (charwise), and a command-backed
	register (above) appends its *{read .., write ..}* spec so you can confirm
	the clipboard is wired. Control bytes show in caret notation (*^J* a newline,
	*^[* an escape), so a linewise register or a recorded macro stays on one
	line. With no argument every non-empty (or backed) register is listed --
	unnamed first, then _a_-_z_; give register names to restrict it (*reg a "*,
	each character one name). Multi-line output pages like *%p* at the *:*
	prompt, and is the read side of the register API over the socket. Note the
	split: *register* (singular) configures one register, *registers* (*reg*)
	displays them, as in *vi*.

*registers!* _name_, *reg!*
	Return one register's text exactly as stored: no caret notation, no type or
	name column. The listing above is for reading by eye and cannot be decoded
	(a literal *^J* and a newline print the same), so a script that needs the
	bytes reads this. The name resolves as a put's does: uppercase reads the
	lowercase register, a *read*-backed register runs its command, and *""* is
	the unnamed one. An empty register is an error. *contrib/lvi-diffregs*
	diffs two registers this way.

*marks* [_names_]
	List marks, one line each as _mark_ _line_ _col_ _text_ (_text_ is the
	marked line with leading blanks stripped; _col_ is the 1-based byte column,
	as *pos* reports). No argument lists every set mark -- _a_-_z_, then the
	automatic *.* (last change) and any others (*m* accepts any character); give
	mark names to restrict it (*marks a .*). These marks are PER-BUFFER (bufs
	swaps them with the rest of the view state), so this lists the current
	buffer's set, and there is no file column. The core has no global or file
	marks of its own; uppercase _A_-_Z_ are delegated to a tool when one is wired
	up (see *m* and *on markset*), and it owns their listing, so they do not
	appear here unless left as the buffer-local fallback. Multi-line output pages
	like *%p* at the prompt.

*mark* _char_ [_line_ [_col_]], *k* _char_
	Set mark _char_ WITHOUT moving the cursor: the ex-side setter POSIX calls
	*k* / *mark*, which normal-mode *m* cannot do (*m* marks only the cursor).
	An explicit _line_ [_col_] places it there byte-exactly, as *pos* sets the
	cursor; a leading address (*$mark a*) places it on that line at column 1; with
	neither it takes the cursor. Positions clamp into the buffer like *pos*. So an
	external tool can drop a mark at a spot it is not on: *contrib/lvi-pos* sets
	*"* on restore with no cursor move. Uppercase _A_-_Z_ mirror *m*, firing
	*markset* at the cursor for a global-mark tool (see *on markset*), so an
	uppercase mark accepts no explicit _line_/_col_ and is refused one. One
	deviation: lvi reads the whole leading letter run as the command word, so the
	mark character needs a space (*mark a*, *k a*); a run-together *ka* is not this
	command and falls through to the system *ex*.

*jumps*, *changes*
	List the jumplist (*Ctrl-O* / *Ctrl-I*) or changelist (*g;* / *g,*), oldest
	first, one line each as _line_ _col_ _text_; a *>* marks the current
	position (a trailing *>* means it is at the resting edge, not navigating).
	Both are PER-BUFFER, like *marks*, so each lists the current buffer's.
	Raise _event_ (default *change*) by hand. Because socket-driven edits never
	fire *change* (the anti-loop gate above), a tool that edits over the
	socket -- a formatter, a diff-hunk applier -- leaves *change* consumers
	such as live highlighting stale until the next keystroke; sending *fire*
	after its edits is the explicit opt-in. *change* rides the normal idle
	debounce; any other event runs its hooks immediately.

*status* _name_ [_text_]
	Set (or clear, if _text_ is empty) a named segment shown in the status line;
	segments render in _name_ order. Generic -- an external tool drives it (a
	list's *[3/57]* counter, a git branch), the way *hl* drives highlights.

*f* [_file_], *file*
	Show the file name and line count; with a _file_ argument, set the buffer's
	pathname to it first (POSIX *file*). Renaming this way writes nothing and does
	not mark the buffer modified. Use it when the file has moved under you: *mv*
	it from a shell, then point the buffer at the new name. Without that the
	buffer still holds the old path, and the next bare *w* silently recreates the
	file there.

	Renaming fires *bufenter*: it changes which file this buffer is, so anything
	keyed to the name recomputes -- the *lvi -l* listing, and an *on bufenter*
	hook that picks settings off the extension.

	POSIX also parks the old name in the alternate pathname. lvi has no such slot
	(*#* names the alternate buffer, an index into the one buffer list), so the
	old name is dropped.

*pos* [_line_ [_col_ [_unit_]]] [*jump*], *echo* _text_, *silent* _cmd_
	With no argument report the cursor as _line_<TAB>_col_, or with arguments move
	it there (clamped into the buffer, and by default leaving no jumplist entry,
	unlike a motion); echo _text_; run _cmd_ suppressing its interactive prompt.

	A trailing *jump* makes the move jump-class: it records where you left, so
	*Ctrl-O* and *``* come back. Silence is right for a restore -- putting the
	cursor back where it was -- and wrong for navigation, which is most of what
	drives *pos* from a socket tool: a list step, a tag jump, the next diff hunk.
	Those are jumps in vi too, so a tool that means one says so.

	_col_ is a byte column, both reported and set. A tool that got its column
	from somewhere else says so with _unit_: *byte* (the default), *char* (a
	UTF-8 character, what most linters count), or *display* (a screen cell with
	tabs expanded, what the GNU Coding Standards prescribe for compiler
	diagnostics). Only the editor can convert one to another, since only it has
	the line's bytes. The three agree on ASCII text without tabs. *display*
	expands tabs at this view's *tabstop*; GNU assumes 8, which is the default.

*path*
	The buffer's file path, machine-readable: exactly the path (the value hooks
	see in *LVI_FILE*), empty for a pathless buffer. The script-side *f* --
	tools should parse this, not *f*'s human wording.

*msg* _text_, *msge* _text_
	Write _text_ to this view's one-line message (status line, left half).
	Unlike *echo*, which returns text to the caller (the human at the *:* prompt,
	or a socket tool in its response frame), *msg* always targets the human at
	this view -- a preview/notice channel a socket tool drives (e.g. a list
	surfacing the entry you stepped onto). Each variant tags the message with a
	theme group so the rc can set it apart from the path/name that normally fills
	that half: *msg* uses *Message*, *msge* uses *Error* (*hi Message reverse*,
	*hi Error ...*); plain if unthemed. Newlines collapse; the message clears on
	the next normal-mode key.

*source* [_file_], *so* [_file_]
	Run _file_ as a file of ex commands -- the same loop, comment rules, and
	error handling as the rc (see *CONFIGURATION*); a failing line is reported
	but does not stop the rest. With no _file_, load the rc auto-discovery
	locations (*$XDG_CONFIG_HOME/lvi/lvirc*, then _~/.lvirc_) ignoring *$LVIRC*:
	an alternate rc named by *$LVIRC* (e.g. _contrib/lvirc-man_) uses a bare
	*source* to pull the user's own config in before overriding parts of it,
	and honoring the override there would source the file into itself. Finding
	no rc is a quiet no-op. Nesting is capped to break mutual includes.

*sysex* _ex-line_
	Hand _ex-line_ to the system *ex*(1) verbatim, bypassing lvi's own command
	table -- the pin for scripts that need ex's semantics for a name lvi also
	owns (e.g. *sysex 2d* is ex's delete with ex's addressing), immune to lvi
	claiming more names later. Same limits as all delegation: output is
	discarded, and a failing command is a safe no-op. Verbatim includes a
	quoted *^M* or *^J*: the line-break check described under *Ctrl-V* does not
	run here.

## Shelling out -- which verb

```
COMMAND        TERMINAL   LVI BLOCKED   typical use
!cmd           yes        yes           run and watch it (:!make, :!git log)
[range]!cmd    yes        yes           filter lines through cmd (:%!sort)
sh             yes        yes           a full shell; exit to return
bg cmd         no         no            detached; drives the view back as it runs

silent !cmd    yes        yes           like !, for a picker -- output dropped
wbuf           --         --            snapshot the buffer for a picker to read
```

(*wbuf* is not a shell-out -- it prepares the buffer for one, hence the dashes.)

Two questions pick the verb. First: does it need the terminal -- a prompt, a
picker (fzf), a pager, or you just want to watch its output? Then *!*, or
*silent !* when it is a picker whose choice matters and not its output; either
way lvi is blocked until it exits. Second: does it instead reach back to change
the view as it runs -- move the cursor, set a highlight, update a list? Then
*bg*, which never blocks (so those updates land at once, with no full-screen
flash) but gets no terminal. Run such a tool under *!* instead and it waits
on lvi while lvi waits on it; *lvi -w* gives up after two seconds and says
to use *bg*.

When it needs both at once -- an interactive picker built from your *unsaved*
text (see *contrib/lvi-tags*) -- the terminal verbs block lvi, so the tool
cannot ask for the buffer back. Snapshot it to a file first, then let the
blocked tool read the file:

	map \\tt :wbuf<CR>:silent !lvi-tags<CR>

*wbuf* writes the live buffer (unsaved edits and all) to *$LVI_BUFFER*, a
scratch path in the tool's environment.

# WITHOUT VISUAL MODE

lvi has no visual mode. Visual mode is selecting first then editing --
highlight a range, then act on it -- a new mode, on-screen state, and a
second set of keys to grow and shrink the highlight bring real complexity.
vi's model is simpler yet provides functional alternatives: an edit already
*is* an operator plus a range, stated in one gesture -- *d* with a motion or
text object. What follows maps the visual operations you know onto that model,
and onto the ex commands and the *!* filter that handle the multi-line and
column edits.

## In place of a character or line selection

*viwc*, *vt)d*
	*ciw*, *dt)*. Operator plus motion or text object; the word or span is found
	wherever the cursor sits (see the text-object list under NORMAL MODE).
*Vjj>*, *Vipd*
	*>ip* and *dip*, or a line count -- *3>>*, *3dd*. Doubled operators and
	linewise motions already act on whole lines.
*vipU*, *vipgq*
	*gUip*, *gqip*. The *gu*/*gU*/*g~* and *gq* operators take the same objects.
*vip!sort*
	*!ip sort*. The *!* filter pipes the object's lines through any command.

## Naming the range first

vi names the range *before* the action, so what stands in for visual mode is
describing a range without dragging a highlight across it. Most directly,
a motion or text object already *is* one: *dip* takes the paragraph, *dt)* runs
to the next *)*, *ci(* the brackets. A search is a range too: at the *:* prompt an
address may be a pattern, so *:.,/END/d* deletes from here to the next line
matching _END_, and wiring */* to a *motion* (*contrib/lvi-search --motion*) makes
*d/foo* delete up to the next _foo_ the way vi's does.

*Marks* are the tool for a range you assemble by moving around, and they best
make up for not having a drawn selection. Drop one with *m*_a_, then travel
freely -- search, scroll, jump to a matching bracket with *%* -- and act from the
far end: *d`a*, *y`a*, *c`a* reach charwise to the exact spot, *d'a* is linewise,
and at the *:* prompt *:'a,'b* is the range for any ex command. So *:'a,'b t .*
copies those lines, *:'a,'b m 0* moves them to the top, *:'a,'b !sort* filters
them, *:'a,'b >* indents them. A mark rides along with edits made between the two
ends, so the range you named stays the range you meant.

To repeat a shift with *.*, start it from the top line of the range. *.* retypes
the keys from wherever the cursor is now, and a shift leaves the cursor on the
range's first line. A count or an object already works that way: *>4j* or *>ip*,
then *.* for each further level. With a mark, that means marking from the bottom
up: *mb* on the last line, move up to the first, *>'b*, then *.*. Marking the top
and moving down does not repeat: *>'a* shifts the range once, but the cursor lands
on the mark's own line and *.* shifts only that line. (Vim's marks behave the same
way.)

To mark in either order and repeat from anywhere, use *contrib/lvi-textobj-marks*,
which makes the text between two marks an object: *ma* at one end, *mb* at the
other, then *>am* and *.*, or *<am* to go back.

Relative and absolute addresses cover nearby ranges with no mark at all: *:.,+5d*
is this line and five more, *:.,$d* runs to the end of the file, *:1,.d* deletes
from the top down to here. *Ctrl-G* (or *:.=*) reports the current line number
when you need one to build such a range. And *.* plus macros stretch one edit
over many places: make the change once with a text object and tap *.* on each
next target, or record *q*_a_ ... *q* and replay it with a count -- *5@a* runs it
down five lines.

## In place of a block selection or "multiple cursors"

The line-oriented commands do what a block selection or multiple cursors are
reached for, taking a named range in place of a drawn rectangle:

*:[range]normal* _keys_
	Run any normal-mode _keys_ on each line of the range -- the nearest thing to
	multiple cursors. *:%normal A;* appends *;* to every line. For an edit too
	fiddly to type inline, record it once on a sample line with *q*_a_ ... *q*,
	then stamp that macro across a range: *:2,5normal @a* replays macro _a_ on
	lines 2-5, *:%normal @a* on the whole buffer. lvi's own keys work here (its
	macros, text objects, *!*/*gq*); lines run top to bottom, so keep the keys
	per-line and reach for *:g//d* / *:d* / *:m* when you mean to change the line
	count.
*:%s/$/;/*, *:%s/^/# /*
	Append or prepend text on every line; unlike *:normal*, *:s* keeps a trailing
	space, so it is the way to indent-with-a-space across lines.
*:g/re/d*, *:v/re/d*
	Delete the lines matching, or (with *v*) not matching, a pattern.
*:g/re/normal* _keys_
	Run _keys_ on each _matching_ (so possibly non-contiguous) line. This one
	delegates to the system *ex* ($*LVI_EX*), so only its normal mode is
	available; lvi-specific keys do not apply. For those, use *:[range]normal*
	over a contiguous range, or narrow with *:g//s*.
*:'a,'b t .*, *:'a,'b m 0*
	Copy or move a line range -- a visual yank-and-put without the selection.
*:%!column -t*, *:1,5!sort*
	Pipe a line range through a tool to align or sort (the *!* operator, from the
	*:* prompt).

## Numbering and arithmetic (the visual "g Ctrl-A")

Number or renumber a list, or do column arithmetic, with a filter -- no
selection, no built-in feature, just a tool you already have:

*!ip awk '{print NR". " $0}'*
	Number each line of the paragraph: *1.*, *2.*, .... *!ip nl -ba* does the
	same through *nl*(1).
*!ip lvi-incr*, *!ip lvi-incr -b 1*
	*contrib/lvi-incr* packages this: it bumps each line's first number by its
	index (vim's *g Ctrl-A*), or with *-b* renumbers to *1*, *2*, *3*. Bound to
	*<C-a>* on one line it stands in for *Ctrl-A*; see *contrib/README.md*.

## When the range is computed, drive it over the socket

For a selection no motion describes -- every function's opening line, columns
lifted from a report -- an external tool computes the spans and applies the
edits over the control socket (*lvi -w*), the way *:hl* overlays, lists, and
*:textobj* filters already do. The socket is lvi's answer to the irregular
selection.

# THE CONTROL SOCKET

Each view listens on a Unix-domain socket; the path itself is the selector, so
one view is addressed with no protocol beyond writing to it. *lvi -w* is the
bundled client and behaves as an ordinary Unix filter -- ok payloads to standard
output, errors to standard error, a non-zero exit if any command failed:

```
lvi -l                              # list views: <wid>  <socket>
lvi -w auto -- '%p' | gofmt         # pipe the live buffer through a tool
lvi -w auto -- 'normal ggdG'        # drive it with keystrokes
```

Over the socket, ex commands are sent *without* the leading colon. A running
editor exports *LVI_WID* and *LVI_SOCK* into its child environment, so a program
launched from *:!* -- or you, from a *:sh* shell -- can drive the same view back
(see *contrib/lvi-open*).

On the wire, a connection carries newline-delimited command lines; responses
come back length-framed and binary-safe (so *%p* output can never corrupt the
stream). A client may upgrade the connection by sending the *%hello 1*
handshake, after which *%cmd <N>* followed by _N_ raw bytes carries one command
that may itself contain newlines -- how *lvi -w* sends e.g. a multi-line
*normal* insertion. Bare lines stay valid forever, handshake or not, so
_echo ':w' > $LVI_SOCK_ keeps working. The full grammar is specified in
_proto.lua_.

# CONFIGURATION

At startup *lvi* reads an rc file -- simply a file of ex commands, one per line,
run through the same dispatcher; there is no separate configuration language. A
*"* begins a comment when it stands alone -- at the start of a line, or mid-line
with whitespace on both sides -- so a *"* inside a command (a register like
_"ayy_, a _/"/_ search, an _:echo "text"_) is left intact. The first rc file that
exists is used:

- *$LVIRC* (an empty value or *NONE* disables the rc file)
- *$XDG_CONFIG_HOME/lvi/lvirc* (default _~/.config/lvi/lvirc_)
- _~/.lvirc_

So *map* and *set* persist by putting them in the rc file; a color theme is a set
of *hi* lines, live syntax highlighting is one *on change* line, and the system
clipboard is one *register* line (e.g. *register + read wl-paste write wl-copy*).
See *contrib/README.md* and *contrib/lvirc.sample.vim*. An rc can pull in
another file of ex commands with *source* -- and an alternate rc set via
*$LVIRC* can start with a bare *source* to layer itself over your normal
config rather than replace it (how _contrib/lvirc-man_ keeps your maps in the
manpage viewer).

## Per-project settings

Settings do not key off the working directory, and an rc file auto-sourced from
one would run commands out of any repository you cloned. *direnv*(1) gates
exactly that: an _.envrc_ does not run until *direnv allow* approves it, and the
approval is pinned to the file's contents, so a later edit re-prompts. Let it
set *$LVIRC* from the project's _.envrc_:

```
export LVIRC=~/.config/lvi/rc.d/proj
```

and start that rc with a bare *source*, so it layers over your normal config
instead of replacing it:

```
source
set sw=2 et
```

direnv keys on the shell's working directory, not on the file being opened, so
this covers *cd proj && lvi foo.c* and not *lvi proj/foo.c* from elsewhere.
What it configures is yours, not the project's: the rc lives in your config
directory, and nothing here is meant to be checked in and shared.

# TURNING ON THE IDE

Much of what feels built into other editors is, in *lvi*, a small external
program that drives the view over the socket -- so it lives *outside* the core
and you switch it on from the rc file. No language engine, search engine, or
quickfix machinery lives in *lvi* itself. Each tool that ships in _contrib_ is
below, with the happy-path rc lines that turn it on:

*lvi-highlight* -- syntax highlighting
	An external highlighter (Pygments or bat) repaints the live buffer, unsaved
	content and all, through the *:hl* overlay. Repaint as you type and on each
	buffer switch:

	```
	on change   lvi-highlight
	on bufenter lvi-highlight
	```

	Color the token groups with *hi* lines, or seed them from a Pygments style:

	```
	on ready LVI_PYGMENTS_STYLE=monokai lvi-highlight --theme
	```

	Toggle at runtime with its *off*/*on*/*toggle* subcommands (a *:syntax off*),
	or force the language with *lang* _name_ when detection guesses wrong.

*lvi-search* + *lvi-list* -- search and quickfix
	*lvi-search* turns a POSIX-BRE search of the live (unsaved) buffer into a
	*lvi-list* list, one entry per match; every
	list (search, grep, lint, git hunks) shares one pair of step keys, acting on
	whichever is _focused_:

	```
	map / :prompt / bg lvi-search -- "$LVI_INPUT"<CR>
	map ? :prompt ? bg lvi-search -b -- "$LVI_INPUT"<CR>
	map * :bg lvi-search --word<CR>
	map # :bg lvi-search --word -b<CR>
	map n :bg lvi-list next<CR>
	map N :bg lvi-list prev<CR>
	on bufenter lvi-list paint
	```

	A search starts at the cursor, as vi's does. Three deviations come with
	search being a list you walk rather than a motion the editor repeats: it
	does not wrap (*n* stops on the last match and says so, and *lvi-list
	first*/*last* are the wrap done by hand), *n* is always forward, so
	after a *?* it is *N* that keeps going back, and *n* walks the buffer as it
	was when you searched.

	*lvi-search --motion* is the same search as a *motion* filter, which a list
	cannot be: an operator needs its range before the command ends, and a list
	arrives over the socket afterwards. Add these to the maps above -- the keys
	do not collide, since a bare press takes the map and an operator-pending
	press takes the motion:

	```
	motion / prompt lvi-search --motion
	motion ? prompt lvi-search --motion -b
	motion * lvi-search --motion --word
	motion # lvi-search --motion --word -b
	```

	Then */* still builds the list and *d/foo*, *c/foo* and *y?bar* take a
	target, jump-class like any motion. On this side the three deviations above
	do not apply: it wraps, and it re-runs the match against the buffer as it is
	now. Both shapes share one stored pattern, so a */foo* and a later *d/* can
	never disagree.

	*n*/*N* are left to the list on purpose. Bare *n* steps whichever list is
	focused, so a *dn* meaning "the next search match" would not mirror it; to
	delete back to a spot you reached by stepping a list, use *d``* -- every
	list step is jump-class, so the previous-context mark is already there.

*lvi-match* -- sticky pattern marks
	Vim's *matchadd()*: keep a pattern painted while you read, rather than
	stepping to the next hit. Marks repaint as you type, follow a buffer switch,
	and take a color apiece; the first add installs its own hooks, so the rc
	needs only keys:

	```
	map \\hm :bg lvi-match add --word -F "$LVI_CWORD"<CR>
	map \\hp :prompt match/ bg lvi-match -- "$LVI_INPUT"<CR>
	map \\hd :bg lvi-match del<CR>
	map \\hc :bg lvi-match clear<CR>
	```

*lvi-gitchanges* -- step your git diff
	Turn *git diff* for the current file into a steppable list of hunks, each
	carrying its own diff as the entry body. *--unstaged* and *--staged* split
	that into the two halves you care about mid-commit; *--repo* widens to the
	whole repository. Run from a shell it prints the list instead, having no
	view to push into; pair it with *-q* to open one:

	```
	map \\gg :bg lvi-gitchanges<CR>
	map \\gu :bg lvi-gitchanges --unstaged<CR>
	map \\gs :bg lvi-gitchanges --staged<CR>
	```

*lvi-lint* -- any linter, as a list
	Lint the live buffer (one small adapter per tool; ruff, shellcheck, *deno
	lint*, *jq*, *xmlstarlet* and *tidy* ship) into a steppable list; the status
	counter doubles as the pass/fail glance:

	```
	on write lvi-lint
	map \\e :bg lvi-lint --focus<CR>
	map ]e :bg lvi-list next lint<CR>
	map [e :bg lvi-list prev lint<CR>
	```

*lvi-spell* -- spell check, as a toggle
	Toggle spell check; while on, one *spellbad* list both marks each misspelling
	at its exact extent and steps them, with a suggestion picker and a dictionary
	add. Theme *spellbad* (and *spellbad-cur* for the one you are on) to see them:

	```
	map \\s :bg lvi-spell<CR>
	map ]s :bg lvi-list next spellbad<CR>
	map [s :bg lvi-list prev spellbad<CR>
	map z= :silent !lvi-spell fix<CR>
	map zg :bg lvi-spell add<CR>
	hi spellbad underline pri=20
	```

*lvi-hl-col* -- mark what runs past a column limit
	vim's *colorcolumn*, as an overlay: whatever runs past the limit takes a styled
	mark. Limits compose per line, each tier in its own group, so a commit subject
	can be amber past 50 and red past 72, while the body carries no mark at all
	(nothing truncates a commit body). *lvi-ftype* pushes the limit per file type,
	and for the ones where going over is a mistake it turns the marks on too;
	elsewhere *\\ho* decides. Theme the groups or nothing shows:

	```
	map \\ho :bg lvi-hl-col<CR>
	hi subjectlong  bg=58 pri=15
	hi subjecterror bg=red fg=black pri=15
	```

*lvi-fmt* -- format the buffer
	Run the file's formatter over the live buffer and splice back only the changed
	window (cursor stays put, one undo reverts, already-formatted is a no-op):

	```
	map \\= :bg lvi-fmt<CR>
	```

*lvi-open* -- open a file
	Fuzzy-pick a file and open it in the running view:

	```
	map \\f :silent !lvi-open<CR>
	```

*lvi-buf* -- switch to an open buffer
	*ls* in a fuzzy picker, for the buffers you already have open. It reaches the
	scratch views *bn*/*bp* skip, so a man page or the command window needs no
	index:

	```
	map \\b :silent !lvi-buf<CR>
	```

*lvi-cmd* -- find the binding you forgot
	The same picker over your own configuration: every key you have mapped
	(read from *$LVI_MAPS*) and every *lvi-*\* tool on *$PATH*, in one list.
	Picking a binding presses it; picking a tool seeds the *:* prompt, in the
	spawn form its header declares, since only you know whether it wants a
	range or arguments. A binding you press daily needs no help, but the one
	set up months ago has faded, and the ex prompt has no completion to jog
	it:

	```
	map \\c :silent !lvi-cmd<CR>
	```

*lvi-shell.sh* -- drive lvi from your shell
	Shell functions (*lvi-saveas*, *lvi-e*, *lvi-r*) that drive the running view
	from *sh* or any terminal, with your shell's own path completion, plus
	*lvi-mv*, *lvi-rm* and *lvi-sudow* for acting on the file itself. *lvi-help*
	prints the set. Source it from your shell's rc, not lvi's:

	```
	. lvi-shell.sh
	```

*lvi-tags* -- jump to / outline symbols
	Fuzzy-pick the current file's ctags tags -- a jump-to-symbol and a file
	outline in one key. *:wbuf* snapshots the live buffer for the picker to read:

	```
	map \\tt :wbuf<CR>:silent !lvi-tags<CR>
	```

*lvi-tagfile* -- jump to any tag in the project
	vi's *:tag*, over an on-disk *tags* file: *readtags* queries it, the hits go
	through the picker, and the view opens the file and lands on the definition.
	One hit is a jump, several are a picker (*:tselect*). The tags file is found
	by walking up from the file you are in, then from the editor's cwd (vim's
	default *tags=./tags,tags*):

	```
	map \\tp :wbuf<CR>:silent !lvi-tagfile<CR>
	map \\tj :wbuf<CR>:silent !lvi-tagfile -c<CR>
	```

	Where lvi-tags re-tags the live buffer, this reaches every file ctags
	indexed, and is as fresh as the last ctags run. Keep the *:wbuf*: a tag that
	points into the buffer you are editing is re-found in that snapshot, so the
	jump follows lines you have added since. Ctrl-O walks back out -- the
	jumplist is lvi's only history, and there is no tag stack.

*lvi-lsp* -- ask a language server
	Definition and references from a language server, as lists: *def* jumps to
	where the symbol under the cursor is defined, *refs* lists every use. The
	server is spawned per press, asked one question, and killed -- no daemon,
	and no stale mirror of the buffer, since the text goes over with the
	question. It costs a second or two on a mid-size project, which is the trade
	being made:

	```
	map <C-]> :bg lvi-lsp def<CR>
	map \\u :bg lvi-lsp refs<CR>
	map ]u :bg lvi-list next refs<CR>
	map [u :bg lvi-list prev refs<CR>
	hi def bg=22 pri=12
	hi refs bg=22 pri=12
	```

	*def* is complete, since a definition lies along an import out of the file you
	are in; *refs* is as complete as the module graph the server has loaded, which
	for a one-shot is what that file reaches -- so asking for the uses of a symbol
	from the file that defines it can come back empty.

	A server is an adapter of three lines (*deno lsp* ships), so this is also the
	demonstration that lvi and LSP fit: the socket already lets an outside
	program edit, jump, and paint, which is all a language client ever does.
	*$LVI_LSP_CMD* runs a server directly, for trying one before writing its
	adapter. What lvi-lsp does not do is hover, rename, or diagnostics -- for
	diagnostics see *lvi-lint*, which needs no server.

*lvi-fold* -- fold by structure
	The core ships the fold mechanism (*zf*/*zo*/*zc*/*zR*); *lvi-fold* supplies
	the policy, folding by *marker* or *indent*:

	```
	map zx :bg lvi-fold<CR>
	map zX :bg lvi-fold indent<CR>
	on bufenter lvi-fold
	```

*lvi-man* -- read manpages in lvi
	Use lvi as your *MANPAGER*: browse a page with section folds, syntax
	highlighting, and vi motions. It loads its own throwaway pager rc, so none of
	the hooks above fire on it. Set it in your *shell* rc, not lvi's:

	```
	export MANPAGER=lvi-man
	export MANROFFOPT=-c
	```

*lvi-complete* -- insert-mode completion
	Complete the token before the cursor on insert-mode *Ctrl-N*/*Ctrl-P*: a
	word from every open buffer, or a file name when the token looks like a
	path (*Ctrl-X f* when it doesn't):

	```
	on complete lvi-complete
	```

*lvi-pos* -- position memory
	Remember where you were in each file across sessions (viminfo's *`"*), in a
	plain-text store:

	```
	on change   lvi-pos save
	on write    lvi-pos save
	on bufleave lvi-pos save
	on ready    lvi-pos restore
	on bufenter lvi-pos restore
	```

*lvi-diff* / *lvi-stagediff* -- diff and staging
	A two-way vimdiff of two panes: highlighted, scrollbound, hunks moved with
	*\\dp*/*\\do* and jumped with *]c*/*[c*. *lvi-stagediff* reuses all of it for
	*git add -p*: index pane left, working tree right, and *:w* on the index pane
	stages the text it holds. These are commands, not rc lines:

	```
	lvi-diff                 " the sole pair of live panes
	lvi-diff old new         " two files, in a new tmux window
	lvi-stagediff file       " git add -p, side by side
	lvi-diffregs a b         " register a against register b
	```

*lvi-textobj-tag* -- HTML/XML tag object
	Add Vim's tag object (*it*/*at*) so *cit*/*dat*/*yat* act on the enclosing
	element, with no HTML parser in the core:

	```
	textobj t lvi-textobj-tag
	```

*lvi-textobj-marks* -- the text between two marks
	Mark a range once with *ma* and *mb*, then use it with any operator from
	anywhere in the file: *>am*, *<am*, *dam* take the whole lines, *cim* and
	*gUim* exactly mark to mark. *.* repeats it wherever the cursor is. After
	*dam* both marks sit on the line that followed the text, so a *.* there
	deletes that line too. Uppercase marks do not work here when *lvi-gmark*
	owns them:

	```
	textobj m lvi-textobj-marks a b
	```

*lvi-incr* -- increment / renumber
	Rewrite the first number on each piped line through the *!* filter (recovering
	Ctrl-A / g-Ctrl-A, which the core has no built-in for):

	```
	map <C-a> :.!lvi-incr<CR>
	map <C-x> :.!lvi-incr -s -1<CR>
	```

*lvi-surround* -- wrap a span in a delimiter pair
	The surround reflex on the *g@* operator: arm it, then *g@*_motion_ wraps the
	span. Bind a key per pair (*s(iw*, *s"$*):

	```
	map s( :set opfunc=lvi-surround paren<CR>g@
	map s" :set opfunc=lvi-surround dquote<CR>g@
	```

*lvi-comment* -- toggle line comments
	Comment or un-comment the lines a motion spans, also on *g@*; the style comes
	from the file's extension or an argument (*gcip*, *gcj*):

	```
	map gc :set opfunc=lvi-comment<CR>g@
	map gC :set opfunc=lvi-comment<CR>g@@
	```

	(*gcc* can't be a map: with no *map* timeout, *gc* fires at once, so use *gC*
	or *gc@* for the current line.)

*lvi-reflow* -- reflow a list
	Rewrap a bulleted or numbered list through *gq*, keeping each item's marker
	and hanging the wrapped lines under its text -- the *formatlistpat* job
	*fmt*(1) can't do (ordered, roman, letter, and bullet markers; nested lists
	nest). When every line of the range shares a leader (*# *, *> *, *// *) it
	strips that, reflows, and puts it back, so comment blocks and mail quotes
	rewrap too. Point *fmtprg* at it and *gqip* / *gqq* reflow lists:

	```
	set fmtprg=lvi-reflow -w 79
	```

*lvi-ftype* -- per-filetype options
	Set *sw*, *et*, *fmtprg*, the *lvi-hl-col* limit and the rest from the file's
	name on entry (vim's ftplugin as two shell *case*s): Python at *sw=4* with
	*ruff format*, shell at *sw=2* with *shfmt*, a commit message at 72 columns
	with its subject marked at 50. With *lvi-detect-indent* alongside it, the
	file's own indentation overrides the name. A filetype word as an argument
	skips detection, for the buffer whose name cannot say what it is (*:bg
	lvi-ftype mail* on a draft bound for an email). It ships as a template; copy
	it, edit the table, and aim the hook at your own copy:

	```
	on bufenter lvi-ftype
	```

*lvi-send* -- run this line in the pane next door
	Put buffer text into another terminal pane, and re-run a command there on
	every write. *gs* is the operator (*gsip* sends a paragraph, *gsG* to the end
	of the file; a charwise motion is trimmed to its columns, so *gsi(* sends what
	is inside the parens), *gS* the current line, and a typed range needs no map:
	*:15,40bg lvi-send*. The text is the live buffer, so an unsaved line still
	runs. *lvi-send watch* asks for a command and runs it in that pane on every
	*w*, which is a test suite on save with no file watcher; it arms *on write
	lvi-send hook* and takes it back down with *on!* (see *on*), leaving the other
	hooks on the event alone. With one other pane in the session, that pane is the
	target and there is nothing to configure. tmux is the backend that ships.

	```
	map gs :set opfunc=lvi-send<CR>g@
	map \\xw :silent !lvi-send watch<CR>
	```

The lines above are the happy path. *contrib/lvirc.sample.vim* has the full annotated
set -- every binding, theme, and variant -- and each tool's *-h* (or
*contrib/README.md*) explains what it does and how it works.

# ENVIRONMENT

*LVIRC*, *XDG_CONFIG_HOME*
	Locate the rc file (see *CONFIGURATION*).

*LVI_WID*, *LVI_SOCK*, *LVI_BUFFER*
	The current view's id, socket path, and *wbuf* scratch path, exported to
	child processes (static for the life of the view). *LVI_BUFFER* names where
	*:wbuf* snapshots the live buffer for a *silent !* tool to read (see
	*Shelling out* under *EX COMMANDS*).

*LVI_BUSY*
	A token set for every child lvi waits on (*!*, *sh*, a filter, a
	*register* backend, completion) and kept, for as long as it waits, in the
	*.busy* file beside the socket; absent from the detached spawns (*bg*,
	*on* hooks, the *g@* operator). *lvi -w* reads both: aimed at its own
	view (*LVI_SOCK*) with its token still in that file after two seconds,
	it is a child the view is blocked on, so it fails with an error instead
	of hanging, and leaves the reason for the status line. A *bg* child, or
	a worker a *!* child left running, waits as long as it takes.

*LVI_QUICKFIX*
	The _errorfile_ given with *-q*, exported for the *ready* hook to load (see
	*-q*). Unset when *-q* was not given.

*LVI_FILE*, *LVI_LINE*, *LVI_COL*, *LVI_TOP*, *LVI_CWORD*
	The cursor's world -- current file path, 1-based line and byte column,
	viewport top line (*LVI_TOP*, for *on scroll*), and the word under the
	cursor -- refreshed into the environment before every shell-out (*:!*
	commands and *:on* hooks). A command can read them inline with no wrapper,
	and a POSIX shell slices them further, e.g.
	*:!ctags* _--_ *"${LVI_FILE%/\*}"* for the directory or *"${LVI_FILE##\*/}"*
	for the basename. *LVI_CWORD* uses the same word definition as *w*/*b*/*e*
	and is empty when the cursor is not on a word character.

*LVI_FLAGS*
	The buffer's state as the same flags field *ls* prints for it: *%* current,
	*+* modified, *s* scratch, *=* readonly, blank in the slot of each attribute
	that is off. One variable rather than one per attribute, and one format to
	learn for the listing and the environment both. Mostly it tells a hook a
	throwaway view from a file, which no other variable does: a *bufenter* linter
	or repaint should not act on a man page or the command window, and *set
	scratch* is user-facing, so a scratch buffer may well have a real path. The slots are blank-padded, so test one with a glob and not for
	equality:

	```
	case $LVI_FLAGS in *s*) exit 0 ;; esac
	```

*LVI_BUFS*
	The buffer list as *ls* prints it, one buffer per line. A child gets it without
	asking, which matters for a tool holding the terminal under *:silent !*: the
	event loop is frozen, so it cannot read *ls* back over the socket, and nothing
	can renumber the buffers while it holds the tty, so an index read off the
	snapshot is still valid when it sends *b* _N_. *contrib/lvi-buf* is that tool.

*LVI_MAPS*
	The keymap as *map* prints it, one _lhs_<TAB>_rhs_ binding per line; empty
	when nothing is bound. Handed over for the same reason as *LVI_BUFS*: a
	picker over your own bindings holds the terminal, so it cannot ask for
	*map* over the socket. Rows are in *map*'s own notation, so a child can
	hand an _lhs_ back to *normal*. *contrib/lvi-cmd* is that tool.

*LVI_REV*, *LVI_LINEMAP*, *LVI_LINEMAP_BASE*
	The line journal, for a tool holding stored line numbers (a quickfix list, a
	search, a linter's findings). Every edit above a stored line invalidates it,
	and only the editor can see the edit. *LVI_REV* is the stamp to record beside
	the data, as _buffer_._revision_. *LVI_LINEMAP* is the log of the splices
	that have moved lines since, one _rev_ _start_ _ndel_ _nins_ per line, oldest
	first: a splice that replaced _ndel_ lines at _start_ with _nins_ new ones.
	Replay the entries whose _rev_ is past your stamp, in order, and a stored line
	_L_ moves to _L_ + (_nins_ - _ndel_) when _L_ >= _start_ + _ndel_; a line
	inside the replaced region is gone.
	A one-for-one splice moves nothing and is never logged, so ordinary typing
	adds no entries.

	The log is bounded. *LVI_LINEMAP_BASE* is the oldest stamp it can still
	answer: when your stamp is below it, or names a different buffer, the history
	you need has been dropped and the honest move is to re-run whatever produced
	the data rather than to guess. Handed over in the environment for the reason
	*LVI_BUFS* is, with one addition: a tool bound to *:!* freezes the event loop,
	and where a stale line number is merely wrong, a socket read that never
	returns would hang the editor.

*LVI_EVENT*
	The event name (*change*, *write*, ...) while an *:on* hook's command runs;
	empty for every other child (*:bg*, *:!*, *g@*). Lets one tool serve both
	surfaces: quiet about a shortfall when re-fired by a hook, loud when you
	asked by hand.

*LVI_INPUT*
	The line typed at a *:prompt*, while the command that prompt is running
	runs; empty for every other child. The command names it (*"$LVI_INPUT"*);
	the text is never part of the command line lvi parsed.

*LVI_MARKS*
	Every mark set in the current buffer, one per line as _mark_ _line_ _col_
	(both 1-based, _col_ in bytes), while a *textobj* or *motion* command runs;
	empty for every other child. The editor is blocked on those commands, so
	they cannot ask for *:marks* over the socket. Uppercase marks owned by an
	*on markset* tool are not in it.

*LVI_COMPL_TOKEN*, *LVI_COMPL_LINE*, *LVI_COMPL_DIR*, *LVI_COMPL_KIND*
	The completion context, set only for the *on complete* command (see
	*Ctrl-N*, *Ctrl-P* and *Ctrl-X*_c_ above). *LVI_COMPL_TOKEN* is the
	non-blank run before the cursor, which the completer's stdout REPLACES
	whole -- so a completer that narrows the token to part of itself has to
	put the rest back. *LVI_COMPL_LINE* is the line up to the cursor, for
	classifying by context. The last two are independent hints, either of
	which a completer may ignore: *LVI_COMPL_DIR* is *prev* or *next* (which
	way to cycle), *LVI_COMPL_KIND* one char naming a forced source, empty
	when the completer should classify the token itself. Every open buffer's text
	arrives on stdin, current buffer first.

*XDG_RUNTIME_DIR*, *TMPDIR*
	Preferred locations for the socket directory (else _/tmp_).

*LVI_HL_BACKEND*, *LVI_HL_MAXBYTES*, *BAT_THEME*, *LVI_PICKER*, ...
	Knobs for the _contrib_ tools; each script's header comment documents its
	own. See *contrib/README.md*.

# FILES

_~/.lvirc_, _$XDG_CONFIG_HOME/lvi/lvirc_
	The rc file.

_$XDG_RUNTIME_DIR/lvi-$uid/$wid_
	A view's control socket.

_file.lvi~_
	Transient safety copy of the new text during a write (see *w*). Present
	only while a write is in flight -- or after one that failed part-way, in
	which case it holds the complete text the write intended.

_file.lvi-recover_
	Crash salvage: if the editor dies from an internal error, every modified
	buffer is dumped beside its file (nameless buffers land beside the socket)
	and the paths are reported on stderr.

# EXIT STATUS

In client mode (*-w*), the exit status is non-zero if any sent command failed.

# SEE ALSO

*ex*(1), *vi*(1), *scdoc*(5)

# AUTHORS

Maintained by Seth House. lvi is a personal project exploring vi as a socket-
driven, composable Unix tool.
