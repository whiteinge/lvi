--- jobs.lua -- running other programs without stopping to wait for them.
---
--- THE RULE: wait your turn; you get an error only if you would be waiting on
--- yourself. The keyboard and each socket connection is a SOURCE with its own
--- queue of commands. A command that waits holds up its own source and nothing
--- else, so the view always answers its socket. This is tmux's command queue
--- (a `run-shell` in tmux delays the queue it was issued from, never the server).
---
--- WHY IT EXISTS. lvi used to wait inside os.execute/io.popen, which stopped the
--- poll loop with it: a child that called back with `lvi -w` waited on a view
--- that was waiting on the child. Every tool that wanted the terminal AND the
--- buffer needed a workaround (a snapshot command, listings handed over in the
--- environment, a busy file the client read to spot the deadlock), and a map
--- bound with the wrong verb hung the editor.
---
--- MECHANISM. Each source runs in a coroutine: normal.lua's interpreter for the
--- keyboard, one per connection for the socket. ed.exec starts a child and
--- parks the caller in ed.sleep; the poll loop goes on serving everyone else and
--- resumes the caller when its condition holds. A child reports its exit by
--- writing "ID STATUS" to a FIFO the loop polls, so there is no SIGCHLD, no
--- waitpid, and no new FFI.
---
--- THREE THINGS CAN BE HELD, and holding one makes others wait:
---   the buffer     ed.claim: a child is running whose output will be applied to
---                  the text (a filter, :r !, a text object, completion...). Other
---                  sources may run only commands ex.lua marks `live`. Without
---                  this, a write landing mid-filter is overwritten by the
---                  filter's result, or shifts the lines it was computed for.
---   the terminal   ed.tty_job: a :! or picker has it, until Press-ENTER is done,
---                  or a page of output does, until a key.
---   the keyboard   it is mid-command. Only :normal over the socket needs it.
---
--- A child carries its job's token in $LVI_BUSY and `lvi -w` hands it over in the
--- handshake, which is how a connection is known to be INSIDE a job. Waiting for
--- something that job holds would never end, so it is refused instead. A
--- detached client sends no token: nobody is waiting on it, so it just queues.
---
--- TWO WAYS TO START A CHILD, because sh starts a background child with SIGINT
--- ignored and stdin on /dev/null:
---   no terminal    `( ... ) &`. Ignoring SIGINT is what we want: it cannot be hit
---                  by a Ctrl-C meant for another source's :! child. Cancelling
---                  one (Ctrl-C at the keyboard) kills its process tree by name.
---   the terminal   handed to a small sh helper, our child since startup and in
---                  our process group. Its children get the terminal and ordinary
---                  signals, so Ctrl-C and Ctrl-Z behave as they would at a prompt.

local sys  = require("sys")
local path = require("path")

local M = {}

local slurp = path.slurp

-- $LVI_* values for one child only: set just before it starts, blank again as
-- soon as it has, so no other child sees them however long this one runs.
-- PER_CHILD lists them all: run() blanks them once at startup, since a view started
-- from another view's child inherits that child's.
M.PER_CHILD = { "LVI_BUSY", "LVI_EVENT", "LVI_MARK", "LVI_MARKS",
                "LVI_LINE1", "LVI_LINE2", "LVI_COL1", "LVI_COL2", "LVI_KIND",
                "LVI_COMPL_TOKEN", "LVI_COMPL_LINE", "LVI_COMPL_DIR", "LVI_COMPL_KIND" }
local function set_env(env) for k, v in pairs(env or {}) do sys.setenv(k, v) end end
local function clear_env(env) for k in pairs(env or {}) do sys.setenv(k, "") end end
M.set_env, M.clear_env = set_env, clear_env    -- for ed.spawn_bg

local function script(cmd, env)
  local p = path.tmp()
  local f = assert(io.open(p, "wb"))
  if env then
    for k, v in pairs(sys.env) do f:write("export ", k, "=", sys.shq(v), "\n") end
  end
  f:write(cmd, "\n"); f:close()
  return p
end

-- Put a child's input in a private temp file: a pipe could deadlock, each side
-- blocked on writing. Returns its path, or nil and why, since a filter fed half
-- the text would have its answer replace all of it.
local function feed(text)
  local p = path.tmp()
  local f, err = io.open(p, "wb")
  local ok = f
  if f then
    ok, err = f:write(text)
    local closed, cerr = f:close()
    if ok and not closed then ok, err = nil, cerr end
  end
  if ok then return p end
  os.remove(p)
  return nil, "cannot write the command's input: " .. tostring(err)
