# lvi-shell.sh -- shell functions that drive a running lvi; source from your rc.
#
# The inverse of the contrib pickers: instead of lvi running a tool that phones
# home over the socket, YOUR SHELL is the tool. Source this file from your
# shell's rc (zsh/bash/mksh -- it uses hyphenated function names and `local`,
# so not strict POSIX sh, and not ksh93, which lacks `local`):
#
#     . /path/to/lvi/contrib/lvi-shell.sh
#
# and every path argument gets your shell's own completion, history, and
# expansion -- the plain-autocompletion answer to wishing :w had <Tab>.
#
#   lvi-saveas [-f] PATH   write the buffer as PATH (-f forces, i.e. :w!)
#   lvi-e FILE             open FILE in the running view
#   lvi-r FILE             read FILE into the buffer after the cursor line
#   lvi-mv DST             move/rename the file AND the buffer in one command
#   lvi-rm [-f]            delete the file and drop the buffer
#   lvi-sudow              write the current file through sudo
#   lvi-help               the cheat sheet, with recipes
#
# lvi-mv, lvi-rm and lvi-sudow exist because each is a sequence with an
# ordering you have to know, and getting it wrong is quiet rather than loud:
#
#   - lvi-mv moves the file, then repoints the BUFFER at the new name with
#     `:f` -- which renames without writing, so unsaved edits stay unsaved and
#     stay yours. Skip the repoint and the buffer still holds the old path,
#     where the next bare :w silently recreates the file you just moved.
#
#   - lvi-rm always sends `bd!`, never `bd`. You just deleted the file;
#     refusing to drop the buffer over unsaved changes would be refusing to
#     finish the job. Its -f is rm's, not lvi's.
#
#   - lvi-sudow runs `sudo -v` at YOUR prompt first, so the password is asked
#     for here where you are typing, then queues `:w !sudo tee` (which pipes
#     the buffer to a command that runs as root) with `:e!` chained BEHIND it,
#     so a failed write cannot reload the file and discard the edits you were
#     saving. `:w !cmd` needs the terminal, which this shell has, so it is the
#     one command here that runs only when you exit back to lvi.
#
# Where they work, and how they behave there:
#
#   - Inside the editor's own :sh (or any :! child): LVI_WID is set and picks the
#     view. The editor is waiting for this shell but still answers, so commands
#     run at once and you see the real response ("...12L, 264B written", or the
#     refusal).
#
#   - Any other terminal: LVI_WID is unset; the command goes to the sole
#     running view (`lvi -w auto`). With several views running, auto refuses --
#     run it from the target view's own :sh instead.
#
# Your `cd` in here is process-local: it cannot move lvi's cwd, and nothing in
# this file can read it back afterwards either. So paths get absolutized on
# both sides, against different directories. A path you TYPE is resolved
# against this shell -- you meant where you are standing. The file the view is
# editing is resolved against LVI_CWD, lvi's own directory, because `:path`
# answers with the path AS OPENED and `lvi doc.txt` makes that `doc.txt`: resolving it
# where you have cd'd to would name a different file, or someone else's.
#
# Paths are absolutized before sending (your cd's don't move lvi's cwd) and
# lvi's expansion metacharacters are escaped (your shell already expanded ~
# and $VAR at the prompt; the name must land in lvi verbatim, not expand
# twice).
#
# Sourcing this file also TAGS THE PROMPT of any interactive shell running
# under an lvi view -- `(lvi foo.txt) $` -- because it is easy to forget you
# are in one. The name in it is the file you had open on the way in. Restyle or
# disable with LVI_PS1_TAG (set it empty to disable). A prompt framework that rebuilds PS1 every cycle
# (starship, powerlevel10k) will clobber the tag; key a segment on $LVI_WID
# there instead, e.g. starship:
#
#     [env_var.LVI_WID]
#     format = '[lvi ](bold yellow)'
#
# Sourcing it also prints a one-line banner on entering a shell-out, saying that
# `lvi-help` exists. Set LVI_SHELL_BANNER empty to silence it.
#
# Config: LVI (the client binary; default `lvi`); LVI_PS1_TAG (prompt marker;
# default `(lvi FILE) `, empty disables); LVI_SHELL_BANNER (empty disables the
# shell-out banner). LVI_CWD and LVI_CWD_WID are SET by this file rather than
# read as config -- lvi's own directory and the view it belongs to, captured at
# source time -- so an inherited pair survives a nested shell but not a nested
# editor.

