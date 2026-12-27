--- editor.lua -- the driver: view state + the poll loop that drives rendering,
--- the normal-mode coroutine interpreter, and the control socket.
---
--- Keyboard bytes are appended to ed.inject and the interpreter coroutine
--- (normal.lua) is resumed to consume them; it parks (yields) between keys via
--- getkey, so the poll loop is free to service the socket while a multi-key
--- command is half-typed. The ':' prompt and socket both still run ex.dispatch,
--- so a command behaves identically on every surface.

local bit    = require("bit")
local sys    = require("sys")
local path   = require("path")
local proto  = require("proto")
local buffer = require("buffer")
local render = require("render")
local term   = require("term")
local ex     = require("ex")
local normal = require("normal")
local disp   = require("disp")
local bufs   = require("bufs")
local fold   = require("fold")
local view   = require("view")
local config = require("config")

local M = {}

-- ---- the editor state object --------------------------------------------------
-- new_ed() is the ONE place an ed field is born: every module (and every test)
-- builds on this, so nothing downstream needs a lazy `ed.x = ed.x or {}`
-- default -- if a field is missing, that is a bug here, not something to paper
-- over at the use site. Add a field to this registry, with its comment, or not
-- at all.
--
-- Not listed (injected by run(), and only there):
--   * wid, sock_path, buffer_scratch     -- the view's socket identity
--   * interp                             -- the normal-mode coroutine
--   * export_context, spawn_bg, fire_event, stamp, file_changed, splice_hook
--   * reg_read, reg_write                -- command-backed register I/O (no tty)
--   * suspend, with_tty, shell, suspend_self, complete_run  -- tty capabilities,
--     ABSENT headless; ex feature-detects them (`if ed.shell then ...`)
--   * read_line                          -- the keyboard capability, injected by
--     normal.loop (the only scope it is callable from; see there)
function M.new_ed()
  local ed = {
    -- lifecycle
    running = true,           -- the poll loop spins while true (:q flips it)
    exit_code = nil,          -- process exit status (:cq sets non-zero)

    -- modes and transient UI
    mode = "normal",          -- "normal" | "insert" | "command" (the ':' prompt)
    cmdline = "",             -- ':' prompt accumulator
    message = nil,            -- one-line message shown in the status line
    message_hl = nil,         -- highlight group for it ("Error" via :msge); nil = plain
    status = {},              -- named status segments (:status), render-sorted
    force_clear = false,      -- next paint clears the screen first (Ctrl-L, resize)

    -- geometry (re-read from the tty every wakeup; these are headless defaults)
    rows = 24, cols = 80,

    -- the input funnel (see normal.lua's header)
    inject = {},              -- pending raw key bytes; the single input queue
    inject_deferred = nil,    -- socket keys held until a command boundary
    at_boundary = true,       -- interpreter parked BETWEEN commands (safe to feed)
    pending = {},             -- map-RHS bytes, consumed unmapped (non-recursive)
    key_budget = nil,         -- per-pump replay cap (set by pump; recursive-macro brake)
    keylog = {},              -- keys of the current command (feeds last_change)
    recording = nil,          -- register name while `q` records, else nil
    macro_buf = nil,          -- keys captured while recording
    last_change = nil,        -- keylog of the last buffer-changing command (for .)
    last_find = nil,          -- last f/t/F/T target (for ; and ,)
    last_macro = nil,         -- last @-run register (for @@)
    last_subst = nil,         -- last delegated :s command tail, for normal-mode & (repeat substitute)
    want_col = 0,             -- sticky column j/k aim at: 0-based DISPLAY col, math.huge == $ (see normal.lua)
    -- Autoindent bookkeeping. Esc trims a line left holding only its autoindent,
    -- so the editor has to know which leading blanks it inserted itself; a
    -- blanks-only regex would take blanks the user typed with them.
    ai_text = "",             -- the autoindent lvi put on the line being inserted into
    last_insert = nil,        -- text of the last completed insert (POSIX input-mode NUL)

    -- shared editing state
    regs = {},                -- registers a-z + unnamed '"'
    reg_backends = {},        -- :register NAME -> { read = cmd, write = cmd } (clipboard etc.)
    cmdhist = {},             -- submitted ex-command lines (oldest first); Ctrl-P/N + the command window
    prompthist = {},          -- prompt string -> submitted lines, for :prompt and prompting :motion keys (Ctrl-P/N)
    maps = {},                -- :map LHS -> RHS (byte strings)
    hooks = {},               -- :on event -> { cmd, ... }
    textobj_cmds = {},        -- :textobj KEY -> CMD (custom objects; see ex.textobj_range)
    motion_cmds = {},         -- :motion KEY -> {cmd, prompt} (external motions; see ex.motion_target)
    cmdchar = ":",            -- the character the command line prompts with (a :motion key borrows it)
    change_pending = false,   -- a keyboard edit awaits its debounced change hook
    event_mark = false,       -- transient: the A-Z char while a markset/markjump hook fires (-> $LVI_MARK)
    event_name = false,       -- transient: the event name while a hook fires (-> $LVI_EVENT)
    prompt_input = false,     -- transient: the line typed at a `:prompt` while its command runs (-> $LVI_INPUT)
    source_depth = 0,         -- :source nesting, capped to break mutual includes
    -- fmtprg seeds from $LVI_FMT (startup default) but is live-settable via
    -- :set, the surface an env var can't reach in a running editor.
    opts = { wrap = true, linebreak = false, tabstop = 8, shiftwidth = 8, expandtab = false, autoindent = false,
             foldenable = true, gutter = "", fmtprg = os.getenv("LVI_FMT") or "fmt", operatorfunc = "" },
    -- :hi group -> SGR params (theme; survives :nohl). Un-themed groups draw
    -- plain; SpecialKey is the one seeded default, because a caret-notated
    -- control byte (^J) must not read as a typed '^' and 'J' (see disp.lua).
    -- `:hi SpecialKey NONE` drops it.
    hlstyles = { SpecialKey = "36" },
    hlpri = {},               -- :hi group -> z-order

    -- per-buffer view state (bufs saves/loads these on every switch)
    buf = nil,                -- current buffer object (set by bufs.init)
    cx = 1, cy = 1,           -- cursor (byte col, line)
    top = 1, topsub = 0,      -- viewport top (line, wrapped sub-row)
    leftcol = 0,              -- horizontal scroll (nowrap)
    marks = {},               -- mark char -> {line, col}
    uline = nil,              -- U (restore-line): the line the cursor last settled on
    usaved = nil,             -- U (restore-line): that line's text at settle time
    highlights = {},          -- :hl group -> ranges (transient overlay)
    gutters = {},             -- :gutter column -> line -> {ch, group} (left-margin marks)
    folds = {},               -- { {s,e,open}, ... } view overlay (see fold.lua)
    jumps = { list = {}, idx = 1 },  -- Ctrl-O/Ctrl-I jumplist
    changes = { list = {}, idx = 1 },  -- g;/g, changelist (fed by keyboard edits)

    -- the buffer list (bufs.init populates)
    buffers = nil, bufidx = nil, altbuf = nil,

    -- blocking spawns (see M.blocking)
    busy_n = 0,               -- how many so far; numbers the LVI_BUSY token
  }
  -- Run fn as a spawn this view waits on (see M.blocking). Bound here rather
  -- than in run() so the ex-layer spawn sites call it unconditionally; without
  -- a sock_path (a test ed) it is a plain call.
  ed.blocking = function(fn) return M.blocking(ed, fn) end
  return ed
end

-- ---- blocking spawns and the busy marker ------------------------------------
-- Every child the view WAITS on (`:!`, `:sh`, a filter, a register backend,
-- completion, a textobj/motion backend) runs inside blocking(). While it runs
-- the view cannot answer its socket, so a child that calls back with `lvi -w`
-- and waits for the reply deadlocks the editor for good -- a mis-bound map, or
-- a `:bg` tool seeded under `:silent !`. The editor is the one party that knows
-- precisely when it is blocked, so it says so where the client can see: a token
-- in the child's environment ($LVI_BUSY) and the same token in the `.busy`
-- sidecar beside the socket (path.busy), removed when the child returns. The
-- client (client.lua) reads "my token is still in the file" as the deadlock
-- and refuses. A detached worker the child left behind carries the token too,
-- but by the time it calls back the file has moved on, so it is let through.
-- The token is per view and per spawn (wid.n), so a nested editor or a stale
-- environment can never match by accident.
--
-- A refused client's stderr is gone under `:silent !`, so it leaves its reason
-- in the file after the token line; blocking() reads it back and shows it on
-- the status line. No socket is involved on either side, on purpose: a frozen
-- view's listen backlog may be full, and a connect to it would block.
--
-- An env marker alone (the first cut: LVI_BG=1 on detached spawns, and a
-- timed-out handshake meant deadlock) could not tell a worker from a hang,
-- needed every blocking site to remember NOT to set it, and ran after the
-- connect the full backlog blocks. The file is owned by the party that knows.
function M.blocking(ed, fn)
  if not ed.sock_path then return fn() end           -- a test ed: no view identity
  ed.busy_n = ed.busy_n + 1
  local tok = (ed.wid or "ed") .. "." .. ed.busy_n
  local busy = path.busy(ed.sock_path)
  local f = io.open(busy, "w")
  if f then f:write(tok, "\n"); f:close() end
  sys.setenv("LVI_BUSY", tok)
  local res = { pcall(fn) }
  sys.setenv("LVI_BUSY", "")
  f = io.open(busy, "r")
  if f then
    f:read("*l")                                     -- the token
    local note = f:read("*l")                        -- a refused child's reason, if any
    f:close()
    if note and note ~= "" then ed.message = note; ed.message_hl = "Error" end
  end
  os.remove(busy)
  if not res[1] then error(res[2], 0) end
  return unpack(res, 2)
end

-- Resume the interpreter coroutine so it consumes whatever is queued in
-- ed.inject (keyboard bytes, or keys pushed by ':normal'/'.'). It parks again
-- when the queue drains or a command needs more input.
--
-- The key budget is the runaway backstop: a self-referencing macro (@a whose
-- register text is "@a") re-fills ed.inject on every replay, so the coroutine
-- would consume keys forever and pump would never return -- with the poll loop
-- dead, even Ctrl-C is just an unread byte, and the only exit is SIGKILL. The
-- interpreter decrements ed.key_budget per key and yields when it hits zero;
-- we then clear both queues and say why. No legitimate burst comes close (the
-- budget resets on every pump, i.e. per keyboard/socket event).
local KEY_BUDGET = 100000
local function pump(ed)
  ed.key_budget = KEY_BUDGET
  local ok, err = coroutine.resume(ed.interp)
  if not ok then error("interpreter: " .. tostring(err)) end
  if ed.key_budget <= 0 then
    ed.inject, ed.pending = {}, {}
    ed.message = "runaway key replay aborted (recursive macro?)"
  end
end

-- ---- connection state -------------------------------------------------------
-- Responses are buffered per connection and drained as poll() reports the fd
-- writable, so a client that stops reading (suspended, wedged) can never park
-- the whole editor inside a blocking write -- the failure the old direct
-- sys.write had once the socket buffer filled. outbuf/outoff advance lazily;
-- both reset when fully drained.
local function new_conn(fd) return { fd = fd, inbuf = "", next_id = 1, outbuf = "", outoff = 0 } end

-- Cap on UNDRAINED response bytes: past this the client is not reading its
-- replies (a broken tool), and we drop it rather than hold its output forever.
local OUTBUF_MAX = 32 * 1024 * 1024

-- Push what we can of c.outbuf; returns false when the connection is dead
-- (write error) or hopeless (cap exceeded while unwritable).
local function conn_flush(c)
  while c.outoff < #c.outbuf do
    local w = sys.write1(c.fd, c.outbuf, c.outoff)
    if not w then return false end            -- real write error: drop
    if w == 0 then break end                  -- would block: wait for POLLOUT
    c.outoff = c.outoff + w
  end
  if c.outoff >= #c.outbuf then c.outbuf, c.outoff = "", 0 end
  return (#c.outbuf - c.outoff) <= OUTBUF_MAX
end

-- Process one socket command line: dispatch it and drive any ':normal' keys it
-- queued (so a following command in the same batch sees the result). Split out
-- so the poll loop and tests share it. It deliberately does NOT touch
-- ed.change_pending: socket-sourced edits must never schedule a `change` hook,
-- or a hook's own edits (which come back over the socket) would retrigger it and
-- loop. Only keyboard input schedules a fire, via note_keyboard_change.
--
-- Boundary discipline: the interpreter is only safe to feed when it is parked
-- BETWEEN commands (ed.at_boundary, set by normal.lua; nil in headless tests ==
-- safe). Parked mid-command -- the user has typed `d` and a hook fires -- keys
-- pumped now would be consumed as that d's motion; parked in insert they would
-- land as text. So mid-command we (a) skip the undo checkpoint (closing the
-- open group would split the user's insert into two undo units) and (b) defer
-- injected keys to ed.inject_deferred, which flush_deferred replays the moment
-- the interpreter is back between commands.
local function handle_socket_command(ed, line)
  local safe = ed.at_boundary ~= false
  if safe then ed.buf:undo_checkpoint() end -- each socket command is its own undo unit
  local oy, ox = ed.cy, ed.cx
  local payload, status = ex.dispatch(ed, line)
  -- A socket command that MOVED the cursor restates the sticky column, so a tool
  -- jumping the user elsewhere (lvi-search, lvi-list) doesn't leave the next j/k
  -- aiming at a column chosen before the jump. Before the pump, so any :normal
  -- keys the command queued still fall to normal.lua's own rule.
  if ed.cy ~= oy or ed.cx ~= ox then normal.set_want_col(ed) end
  if #ed.inject > 0 then
    if safe then
      pump(ed)
    else
      ed.inject_deferred = ed.inject_deferred or {}
      for i = 1, #ed.inject do ed.inject_deferred[#ed.inject_deferred + 1] = ed.inject[i] end
      ed.inject = {}
    end
  end
  return payload, status
end
M.handle_socket_command = handle_socket_command

-- Replay keys that arrived over the socket while the interpreter was parked
-- mid-command, now that it is back at a boundary. Called by the poll loop after
-- keyboard input (the only thing that can complete the pending command).
local function flush_deferred(ed)
  if ed.at_boundary ~= false and ed.inject_deferred and #ed.inject_deferred > 0 then
    for i = 1, #ed.inject_deferred do ed.inject[#ed.inject + 1] = ed.inject_deferred[i] end
    ed.inject_deferred = nil
    pump(ed)
  end
end
M.flush_deferred = flush_deferred

-- A request line has no length framing (commands are single ex lines), so a
-- client that streams bytes with no newline would grow c.inbuf without bound.
-- Big is legitimate -- a highlighter's :hl for a huge file is one long line --
-- so the cap is a runaway backstop, not a budget.
local INBUF_MAX = 16 * 1024 * 1024

-- Returns false when the connection should be dropped (runaway input, write
-- error, or a client drowning in unread responses).
--
-- Request grammar (see proto.lua's header): bare newline-delimited command
-- lines, always. A "%hello 1" line upgrades the connection: from then on a
-- "%cmd <N>" line is followed by N raw bytes carrying one command that may
-- contain newlines (c.need tracks a body in flight across reads). The upgrade
-- is per-connection and opt-in, so old clients -- and any line that happens
-- to start with '%' as an ex range -- keep their exact meaning.
local function feed_conn(ed, c, data)
  local function respond(payload, status)
    local id = c.next_id
    c.next_id = id + 1
    c.outbuf = c.outbuf .. proto.response(id, payload, status)
  end
  c.inbuf = c.inbuf .. data
  while true do
    if c.need then                                   -- inside a framed body
      if #c.inbuf < c.need then break end
      local body = c.inbuf:sub(1, c.need)
      c.inbuf = c.inbuf:sub(c.need + 1)
      c.need = nil
      respond(handle_socket_command(ed, body))
    else
      local line, rest = c.inbuf:match("^(.-)\n(.*)$")
      if not line then break end
      c.inbuf = rest
      local n = c.framed and tonumber(line:match("^%%cmd (%d+)$"))
      if n then
        if n > INBUF_MAX then return false end       -- refuse an absurd body
        c.need = n
      elseif line == "%hello 1" then
        c.framed = true
        respond("lvi 1", "ok")                       -- non-empty == "I speak framed"
      else
        respond(handle_socket_command(ed, line))
      end
    end
  end
  -- Opportunistic drain: the common case (a reading client) completes here,
  -- keeping reply latency at one write; leftovers wait for POLLOUT.
  if not conn_flush(c) then return false end
  return #c.inbuf <= INBUF_MAX
end
M.feed_conn, M.new_conn = feed_conn, new_conn  -- exported for the protocol tests

-- ---- change hooks (`:on change`) --------------------------------------------
local IDLE_MS = 150 -- debounce: fire change hooks this long after the last key

-- Called after a KEYBOARD pump: if it changed the buffer (a mutation bumps
-- buf.rev; :e/:bn swaps the buffer object), arm the `change` hooks. Attributing
-- to the keyboard is what keeps a hook's socket-driven edits from looping.
-- Also stamp the `.` mark (last-change position, vi's `` `. ``) so `` `. `` / `'.`
-- jump back to where you last typed -- but only on a same-buffer rev bump (a real
-- edit), not on the object swap of a buffer switch. This is the ONLY safe place
-- to set it: an `on change` hook can fire mid-insert (you paused typing), where
-- an injected `m.` would land as literal text; here it runs in the driver,
-- mode-agnostic. Marks are per-buffer (bufs swaps ed.marks), so it lands in the
-- edited buffer's set.
function M.note_keyboard_change(ed, prev_buf, prev_rev)
  if ed.buf ~= prev_buf or ed.buf.rev ~= prev_rev then
    ed.change_pending = true
    if ed.buf == prev_buf then
      ed.marks["."] = { ed.cy, ed.cx }
      -- The `.` mark is the head of the changelist: same edit-attribution point,
      -- same store shape as the jumplist (dedup by line, so a burst of typing on
      -- one line collapses to a single g;/g, stop). record_pos resets idx to the
      -- edge, so the next g; lands on this change.
      normal.record_pos(ed.changes, ed.cy, ed.cx)
    end
  end
end

-- Write the `<socket>.file` sidecar: the path (or display name) of the buffer
-- this view is editing, for `lvi -l`'s file column. Best-effort -- a failed
-- write just leaves the column stale/empty -- and reaped with every other
-- sidecar (path.reap_sidecars).
function M.note_file(ed)
  if not ed.sock_path then return end
  local f = io.open(ed.sock_path .. ".file", "w")
  if f then f:write(ed.buf.path or ed.buf.name or ""); f:close() end
end

-- Fire every hook registered for an event, each detached. `buf` (optional)
-- overrides the buffer reported in the context env vars (for bufdelete). The
-- generic firer behind both the idle `change` hook and the buffer events; bufs
-- calls it through the injected ed.fire_event so it needn't require editor.
function M.fire(ed, event, buf)
  local hooks = ed.hooks[event]
  if not hooks then return end
  ed.event_name = event                -- -> $LVI_EVENT, via export_context
  for _, cmd in ipairs(hooks) do ed.spawn_bg(cmd, buf) end
  ed.event_name = false
end

-- Called when the poll loop goes idle: run each registered `change` hook once,
-- detached, then disarm until the next keyboard change.
function M.on_idle(ed)
  local hooks = ed.change_pending and ed.hooks.change
  if not hooks or #hooks == 0 then return end
  ed.change_pending = false
  M.fire(ed, "change")
end

-- ---- position bookkeeping across edits ----------------------------------------
-- Marks and jumplist entries are absolute (line, col) pairs; without adjustment
-- any line inserted or deleted above one leaves it pointing at the wrong line
-- (POSIX vi adjusts marks on edits). Every mutation funnels through
-- buffer.splice, so one subscriber sees them all: lines at or past the end of
-- the replaced region slide by the insert/delete delta; lines inside it clamp
-- to its start (vi deletes such marks; clamping keeps `'a` usable after the
-- region is rewritten). A one-for-one splice (delta 0: typing's set(), a shift, a
-- case change, a same-length filter) moves nothing, since each line index still
-- names the same line. Clamping there made `>'b` drag its own mark to the top of
-- the range, so `.` shifted one line, and collapsed any fold inside it. Undo/redo replay inverse splices through the same
-- funnel, so positions un-adjust symmetrically. Wired to each buffer by bufs
-- as it becomes current; the buf guard drops events from a stale hook on a
-- non-current buffer (nothing edits one today).
--
-- EVERY position-bearing view field is adjusted here, the `:hl`/`:gutter`
-- overlay included. The overlay was conceived as transient -- its producer
-- re-states its whole world on every push -- but a push is only as fresh as the
-- event that triggers it: lvi-highlight re-pushes on the debounced `change`
-- hook, lvi-gitchanges only `on write`, and lvi-search's list never. Between
-- pushes the editor holds the only copy, so it has to move it; otherwise
-- inserting a line slides syntax colors off their tokens while you type, and
-- leaves the git bars and a search hit painting a line they do not describe.
-- The cost is the same order as the render already pays: render.frame walks
-- every range in every group on every repaint to bucket them by line.
function M.make_splice_hook(ed)
  return function(buf, start, ndel, nins)
    if buf ~= ed.buf then return end
    local delta = nins - ndel
    local nl = buf:nlines()
    local function adj(pos)
      if pos[1] >= start + ndel then pos[1] = pos[1] + delta
      elseif pos[1] >= start and delta ~= 0 then pos[1] = start end
      if pos[1] > nl then pos[1] = nl end
      if pos[1] < 1 then pos[1] = 1 end
    end
    for _, m in pairs(ed.marks) do adj(m) end
    for _, p in ipairs(ed.jumps.list) do adj(p) end
    for _, p in ipairs(ed.changes.list) do adj(p) end
    -- Folds are line ranges; shift both endpoints through the same rule, then
    -- drop any fold the edit collapsed to a single line or inverted (a fold
    -- must span >= 2 lines to hide anything). Undo/redo replay inverse splices,
    -- so a fold that straddled a deletion re-expands symmetrically -- but one
    -- fully removed is gone (vi drops folds inside deleted text likewise).
    if ed.folds then
      for _, f in ipairs(ed.folds) do
        local ps, pe = { f.s }, { f.e }
        adj(ps); adj(pe)
        f.s, f.e = ps[1], pe[1]
      end
      for i = #ed.folds, 1, -1 do
        if ed.folds[i].e <= ed.folds[i].s then table.remove(ed.folds, i) end
      end
    end
    -- The overlay deliberately does NOT clamp the way a mark does. A clamped mark
    -- is still a usable place to jump to, but a range clamped onto a surviving
    -- line paints bytes that were never a match, which is the mispaint this is
    -- here to stop. So a line inside the replaced region is dropped instead,
    -- UNLESS the splice replaced it one-for-one (ndel == nins), which is the
    -- in-place set() of ordinary typing: there the line index still names the
    -- same line, and dropping would erase the highlight on the line you are
    -- typing in. Columns are left alone, since only the producer can re-derive
    -- them and stale columns on the right line are a smaller error than the
    -- right columns on the wrong line. A dropped range does not come back on
    -- undo (a fully-deleted fold is already gone the same way); the producer's
    -- next push restores it.
    local inplace = (ndel == nins)
    local function shift(line)
      if line >= start + ndel then return line + delta
      elseif line >= start then return inplace and line or nil end
      return line
    end
    for _, ranges in pairs(ed.highlights) do
      local keep = 0
      for i = 1, #ranges do
        local r, l = ranges[i], shift(ranges[i].line)
        if l then r.line = l; keep = keep + 1; ranges[keep] = r end
      end
      for i = #ranges, keep + 1, -1 do ranges[i] = nil end
    end
    -- Gutter marks are keyed BY line, so a shift rebuilds the map rather than
    -- rewriting a field. No two lines can shift onto one (the map is monotonic
    -- and nothing clamps), so no mark can silently eat another.
    for name, marks in pairs(ed.gutters) do
      local moved = {}
      for line, m in pairs(marks) do
        local l = shift(line)
        if l then moved[l] = m end
      end
      ed.gutters[name] = moved
    end
  end
end

-- ---- crash salvage ------------------------------------------------------------
-- Last-ditch preserve: a Lua error anywhere -- a motion, a command handler, the
-- driver itself -- unwinds to run()'s pcall with the session unrecoverable (a
-- dead coroutine cannot be resumed). Losing the session must not lose the work,
-- so every modified buffer is dumped: next to its file as PATH.lvi-recover, or
-- beside the socket for a nameless buffer. Bytes are written directly (not via
-- buf:write, which would repoint path/modified -- the report should name the
-- real files). Returns one human-readable line per buffer for stderr, printed
-- by run() after the terminal is restored.
function M.preserve(ed)
  local notes = {}
  for i, rec in ipairs(ed.buffers or { { buf = ed.buf } }) do
    local buf = rec.buf
    if buf and buf.modified then
      local target = buf.path and (buf.path .. ".lvi-recover")
                     or ((ed.sock_path or "lvi") .. ".recover." .. i)
      local ok = pcall(function()
        local f = assert(io.open(target, "wb"))
        f:write(buf:text())
        f:close()
      end)
      notes[#notes + 1] = ok
        and ("lvi: modified buffer preserved in " .. target)
        or  ("lvi: FAILED to preserve " .. (buf.path or "[No Name]"))
    end
  end
  return notes
end

-- ---- cursor / scroll invariants ---------------------------------------------
-- Runs after any mutation or motion (keyboard OR socket). The interpreter also
-- clamps the cursor itself; this additionally handles the socket path and does
-- the vertical scroll to keep the cursor on screen. Cursor bounds are
-- normal.clamp -- the one definition -- so the two paths cannot drift.
-- Fold-aware helpers mirroring normal.lua's: with no folds they collapse to
-- plain l+/-1 and nsegs, so the fold-free paths below stay byte-for-byte the
-- same. Kept local (editor and normal are separate modules); both defer the
-- fold semantics to fold.lua so "what is visible" has one definition.
local function refresh(ed)
  normal.clamp(ed)
  local nl = ed.buf:nlines()
  local curline = ed.buf:line(ed.cy) or ""

  local textrows = view.textrows(ed)
  local W = view.textw(ed)            -- text width, not screen width (see gutter.lua)
  local ts = ed.opts.tabstop

  -- The viewport top must itself be a visible line; a fold closed over the old
  -- top would otherwise leave it pointing into hidden text. Snap it to the
  -- covering fold's head (clamp already did the same for the cursor).
  if view.hasfolds(ed) and fold.hidden(ed.folds, ed.top) then
    ed.top = fold.innermost_closed(ed.folds, ed.top).s
  end

  if ed.opts.wrap then
    ed.leftcol = 0
    -- A closed-fold head is one row: its cursor sub-row is 0, not ed.cx's wrapped
    -- position in the (hidden-bodied) underlying line.
    local csub = (view.hasfolds(ed) and fold.closed_head(ed.folds, ed.cy)) and 0
        or select(1, disp.locate(curline, W, ts, ed.cx, ed.opts.linebreak))
    if ed.cy < ed.top or (ed.cy == ed.top and csub < ed.topsub) then
      ed.top, ed.topsub = ed.cy, csub                 -- cursor above top: scroll up
    else
      -- Is the cursor in view? A bounded walk from the top; view.rows_to owns
      -- the phantom-edge-wrap stretch that makes an on-screen cursor findable.
      local _, visible = view.rows_to(ed, ed.top, ed.topsub, ed.cy, csub, W, ts, textrows)
      if not visible then      -- put it on the last row: back up textrows-1 rows
        ed.top, ed.topsub = view.advance(ed, ed.cy, csub, -(textrows - 1))
      end
    end
    local ns = view.segs(ed, ed.top, W, ts)
    if ed.topsub >= ns then ed.topsub = ns - 1 end
    if ed.topsub < 0 then ed.topsub = 0 end
    if ed.top < 1 then ed.top = 1 end
  else
    ed.topsub = 0
    if ed.cy < ed.top then ed.top = ed.cy end
    if view.hasfolds(ed) then
      -- Count visible rows from top down to the cursor; if it isn't reachable
      -- within the window (or lies above), put it on the last row by walking
      -- back textrows-1 visible lines. Folds compress rows, so plain
      -- top+textrows-1 arithmetic would scroll too early or too late.
      local _, reached = view.rows_to(ed, ed.top, 0, ed.cy, 0, W, ts, textrows)
      if not reached then
        ed.top = (view.advance(ed, ed.cy, 0, -(textrows - 1)))
      end
    else
      if ed.cy > ed.top + textrows - 1 then ed.top = ed.cy - textrows + 1 end
    end
    if ed.top < 1 then ed.top = 1 end
    local dc = disp.dispcol(curline, ts, ed.cx)
    ed.leftcol = ed.leftcol or 0
    if dc < ed.leftcol then ed.leftcol = dc end
    if dc > ed.leftcol + W - 1 then ed.leftcol = dc - W + 1 end
    if ed.leftcol < 0 then ed.leftcol = 0 end
  end
end
M.refresh = refresh -- exposed for tests

-- ---- main loop --------------------------------------------------------------
function M.run(opts)
  opts = opts or {}
  local ed = M.new_ed()
  ed.change_pending = true -- seed one fire so an opened file highlights
  -- Refresh the per-spawn context env vars, so a child (a `:!` command, a hook)
  -- reads the cursor's world straight from its environment -- no expansion
  -- mini-language in the editor, just values a POSIX shell can slice
  -- (`${LVI_FILE##*/}` etc.). LVI_WID/LVI_SOCK are set once (static per view);
  -- these change with the cursor, so they're stamped right before each spawn.
  -- `buf` overrides the buffer whose path is reported (line/col/cword only make
  -- sense for the current buffer, so they blank out for an override -- used by
  -- the bufdelete hook, which fires about a buffer that is NOT current).
  ed.export_context = function(buf)
    buf = buf or ed.buf
    sys.setenv("LVI_FILE", buf.path or "")
    sys.setenv("LVI_LINE", ed.cy)
    sys.setenv("LVI_COL", ed.cx)
    sys.setenv("LVI_TOP", ed.top)          -- viewport top line, for `on scroll`
    -- The line journal (see buffer.lua), for a producer holding stored line
    -- numbers: LVI_REV is the stamp to record beside them, LVI_LINEMAP the log
    -- of the splices that have moved lines, LVI_LINEMAP_BASE the oldest stamp
    -- the log can still answer. A consumer replays the entries past its own
    -- stamp; a stamp below the base, or one carrying another buffer's id, means
    -- re-run rather than retrack.
    --
    -- Handed over in the ENV rather than served as a query, for the reason
    -- LVI_BUFS is (below): a picker or a stepper bound to `:!`/`:silent !`
    -- freezes the poll loop, so it could not read the log back over the socket
    -- -- and unlike a stale line number, a socket read that never returns hangs
    -- the editor. The env reaches a child under every spawn discipline.
    sys.setenv("LVI_REV", buf.id .. "." .. buf.rev)
    sys.setenv("LVI_LINEMAP_BASE", buf.jbase)
    local jl = {}
    for i = 1, #buf.journal do
      local e = buf.journal[i]
      jl[i] = e.rev .. " " .. e.start .. " " .. e.ndel .. " " .. e.nins
    end
    sys.setenv("LVI_LINEMAP", table.concat(jl, "\n"))
    sys.setenv("LVI_CWORD", (buf == ed.buf) and normal.cword(ed) or "")
    -- This buffer's state as the flags field :ls prints (bufs.flags): one format
    -- for a hook and for the listing, and one var instead of a var per attribute
    -- -- a slot added there arrives here for free. Chiefly it lets a hook tell a
    -- throwaway view from a file: `paint` or a linter fired on bufenter has no
    -- business acting on a man page or the command window, and no other var says
    -- so (a scratch buffer can have a real path). The slots are blank-padded, so
    -- a child tests them with a glob -- `case $LVI_FLAGS in *s*)` -- not equality.
    sys.setenv("LVI_FLAGS", bufs.flags(ed, buf))
    -- The whole buffer list, byte-for-byte what :ls prints (index<TAB>flags<TAB>
    -- path per line). A picker over the buffer list (contrib/lvi-buf) needs the
    -- terminal, so it runs under `:silent !`, which freezes the poll loop -- it
    -- can no more read `ls` back over the socket than lvi-tags can read `%p`
    -- (see :wbuf). The env is the way past the freeze: the list is already in
    -- the child's environment before the shell-out begins, and it is a snapshot
    -- of a view that cannot change while the child holds the tty, so an index
    -- read off it stays valid. Multi-line, unlike every var above it; a child
    -- splits it with `printf '%s\n' "$LVI_BUFS"`.
    sys.setenv("LVI_BUFS", bufs.list(ed))
    -- The keymap, byte-for-byte what `:map` prints (lhs<TAB>rhs per line), for
    -- the same reason and past the same freeze as LVI_BUFS above: contrib/lvi-cmd
    -- is a picker over your own bindings, and a picker holds the tty. Rendered
    -- by ex.maplist so the two surfaces cannot drift -- a row here parses back
    -- through :map exactly as the listed one does, which is what lets a child
    -- hand an lhs to :normal. Empty when nothing is bound.
    sys.setenv("LVI_MAPS", ex.maplist(ed))
    -- The A-Z char behind a `markset`/`markjump` fire (the global-mark seam);
    -- empty for every other spawn, so no child sees a stale mark. Set transiently
    -- by normal.lua right around the fire, same discipline as the range vars below.
    sys.setenv("LVI_MARK", ed.event_mark or "")
    -- The line the user typed at a `:prompt`, for the command that prompt is
    -- running; empty for every other spawn, the LVI_MARK discipline again. The
    -- env is the whole handoff -- the text is never spliced into the command
    -- line -- so a pattern holding spaces, quotes or a `$(...)` reaches the tool
    -- as itself, quoted by the binding (`"$LVI_INPUT"`) rather than by us.
    sys.setenv("LVI_INPUT", ed.prompt_input or "")
    -- The event behind an `:on` hook fire; empty for every other spawn (`:bg`,
    -- `:!`, g@). Set transiently by M.fire, the LVI_MARK discipline -- it lets a
    -- tool split hook-fired from asked-for behavior (contrib/lvi-lint stays
    -- quiet about an unlintable buffer under a hook, errors when run by hand).
    sys.setenv("LVI_EVENT", ed.event_name or "")
    -- Range bounds default to empty here (the no-range state every spawn surface
    -- re-establishes); only a ranged `:bg` overwrites them, right after this runs,
    -- so a prior ranged spawn can't leak its L1/L2 into a later rangeless child.
    -- COL1/COL2/KIND are the g@ (operatorfunc) extension: a motion-scoped span
    -- carries byte columns and a char/line kind on top of the line pair, so a
    -- charwise operator can act on part of a line. Blank for a plain :bg range
    -- (which is line-granular) and for the rangeless case, same discipline.
    sys.setenv("LVI_LINE1", "")
    sys.setenv("LVI_LINE2", "")
    sys.setenv("LVI_COL1", "")
    sys.setenv("LVI_COL2", "")
    sys.setenv("LVI_KIND", "")
  end
  -- Spawn a shell command detached and non-blocking, with its output discarded
  -- (a hook must not write to the tty or block the poll loop). Used to fire
  -- event hooks; the subshell backgrounds so os.execute returns at once. When a
  -- ranged `:bg` supplies line1/line2, they're exported as $LVI_LINE1/$LVI_LINE2
  -- so a tool can act on a user-typed line range (the read-only sibling of `:!`);
  -- absent, the child sees them empty (cleared by export_context above).
  --
  -- `trap '' HUP`: the child shares lvi's process group, and when the session
  -- leader exits the kernel HUPs that group -- under tmux, closing the pane.
  -- Without the trap, a hook fired on the way out (`write` from :wq/:x, `exit`)
  -- dies mid-flight; ignored dispositions survive exec, so the whole child tree
  -- is immune. (setsid would detach harder but has no portable -f.)
  --
  -- No busy marker (M.blocking): the view does not wait on these, so a child
  -- here may call back and wait on a busy view as long as it likes. LVI_BUSY is
  -- empty between blocking spawns, and the loop never spawns during one.
  ed.spawn_bg = function(cmd, buf, line1, line2, col1, col2, kind)
    ed.export_context(buf)
    if line1 then sys.setenv("LVI_LINE1", line1); sys.setenv("LVI_LINE2", line2 or line1) end
    if kind then                                    -- g@: a motion-scoped span
      sys.setenv("LVI_KIND", kind)
      if col1 then sys.setenv("LVI_COL1", col1); sys.setenv("LVI_COL2", col2 or col1) end
    end
    os.execute("( trap '' HUP; " .. cmd .. " ) >/dev/null 2>&1 &")
  end
  -- Command-backed registers (`:register`): a yank/delete into the register pipes
  -- its text to `write`; a put reads `read`'s stdout. Synchronous and tty-free --
  -- yank/put are discrete actions and a clipboard tool (wl-copy, pbpaste, ...)
  -- returns in well under a frame, so unlike the interactive shell-outs these run
  -- inline without handing over the terminal, and work over the socket headless
  -- too. The cursor context is exported first so a backend may read LVI_* if it
  -- wants. Errors are swallowed: a missing clipboard tool degrades to a no-op put
  -- / a discarded yank, never a broken command (the same spirit as the `ex -s`
  -- delegation). stderr is muted so a warning can't corrupt the alt screen.
  ed.reg_write = function(cmd, text)
    ed.export_context()
    ed.blocking(function()
      local p = io.popen("(" .. cmd .. ") 2>/dev/null", "w")
      if not p then return end
      pcall(function() p:write(text) end)
      p:close()
    end)
  end
  ed.reg_read = function(cmd)
    ed.export_context()
    return ed.blocking(function()
      local p = io.popen("(" .. cmd .. ") 2>/dev/null", "r")
      if not p then return "" end
      local out = p:read("*a") or ""
      p:close()
      return out
    end)
  end
  -- Keep marks/jumps honest across edits (see make_splice_hook); bufs attaches
  -- this to each buffer as it becomes current, so it must exist before init.
  ed.splice_hook = M.make_splice_hook(ed)
  -- Per-buffer view state (buf, cx/cy, top/topsub, leftcol, marks, highlights)
  -- is set up here and swapped by bufs on :e / buffer switch. Positional files
  -- open as buffers; the first is current.
  local files = opts.files or (opts.filename and { opts.filename }) or {}
  -- A "-" filename is the buffer read from stdin (POSIX vi): unnamed, so :w
  -- needs a target, seeded with the text the entry point drained off the pipe
  -- before reconnecting fd 0 to the terminal (see `lvi` / sys.reopen_stdin_*).
  local function mkbuf(f)
    if f ~= "-" then return buffer.open(f) end
    local b = buffer.new(opts.stdin_text or ""); b.name = "[stdin]"; return b
  end
  bufs.init(ed, files[1] and mkbuf(files[1]) or buffer.new(""))
  for i = 2, #files do
    if files[i] == "-" then bufs.add(ed, mkbuf(files[i])) else bufs.open(ed, files[i]) end
  end
  if #ed.buffers > 1 then bufs.switch(ed, 1) end
  -- `lvi -R`: open the named files read-only (POSIX). Per-buffer, so it guards
  -- the files given on the command line; :set noreadonly clears it in-session.
  if opts.readonly then
    for _, rec in ipairs(ed.buffers) do rec.buf.readonly = true end
  end
  sys.ignore_sigpipe() -- a disconnected client (e.g. --detach) must not kill us
  ed.wid = opts.wid or tostring(sys.getpid())
  ed.sock_path = path.socket(ed.wid)
  local lfd = sys.listen(ed.sock_path)
  -- A per-view scratch path (beside the socket, in the same private dir) where
  -- `:wbuf` snapshots the live buffer for a `:silent !` tool to read -- the one
  -- way to hand the *unsaved* buffer to a child that needs the tty, since the
  -- tty verbs freeze the poll loop and a `%p` read would deadlock. Reaped on
  -- exit like the socket.
  ed.buffer_scratch = ed.sock_path .. ".buf"
  -- File-conflict stamps. Each file-backed buffer gets a stamp file beside the
  -- socket whose mtime mirrors the file's as of our last read/write (touch -r,
  -- so clock skew can't lie). ex's :w asks file_changed -- `[ file -nt stamp ]`
  -- -- to catch another writer having touched the file since, and refuses
  -- without `!`. Policy lives here; the two shell-outs live in sys. Buffers are
  -- re-stamped by bufs on open/reload and by ex after each write. The initial
  -- buffers (built above, before sock_path existed) are stamped below.
  local stamp_n = 0
  ed.stamp = function(buf)
    if not buf.path then return end
    if not buf._stamp then
      stamp_n = stamp_n + 1
      buf._stamp = ed.sock_path .. ".stamp." .. stamp_n
    end
    sys.stamp(buf._stamp, buf.path)
  end
  ed.file_changed = function(buf)
    return (buf.path and buf._stamp and sys.newer(buf.path, buf._stamp)) or false
  end
  for _, rec in ipairs(ed.buffers) do ed.stamp(rec.buf) end
  -- Export the view id/socket so external programs (`:!`, pickers) can drive
  -- this view back over the socket (`lvi -w "$LVI_WID" -- ...`); LVI_BUFFER is
  -- the scratch path above.
  sys.setenv("LVI_WID", ed.wid)
  sys.setenv("LVI_SOCK", ed.sock_path)
  -- A view launched from a child another view waits on (`:!lvi other`)
  -- inherits that view's LVI_BUSY. Clear it: the token is ours to issue
  -- (M.blocking), and a stale one would ride into every child of THIS view.
  -- It could never match our tokens, but the environment should tell the truth.
  sys.setenv("LVI_BUSY", "")
  sys.setenv("LVI_BUFFER", ed.buffer_scratch)
  -- `lvi -q FILE` parks the errorfile path here for a `ready` hook to consume
  -- (e.g. `on ready ... lvi-list load "$LVI_QUICKFIX" ...` in the rc). The core
  -- stays list-agnostic -- this is just one more value in the child environment,
  -- like LVI_FILE; the rc owns what to do with it.
  if opts.quickfix then sys.setenv("LVI_QUICKFIX", opts.quickfix) end

  -- The interpreter coroutine. Prime it to the first getkey() yield.
  ed.interp = coroutine.create(function() normal.loop(ed) end)
  local ok0, e0 = coroutine.resume(ed.interp)
  if not ok0 then error("interpreter init: " .. tostring(e0)) end

  -- Feed live keyboard bytes into the funnel and let the coroutine drain them.
  local function feed(data)
    for i = 1, #data do ed.inject[#ed.inject + 1] = data:byte(i) end
    pump(ed)
  end

  local tty = sys.isatty(0)

  -- Load the rc file: a file of ex commands, run once through the shared
  -- dispatcher (the payoff of "ex is the config language"). Done here -- ed is
  -- fully built, but before the first paint -- so `:set`/`:map`/... take effect
  -- immediately. (ed.shell isn't wired yet, so an interactive `:!` in the rc
  -- would run headless; the rc is not the place for interactive shell-outs.)
  do
    local rc, errs = config.load(ed)
    if #ed.inject > 0 then pump(ed) end          -- config may queue :normal keys
    if #errs > 0 then
      local msg = config.summary(rc, errs)
      if tty then ed.message = msg else io.stderr:write("lvi: " .. msg .. "\n") end
    end
  end

  -- Now that ed is fully built and the rc has registered any hooks, arm buffer
  -- events. Doing it here keeps startup buffer construction (and rc-time :e)
  -- silent; from now on every switch fires bufleave/bufenter through bufs. One
  -- initial bufenter lets lists paint the starting buffer.
  ed.fire_event = function(event, buf)
    -- Keep the `<socket>.file` sidecar naming the current buffer's file, so
    -- `lvi -l`'s third column comes from an offline directory read -- never a
    -- per-view socket round-trip that a hung view could stall. bufenter is
    -- exactly "the current buffer changed" (including the initial one below).
    if event == "bufenter" then M.note_file(ed) end
    M.fire(ed, event, buf)
  end
  ed.fire_event("bufenter")
  -- One-shot startup event: the view is fully live (socket up, rc loaded). Fired
  -- once here, before the poll loop, like the initial bufenter above -- a hook's
  -- socket callbacks queue and are serviced the instant the loop starts.
  ed.fire_event("ready")

  local saved
  if tty then
    ed.rows, ed.cols = sys.winsize(1)
    if not ed.rows or ed.rows == 0 then ed.rows, ed.cols = 24, 80 end
    saved = sys.raw_mode()
    sys.write(1, term.alt_on)
    -- Show multi-line command output on a cleared page WITHIN the alt screen, so
    -- the normal terminal is never touched (clean exit) and each invocation
    -- shows only the current output. Wait for a key; the main loop repaints
    -- after. (Long output that truly needs scrolling can defer to $PAGER later.)
    ed.suspend = function(text)
      local lines = {}
      for ln in (text .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = ln end
      local rows, cols, ts = ed.rows, ed.cols, ed.opts.tabstop
      local out = { term.clear, term.show }
      for i = 1, math.min(#lines, rows - 1) do
        out[#out + 1] = term.move(i, 1) .. disp.slice(lines[i], ts, 0, cols, nil, ed.hlstyles.SpecialKey)
      end
      local extra = (#lines > rows - 1) and (" +" .. (#lines - rows + 1) .. " more") or ""
      out[#out + 1] = term.move(rows, 1) .. "\27[7m-- Press any key" .. extra .. " --\27[0m"
      sys.write(1, table.concat(out))
      sys.read(0)                                     -- any key
    end
    -- Hand the real terminal to a child (interactive programs: fzf/fzy, vim,
    -- git commit): drop to cooked mode, leave the alt screen, run fn (which may
    -- capture output via a pipe while the child's UI uses the tty), then resume.
    -- `keep` (completion): stay ON the alt screen so an interactive picker/popup
    -- draws OVER the current frame instead of flashing the shell underneath; the
    -- caller repaints after (force_clear). The default swaps to the primary
    -- screen -- right for :! / vim / git that own the whole terminal.
    ed.with_tty = function(fn, keep)
      sys.restore(saved)
      sys.write(1, (keep and "" or term.alt_off) .. term.show)
      local r = fn()
      if not keep then sys.write(1, term.alt_on) end
      saved = sys.raw_mode()
      return r
    end
    -- Run an external command interactively; returns its exit code. `prompt`
    -- true adds "Press ENTER" (to read line output, with the code on failure);
    -- false = seamless resume (:silent, for full-screen programs).
    ed.shell = function(cmd, prompt)
      ed.export_context()
      return ed.with_tty(function()
        -- Only the command is a blocking spawn, not the Press-ENTER wait: a
        -- worker it left behind may call back while the prompt sits there.
        local st = ed.blocking(function() return os.execute(cmd) end)
        local code = (type(st) == "number") and math.floor(st / 256) or (st and 0 or 1)
        if prompt then
          local note = (code ~= 0) and (" [exit " .. code .. "]") or ""
          sys.write(1, "\r\n\27[7m-- Press ENTER to continue" .. note .. " --\27[0m")
          sys.read(0)
        end
        return code
      end)
    end
    -- Ctrl-Z: suspend to the shell (reusing the tty dance); execution continues
    -- after `raise(SIGTSTP)` when the user runs `fg`.
    ed.suspend_self = function() ed.with_tty(sys.suspend) end
    -- Insert-mode completion (Ctrl-P/Ctrl-N -> the `on complete` command). We run
    -- the completer synchronously, handing it the real terminal (keep=true, so a
    -- picker/popup draws over our frame), which freezes the poll loop -- so the
    -- completer can't read us back over the socket. We therefore feed it
    -- everything up front: the token being completed, the line's left context and
    -- the two advisory hints in the env, and ALL buffers' text (current first) on
    -- stdin. Its stdout is the replacement text. normal.lua splices it in over
    -- the token. Cross-buffer words work because the current view's other buffers
    -- live only in memory here, not on any socket the frozen loop could answer.
    -- One process per keypress, no state kept between them: a completer cannot
    -- hold a session open across presses, so each press stands alone (which is
    -- why LVI_COMPL_KIND carries no direction -- see normal.lua's complete).
    ed.complete_run = function(cmd, token, left, dir, kind)
      ed.export_context()
      sys.setenv("LVI_COMPL_TOKEN", token or "")
      sys.setenv("LVI_COMPL_LINE", left or "")
      sys.setenv("LVI_COMPL_DIR", dir or "")
      sys.setenv("LVI_COMPL_KIND", kind or "")
      local tmp = path.tmp()                          -- all buffers' text: keep it private
      local f = io.open(tmp, "wb")
      if f then
        f:write(ed.buf:text())                          -- current buffer first
        for i = 1, #ed.buffers do
          if i ~= ed.bufidx then f:write(ed.buffers[i].buf:text()) end
        end
        f:close()
      end
      local sel = ed.blocking(function() return ed.with_tty(function()
        local p = io.popen(cmd .. " < " .. tmp, "r")    -- picker UI on /dev/tty
        local o = p and p:read("*a") or ""
        if p then p:close() end
        return o
      end, true) end)
      os.remove(tmp)
      ed.force_clear = true                             -- repaint over the picker
      return (sel or ""):match("^[^\r\n]*")             -- first line only (a line has no \n)
    end
    refresh(ed)
    sys.write(1, render.frame(ed))
  else
    ed.rows, ed.cols = 24, 80
    io.stderr:write("lvi: listening at " .. ed.sock_path .. "\n")
  end

  local conns = {}
  local function cleanup()
    for fd in pairs(conns) do sys.close(fd) end
    sys.close(lfd)
    sys.unlink(ed.sock_path)
    -- Sweep the whole $LVI_SOCK.* namespace in one shot: our own .buf snapshot
    -- and .stamp.N conflict stamps, plus any contrib per-view sidecars parked
    -- there (see path.reap_sidecars). On the crash path this runs before
    -- preserve(), which writes .recover.N afterward, so recovery files survive.
    path.reap_sidecars(ed.sock_path)
    if tty then sys.write(1, term.show .. term.alt_off) end
    if saved ~= nil then sys.restore(saved) end
  end

  local ok, err = pcall(function()
    while ed.running do
      local fds, wfds = { lfd }, {}
      for fd, c in pairs(conns) do
        fds[#fds + 1] = fd
        -- Watch for writability only while a response is stuck half-sent.
        if #c.outbuf - c.outoff > 0 then wfds[#wfds + 1] = fd end
      end
      if tty then fds[#fds + 1] = 0 end

      -- Only arm the idle timeout when a keyboard change is waiting for its
      -- `change` hooks; otherwise block indefinitely (no idle wakeups).
      local ch = ed.hooks.change
      local armed = ed.change_pending and ch and #ch > 0
      local ready = sys.poll(fds, armed and IDLE_MS or -1, wfds)

      -- Genuine timeout only: a nil ready is EINTR (suspend/resume, a signal),
      -- which must not masquerade as "the debounce elapsed".
      if ready and not next(ready) then M.on_idle(ed) end
      ready = ready or {}

      -- Terminal resize handling without SIGWINCH. The alternative -- a signal
      -- handler -- is a poor fit under LuaJIT (an FFI callback reentering the VM
      -- from a signal is unsafe; the safe self-pipe trick needs a native handler
      -- we can't express as a cdef; signal() restart semantics diverge). Instead
      -- we re-read the winsize on every wakeup: it's one cheap ioctl, and since
      -- the loop already wakes and repaints on every key/socket event, the view
      -- follows a resize on the next event. The renderer is viewport-bounded and
      -- clr_eol's every row it paints, so updating rows/cols is the whole fix;
      -- the force_clear discards any reflow artifacts the terminal left behind.
      -- The idle gap (resized while nothing arrives) is closed by Ctrl-L, which
      -- is itself an event. :redraw does the same over the socket.
      if tty then
        local r, c = sys.winsize(1)
        if r and r > 0 and (r ~= ed.rows or c ~= ed.cols) then
          ed.rows, ed.cols = r, c
          ed.force_clear = true
        end
      end

      if ready[lfd] then
        local cfd = sys.accept(lfd)
        if cfd then
          sys.set_nonblock(cfd)              -- writes drain via poll, never block
          conns[cfd] = new_conn(cfd)
        end
      end
      for fd, c in pairs(conns) do
        local re = ready[fd]
        if re then
          if bit.band(re, sys.POLLOUT) ~= 0 and not conn_flush(c) then
            sys.close(fd); conns[fd] = nil     -- write error / client not reading
          elseif bit.band(re, bit.bnot(sys.POLLOUT)) ~= 0 then
            local data = sys.read(fd)
            if not (data and feed_conn(ed, c, data)) then
              sys.close(fd); conns[fd] = nil   -- EOF, runaway line, or dead writer
            end
          end
        end
      end
      local ptop, psub, kbd = ed.top, ed.topsub, false
      if tty and ready[0] then
        local data = sys.read(0)
        if not data then
          ed.running = false
        else
          local pb, pr = ed.buf, ed.buf.rev
          kbd = true
          feed(data)
          M.note_keyboard_change(ed, pb, pr)
        end
      end
      -- Keyboard input may have completed the command a socket key-injection
      -- arrived in the middle of; replay the deferred keys now. After
      -- note_keyboard_change so their edits stay socket-attributed (no hook).
      flush_deferred(ed)

      refresh(ed)
      -- `on scroll` fires the instant a KEYBOARD action moved the viewport top
      -- (checked after refresh, where scroll settles). Socket-driven top changes
      -- -- e.g. a scrollbind peer's :top -- happen in the conns branch with kbd
      -- false, so they never re-fire: that's the anti-echo gate, same discipline
      -- as note_keyboard_change. Undebounced (unlike `change`) so a bound peer
      -- tracks promptly. spawn_bg is non-blocking, so the pump stays responsive.
      if kbd and ed.running and (ed.top ~= ptop or ed.topsub ~= psub) then
        M.fire(ed, "scroll")
      end
      if tty and ed.running then
        -- A full clear precedes the frame only when something requested it (a
        -- resize, Ctrl-L, or :redraw); normal repaints stay incremental via the
        -- renderer's per-row clr_eol.
        local pre = ed.force_clear and term.clear or ""
        ed.force_clear = false
        sys.write(1, pre .. render.frame(ed))
      end
    end
    -- Clean shutdown (never the crash path): the view is about to tear down,
    -- so the analog of vim's VimLeave -- the moment for a tool to save state
    -- (lvi-pos's final position) or reap its own sidecars. Hooks are spawned
    -- detached and outlive us, but the socket closes right after cleanup(), so
    -- an exit hook must read $LVI_* and the disk, not call back over the socket.
    ed.fire_event("exit")
  end)

  cleanup()
  if not ok then
    -- The session is dead; salvage unsaved work before re-raising. Reported on
    -- stderr, which the now-restored terminal shows beneath the error.
    for _, note in ipairs(M.preserve(ed)) do io.stderr:write(note .. "\n") end
    error(err)
  end
  return ed
end

return M