end

-- Run cmd and wait for it on the spot: ed.exec for an ed with no poll loop. In
-- practice that is only the tests, since a view attaches before anything can run a
-- command. Returns code, stdout, stderr.
function M.exec_here(ed, cmd, o)
  o = o or {}
  if ed.export_context then ed.export_context() end
  local inf, why
  if o.input then
    inf, why = feed(o.input)
    if not inf then return 1, "", why end
  end
  local sf, codef, errf = script(cmd), path.tmp(), path.tmp()
  set_env(o.env)
  local p = io.popen(("sh %s <%s 2>%s; echo $? >%s"):format(
    sys.shq(sf), sys.shq(inf or "/dev/null"), sys.shq(errf), sys.shq(codef)), "r")
  local out = p and p:read("*a") or ""
  if p then p:close() end
  clear_env(o.env)
  local code, err = tonumber(slurp(codef):match("%d+")) or 1, slurp(errf)
  os.remove(sf); os.remove(codef); os.remove(errf)
  if inf then os.remove(inf) end
  return code, out, err
end

-- Give a view its sources, its FIFOs and the real ed.exec. Needs ed.sock_path.
function M.attach(ed)
  local KB = { name = "keyboard" }
  local by_co = setmetatable({}, { __mode = "k" })   -- coroutine -> connection
  local waiters, jobs, last_id = {}, {}, 0
  local donef, reqf = ed.sock_path .. ".done", ed.sock_path .. ".req"
  -- Opened read-write so that open() does not wait for a peer and a read never
  -- sees EOF. POSIX leaves that undefined for a FIFO; every target allows it.
  os.execute(("rm -f %s %s; mkfifo -m 600 %s %s"):format(
    sys.shq(donef), sys.shq(reqf), sys.shq(donef), sys.shq(reqf)))
  local done_fd, req_fd = sys.open_rw(donef), sys.open_rw(reqf)
  if not done_fd or not req_fd then error("cannot create job FIFOs beside " .. ed.sock_path) end
  ed.kb, ed.done_fd = KB, done_fd

  -- The source whose coroutine is running; nil for the rc and startup.
  function ed.source()
    local co = coroutine.running()
    if not co then return nil end
    if co == ed.interp then return KB end
    return by_co[co]
  end
  function ed.add_source(co, src) by_co[co] = src end

  local partial = ""
  function ed.read_done()
    partial = partial .. (sys.read(done_fd) or "")
    partial = partial:gsub("(%d+) (%d+)\n", function(id, code)
      id = tonumber(id)
      if jobs[id] then jobs[id].code = tonumber(code); jobs[id] = nil end
      return ""
    end)
  end

  function ed.job_by_token(tok)
    for _, j in pairs(jobs) do if j.token == tok then return j end end
  end

  -- Is src running inside job j: its child, or a child of a job its child ran?
  local function inside(src, j)
    local t = src and src.job
    while t do
      if t == j then return true end
      t = t.src.job
    end
    return false
  end

  -- Say no. The caller's stderr may be going nowhere (`silent !`, `:bg`), so the
  -- reason goes on the status line as well as back in the reply.
  local function refuse(msg)
    ed.message, ed.message_hl = msg, "Error"
    return msg
  end

  -- ---- waiting ----------------------------------------------------------------
  -- Park the running source until cond() holds. With no source to park (the rc,
  -- startup) nothing else could run anyway, so wait on the spot.
  --
  -- ed._silent and ed.prompt_input describe the command being run, and other
  -- sources' commands run while this one is parked. They are put
  -- aside here, the one place a command can be interrupted.
  function ed.sleep(cond, job)
    if cond() then return end
    local src = ed.source()
    if not (src and ed.loop_live) then
      repeat
        local r = sys.poll({ done_fd }, -1)
        if r and r[done_fd] then ed.read_done() end
      until cond()
      return
    end
    local silent, input = ed._silent, ed.prompt_input
    ed._silent, ed.prompt_input = nil, false
    waiters[#waiters + 1] = { co = coroutine.running(), src = src, cond = cond, job = job }
    coroutine.yield()
    ed._silent, ed.prompt_input = silent, input
  end

  -- Resume every waiter whose turn has come, oldest first. Resuming one can end
  -- or start another's wait, so start over after each.
  function ed.run_waiters(resume)
    local i = 1
    while i <= #waiters do
      local w = waiters[i]
      if w.cond() then
        table.remove(waiters, i)
        resume(w.co, w.src)
        i = 1
      else
        i = i + 1
      end
    end
  end

  local function kb_waiter()
    for _, w in ipairs(waiters) do if w.src == KB then return w end end
  end

  -- Why keys can't be interpreted now: true/false plus the job at fault, if any.
  function ed.kb_blocked()
    local w = kb_waiter()
    if w and w.job then return true, w.job end
    if ed.claim and ed.claim.src ~= KB then return true, ed.claim end
    if ed.tty_job then return true, ed.tty_job end
    return w ~= nil
  end

  -- The keyboard's half of await_buffer. Typed keys are held by kb_blocked, but the
  -- rest of a map or macro is already in the funnel and runs the moment the keyboard
  -- resumes. While it was parked in a job that leaves the buffer free, another source
  -- may have started a filter, so it waits again here before going on. It must hold
  -- nothing by now, or the two could wait on each other.
  function ed.settle()
    if ed.source() ~= KB then return end
    ed.sleep(function() return not (ed.claim and ed.claim.src ~= KB) and not ed.tty_job end)
  end

  -- Say what the keys are waiting for. The message there now may be the job's own,
  -- so it is put back afterwards; one that arrives later replaces the notice.
  function ed.say_waiting(j)
    j.said = "waiting for: " .. j.cmd:gsub("\n.*", " ...") .. "  (Ctrl-C cancels)"
    j.under = { ed.message, ed.message_hl }
    ed.message, ed.message_hl = j.said, "Message"
  end
  local function unsay(j)
    if j.said and ed.message == j.said then ed.message, ed.message_hl = j.under[1], j.under[2] end
  end

  -- Ctrl-C at the keyboard: end the child the keys are waiting for. Its shell is
  -- left alone so that it reports the exit; everything under it goes. A child
  -- with the terminal gets its Ctrl-C from the terminal and never comes here.
  function ed.cancel()
    local _, j = ed.kb_blocked()
    if not j or j.tty then return end
    j.cancelled = true
    os.execute(([[ps -A -o pid= -o ppid= | awk -v top="$(cat %s)" '
      { up[$1] = $2 }
      END { for (p in up) { q = up[p]
              while (q != top && q > 1) q = up[q]
              if (q == top) print p } }' | xargs kill -s TERM 2>/dev/null]]):format(sys.shq(j.pidf)))
  end

  -- ---- taking turns -------------------------------------------------------------
  -- Before a command that is not `live`: wait until no other source has the
  -- buffer. Returns a refusal when the caller is what the holder waits for.
  function ed.await_buffer()
    local src = ed.source()
    local function taken() return ed.claim and ed.claim.src ~= src end
    if taken() and inside(src, ed.claim) then
      return refuse("lvi is waiting for this command's output to change the buffer,"
        .. " so it can't also change it over the socket")
    end
    ed.sleep(function() return not taken() end)
  end

  -- Before quitting over the socket: wait until nothing is running, so lvi does
  -- not exit out from under a :! that has the terminal.
  function ed.await_idle()
    local src = ed.source()
    for _, j in pairs(jobs) do
      if inside(src, j) then return refuse("can't quit: lvi is waiting for this command to finish") end
    end
    ed.sleep(function() return next(jobs) == nil and not ed.tty_job end)
  end

  -- Before :normal over the socket: wait until the keyboard is between commands,
  -- so the keys can't land in a half-typed one.
  function ed.await_keyboard()
    -- Both, not only the one that holds the keyboard up now: it may be in a job of its
    -- own and have another source's :! still to wait for (ed.settle). A filter's child
    -- never gets here; await_buffer has refused it.
    local src, w = ed.source(), kb_waiter()
    if (w and w.job and inside(src, w.job)) or (ed.tty_job and inside(src, ed.tty_job)) then
      return refuse("the keyboard is waiting for this command to finish, so it can't run keys;"
        .. " send them with lvi -w --detach")
    end
    ed.sleep(function() return ed.at_boundary ~= false and not ed.kb_blocked() end)
  end

  -- ---- running ------------------------------------------------------------------
  -- Run cmd, parking the caller until it exits. Returns code, stdout, stderr.
  --   free     its output is not applied to the buffer, so others may edit
  --            meanwhile. Holding the buffer is the default: forgetting `free`
  --            costs a wait, forgetting the reverse would cost text.
  --   env      extra $LVI_* values, for this child only
  --   input    text for its stdin (default: none, or the terminal with tty)
  --   tty      it needs the terminal; stderr is then the terminal, not returned
  --   capture  with tty: still take its stdout (a picker's choice)
  --   prompt   with tty: hold the screen for Press-ENTER
  --   keep     with tty: stay on the alternate screen
  function ed.exec(cmd, o)
    o = o or {}
    local src = ed.source() or { name = "startup" }
    if o.tty and ed.tty_job then
      if inside(src, ed.tty_job) then
        return 1, "", refuse("the terminal is in use by the command running this")
      end
      local buf, rev = ed.buf, ed.buf.rev
      ed.sleep(function() return not ed.tty_job end)
      -- The caller worked out its lines before the wait. Taking the buffer first
      -- instead could deadlock with whoever has the terminal.
      if not o.free and (ed.claim or ed.buf ~= buf or buf.rev ~= rev) then
        ed.settle()
        return 1, "", "the buffer changed while waiting for the terminal"
      end
    end

    local inf, why
    if o.input then
      inf, why = feed(o.input)
      if not inf then return 1, "", why end
    end
    -- Stamp $LVI_FILE and the rest here, after any wait: a hook that fired
    -- meanwhile has left its own values behind.
    if ed.export_context then ed.export_context() end
    last_id = last_id + 1
    local j = { id = last_id, src = src, tty = o.tty, cmd = cmd, pidf = path.tmp(),
                token = ed.wid .. "." .. last_id }
    jobs[j.id] = j
    if o.tty then ed.tty_job = j end
    -- (A `live` command may get here while another source has the buffer: `reg!`
    -- reading a command-backed register. It only reports, so it takes nothing.)
    if not o.free and not ed.claim then ed.claim = j end

    local outf, errf = path.tmp(), path.tmp()
    sys.setenv("LVI_BUSY", j.token); set_env(o.env)
    local sf = script(cmd, o.tty)            -- the helper has startup's environment
    local inner
    if o.tty and (inf or o.capture) then     -- the helper gives it the terminal; redirect inside
      inner = sf
      sf = script(("sh %s%s%s"):format(sys.shq(inner),
        inf and " <" .. sys.shq(inf) or "", o.capture and " >" .. sys.shq(outf) or ""))
    end
    local function run()
      if o.tty then
        sys.write(req_fd, ("%d %s\n"):format(j.id, sf))
      else
        os.execute(("( sh %s <%s >%s 2>%s; echo %d $? >%s ) & echo $! >%s"):format(
          sys.shq(sf), sys.shq(inf or "/dev/null"), sys.shq(outf), sys.shq(errf),
          j.id, sys.shq(donef), sys.shq(j.pidf)))
      end
      sys.setenv("LVI_BUSY", ""); clear_env(o.env)
      ed.sleep(function() return j.code end, j)
    end

    if o.tty then
      if o.capture then
        ed.with_tty(run, o.keep)
      else
        ed.with_tty(function()
          run()
          if o.prompt then
            local note = (j.code ~= 0) and (" [exit " .. j.code .. "]") or ""
            sys.write(1, "\r\n\27[7m-- Press ENTER to continue" .. note .. " --\27[0m")
            ed.wait_key()
          end
        end, o.keep)
      end
      ed.tty_job = nil
    else
      run()
    end
    if ed.claim == j then ed.claim = nil end
    unsay(j)

    local out, err = slurp(outf), slurp(errf)
    for _, p in ipairs({ sf, outf, errf, j.pidf }) do os.remove(p) end
    if inner then os.remove(inner) end
    if inf then os.remove(inf) end
    ed.settle()
    if j.cancelled then return (j.code ~= 0) and j.code or 1, out, "cancelled" end
    return j.code, out, err
  end

  -- Wait for any key without interpreting it (Press-ENTER, a full screen of
  -- output). The poll loop clears want_key when one arrives.
  function ed.wait_key()
    ed.want_key = true
    ed.sleep(function() return not ed.want_key end)
  end

  -- Start the terminal helper. SIGINT and SIGQUIT are ignored only AFTER it is
  -- spawned: sh cannot restore a signal that was ignored when it started, and
  -- its children need theirs. We ignore them because Ctrl-C at a :! child
  -- reaches the whole process group, us included.
  function ed.start_helper()
    ed.helper = io.popen(([[trap : INT QUIT
      while read -r id s; do
        sh "$s" </dev/tty
        echo "$id $?" >%s
      done <%s]]):format(sys.shq(donef), sys.shq(reqf)), "w")
    sys.ignore_interrupts()
  end
end

return M