# lvi's working directory, captured while we still know it. A shell-out
# inherits it, so at SOURCE time -- your rc, before you have had the chance to
# cd -- $PWD is lvi's. That is the only chance: cd here is process-local, and
# lvi has no command that reports its directory. Exported, so a nested shell keeps lvi's
# directory rather than re-capturing its parent's cd.
#
# Stamped with the wid it was captured for, because inherited and right are not
# the same thing. A nested SHELL is still the same view, and must keep the
# value. A nested EDITOR is not: `lvi other.txt` from a shell-out you had cd'd
# in has its own cwd and its own wid, and the inherited LVI_CWD would resolve
# ITS $LVI_FILE against the outer editor's directory -- the wrong-file
# resolution this variable exists to prevent, one level down. Different wid,
# re-capture. An LVI_CWD with no stamp came from somewhere other than this file
# (core, should it ever export one) and is left alone.
if [ -n "$LVI_WID" ]; then
  if [ -z "$LVI_CWD" ] ||
     { [ -n "$LVI_CWD_WID" ] && [ "$LVI_CWD_WID" != "$LVI_WID" ]; }; then
    LVI_CWD=$PWD
    LVI_CWD_WID=$LVI_WID
  fi
  export LVI_CWD LVI_CWD_WID
fi

# Tag the prompt when this shell lives under an lvi view (see header). The
# ${VAR-default} form (no colon) is deliberate: set-but-empty LVI_PS1_TAG
# disables the tag, unset gets the default. LVI_PS1_TAGGED guards a re-source
# from stacking tags; it is not exported, so a nested shell tags itself anew.
case $- in *i*)
  if [ -n "$LVI_WID" ] && [ -z "$LVI_PS1_TAGGED" ]; then
    LVI_PS1_TAGGED=1
    PS1="${LVI_PS1_TAG-(lvi${LVI_FILE:+ ${LVI_FILE##*/}}) }$PS1"
    # Once per shell, on the way in, say there is a help command. ${VAR-x} (no
    # colon) so a set-but-empty LVI_SHELL_BANNER disables it, as LVI_PS1_TAG does.
    if [ -n "${LVI_SHELL_BANNER-x}" ]; then
      cat >&2 <<'LVI_BANNER'
lvi: this shell can drive the editor behind it;  lvi-help  lists the commands.
LVI_BANNER
    fi
  fi ;;
esac

# Absolutize one path argument for splicing into an ex command, emitted in the
# literal `-- NAME` spelling (no shell expansion, so nothing to escape).
lvi__path() {
  case $1 in /*) ;; *) set -- "$PWD/$1" ;; esac
  printf -- '-- %s\n' "$1"
}

# Send one ex command and show what lvi says.
lvi__send() { "${LVI:-lvi}" -w "${LVI_WID:-auto}" -- "$1"; }

lvi-saveas() {
  local force=
  [ "$1" = -f ] && { force='!'; shift; }
  [ $# -eq 1 ] || { echo "usage: lvi-saveas [-f] PATH" >&2; return 2; }
  lvi__send "w$force $(lvi__path "$1")"
}

lvi-e() {
  [ $# -eq 1 ] || { echo "usage: lvi-e FILE" >&2; return 2; }
  lvi__send "e $(lvi__path "$1")"
}

lvi-r() {
  [ $# -eq 1 ] || { echo "usage: lvi-r FILE" >&2; return 2; }
  lvi__send "r $(lvi__path "$1")"
}

# The file the view is editing. Empty means a buffer with no name (a scratch
# view, `lvi` with no file), which none of the callers below can act on.
#
# Asked of the view every time, not read from $LVI_FILE: that is the file you had
# open when this shell started, and lvi-e or lvi-mv may have changed it since.
# `:path` is the machine-readable spelling of `:f`, exactly the path and nothing
# else.
lvi__file() {
  local f
  f=$("${LVI:-lvi}" -w "${LVI_WID:-auto}" -- path) || return 1
  if [ -z "$f" ]; then
    echo "${1:-lvi}: the buffer has no file name" >&2
    return 1
  fi
  # Resolve against LVI_CWD, never this shell's -- see the header. Outside a
  # shell-out there is no LVI_CWD to resolve against, and guessing is how you
  # delete the wrong file, so a relative path is refused rather than resolved.
  # `raw` (a second argument) skips all of that, for the one caller that hands
  # the name straight back to the EDITOR's shell, where relative is correct.
  case $f in
    /*) ;;
    *)  if [ "$2" = raw ]; then :                  # caller hands it back to lvi
        elif [ -n "$LVI_CWD" ]; then f=$LVI_CWD/$f
        else
          echo "${1:-lvi}: lvi opened '$f' by a relative path, and only its own" \
               ":sh knows what it is relative to -- run this from there" >&2
          return 1
        fi ;;
  esac
  printf '%s\n' "$f"
}

# Move or rename the file and the buffer together. DST may be a directory, as
# mv's may. The repoint is `:f`, not `:w`: renaming a buffer should not decide
# to save it, and if you are mid-edit the write would be one you did not ask
# for.
lvi-mv() {
  [ $# -eq 1 ] || { echo "usage: lvi-mv DST" >&2; return 2; }
  local src dst
  src=$(lvi__file lvi-mv) || return 1
  dst=$1
  [ -d "$dst" ] && dst="${dst%/}/${src##*/}"
  mv -- "$src" "$dst" || return 1
  lvi__send "f $(lvi__path "$dst")"
}

# Delete the file and drop the buffer. `bd!` unconditionally: the file is gone
# by the time it runs, so the unsaved changes it would refuse over have nothing
# left to be saved to. -f is rm's (a write-protected file, a missing one), not
# lvi's.
lvi-rm() {
  local rmflag=
  [ "$1" = -f ] && { rmflag=-f; shift; }
  [ $# -eq 0 ] || { echo "usage: lvi-rm [-f]" >&2; return 2; }
  local src
  src=$(lvi__file lvi-rm) || return 1
  rm $rmflag -- "$src" || return 1
  lvi__send 'bd!'
}

# Write the current file as root, for when you opened it without sudo. `:w
# !cmd` pipes the buffer to a command's stdin, so tee writing as root needs no
# temp file of ours; `$LVI_FILE` is left for the EDITOR's shell to expand, so
# the name never passes through our quoting. `:e!` then re-reads it -- the pipe
# is opaque, so lvi cannot know its own file was written and would otherwise
# hold a stale conflict stamp and a modified flag.
#
# `sudo -v` runs first so the password is asked for at your prompt, on this
# terminal, rather than on the editor's screen once you exit. Both commands are
# sent detached: from a shell-out, a send that waited would be waiting for the
# terminal this shell has, and lvi refuses that.
lvi-sudow() {
  [ $# -eq 0 ] || { echo "usage: lvi-sudow" >&2; return 2; }
  lvi__file lvi-sudow raw > /dev/null || return 1   # only: does it have a name
  sudo -v || return 1
  local wid=${LVI_WID:-auto}
  # ONE queued command, with the reload chained inside the editor's own shell
  # rather than queued beside it. Two separate sends would both run whatever
  # happened, and `:e!` after a FAILED write re-reads the file and throws your
  # unsaved edits away -- exactly the work you were trying to save, gone with no
  # undo (:e! builds a new buffer). Chained, the reload happens only if tee did.
  #
  # So the buffer's own modified flag is the receipt: [+] gone means it was
  # written, [+] still there means it was not.
  "${LVI:-lvi}" -w "$wid" -d -- \
    'w !sudo tee -- "$LVI_FILE" > /dev/null && "${LVI:-lvi}" -w "$LVI_WID" -d -- e! < /dev/null' &&
    if [ -n "$LVI_WID" ]; then
      echo "lvi-sudow: queued -- writes when you exit to lvi" >&2
    else
      echo "lvi-sudow: sent -- tee runs on the editor's terminal" >&2
    fi
}

lvi-help() {
  cat <<'LVI_HELP'
lvi shell commands. These drive the lvi view you are inside -- or, outside a
shell-out, the one running view. They run at once, except lvi-sudow, which runs
when you exit back to lvi because it needs the terminal.

  lvi-e FILE           open FILE in the view
  lvi-r FILE           read FILE into the buffer after the cursor line
  lvi-saveas [-f] P    write the buffer as P and keep editing it there
  lvi-mv DST           move or rename the file and the buffer together
  lvi-rm [-f]          delete the file and drop the buffer, saved or not
  lvi-sudow            write the current file as root ([+] gone = it worked)
  lvi-help             this

Recipes

  rename what you are editing       lvi-mv notes-2026.md
  move it somewhere else            lvi-mv ~/archive/
  throw it away and start clean     lvi-rm
  save it as root                   lvi-sudow
  anything else, by hand            lvi -w "$LVI_WID" -- 'set wrap'

Two things that bite

  Quote an ex command in SINGLE quotes. A `!` inside double quotes is history
  expansion, so `"bd!"` strands your prompt at `dquote>` instead of reaching
  lvi.

  Your `cd` in here is yours alone; it never moves lvi. So a path you type is
  resolved where you are standing, and the file lvi is editing is resolved
  where lvi is standing.
LVI_HELP
}
