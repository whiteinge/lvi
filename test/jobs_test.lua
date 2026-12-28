-- Tests for jobs.lua, against real headless views over their sockets.
-- Run: luajit test/jobs_test.lua
--
-- The rule under test: a command waits its turn and nobody else's; it fails only
-- if it would be waiting on itself. A client that waits forever is the bug these
-- exist to catch, so every client runs under a deadline. The terminal half (:!,
-- Press-ENTER, Ctrl-C, typeahead) needs a tty and is not covered here.
package.path = "vendor/lust/?.lua;./?.lua;" .. package.path

local lust = require("lust")
local describe, it, expect = lust.describe, lust.it, lust.expect
local sys    = require("sys")
local path   = require("path")

local function write(p, s) local f = assert(io.open(p, "w")); f:write(s); f:close() end
local function read(p)
  local f = io.open(p, "r"); if not f then return nil end
  local s = f:read("*a"); f:close(); return s
end
local function wait_for(test)
  for _ = 1, 100 do
    if test() then return true end
    os.execute("sleep 0.05")
  end
  return false
end
sys.setenv("LVI_SOCK", ""); sys.setenv("LVI_BUSY", "")   -- we are an outsider
sys.setenv("LVIRC", "/dev/null")                         -- not your rc, with its hooks and registers

-- `luajit` with a deadline: `timeout` is not on macOS or BSD, so perl's alarm.
local LVI = "perl -e 'alarm 8; exec @ARGV' luajit lvi"

-- Start a view on TEXT, run fn(view), then shut it down whatever happened.
-- view(...) sends commands and returns stdout and whether they all succeeded;
-- view.start(...) does it in the background and returns a poll for its output.
local function with_view(text, fn)
  local file = path.tmp(); write(file, text)
  local p = io.popen(("luajit lvi %s </dev/null >/dev/null 2>&1 & echo $!"):format(file))
  local wid = p:read("*l"); p:close()
  local sock = path.socket(wid)
  assert(wait_for(function() return os.execute("test -S " .. sock) == 0 end), "view did not start")
  local function line(cmds)
    local q = {}
    for i, c in ipairs(cmds) do q[i] = sys.shq(c) end
    return ("%s -w %s -- %s"):format(LVI, wid, table.concat(q, " "))
  end
  local v = { wid = wid, tmp = {} }
  setmetatable(v, { __call = function(_, ...)
    local h = io.popen(line({ ... }) .. " 2>&1; echo \"rc=$?\"")
    local out = h:read("*a"); h:close()
    local body, rc = out:match("^(.-)rc=(%d+)\n$")
    return (body:gsub("\n$", "")), rc == "0"
  end })
  function v.start(...)
    local o = path.tmp(); v.tmp[#v.tmp + 1] = o
    os.execute(("( %s >%s.part 2>&1; mv %s.part %s ) &"):format(line({ ... }), o, o, o))
    return function() return read(o) end
  end
  -- A command line for a child of the view to call back with.
  v.back = LVI .. ' -w "$LVI_WID"'
  local ok, err = pcall(fn, v)
  os.execute("kill " .. wid .. " 2>/dev/null"); sys.unlink(sock); path.reap_sidecars(sock)
  os.remove(file); for _, t in ipairs(v.tmp) do os.remove(t) end
  if not ok then error(err, 0) end
end

describe("waiting your turn", function()
  it("answers reads while a filter runs, and applies an outside edit after it", function()
    with_view("b\na\n", function(v)
      local filter = v.start("%!sleep 1; sort")
      os.execute("sleep 0.3")
      local edit = v.start("1d")
      os.execute("sleep 0.2")
      expect((v("%p"))).to.equal("b\na")               -- answered, filter still running
      expect(edit()).to_not.exist()                     -- the edit is waiting
      wait_for(filter); wait_for(edit)
      expect((v("%p"))).to.equal("b")                   -- sorted, then line 1 deleted
    end)
  end)

  it("lets others edit during :run, whose output goes nowhere", function()
    with_view("a\nb\n", function(v)
      local run = v.start("run sleep 1; echo done")
      os.execute("sleep 0.3")
      v("1d")
      expect(run()).to_not.exist()
      expect((v("%p"))).to.equal("b")
      wait_for(run); expect(run()).to.equal("done\n")
    end)
  end)

  it("hands :run a typed range, for that run only", function()
    with_view("a\nb\nc\n", function(v)
      expect((v('2,$run echo "$LVI_LINE1-$LVI_LINE2"'))).to.equal("2-3")
      expect((v('run echo "$LVI_LINE1-$LVI_LINE2"'))).to.equal("-")
    end)
  end)

  it("keeps a connection's own commands in order", function()
    with_view("a\n", function(v)
      expect((v("run sleep 0.3; echo one", "echo two"))).to.equal("one\ntwo")
    end)
  end)

  it("runs what a client queued before hanging up", function()
    with_view("a\nb\nc\n", function(v)
      local filter = v.start("%!sleep 0.6; cat")
      os.execute("sleep 0.2")
      os.execute(("luajit lvi -w %s -d -- 1d 1d"):format(v.wid))
      wait_for(filter)
      expect((v("%p"))).to.equal("c")
    end)
  end)

  it("holds a quit until nothing is running", function()
    with_view("a\n", function(v)
      local run = v.start("run sleep 0.6; echo finished")
      os.execute("sleep 0.2")
      v("q!"); wait_for(run)
      expect(run()).to.equal("finished\n")
    end)
  end)

  -- :run leaves the buffer free, so a filter from elsewhere can start under it. The
  -- keys left over from the map must then wait for the filter as well.
  it("holds the rest of a map while another source filters", function()
    with_view("d\nc\nb\na\n", function(v)
      local map = v.start("normal :run sleep 0.6\rdd")
      os.execute("sleep 0.2")
      local filter = v.start("%!sleep 1; sort")
      os.execute("sleep 0.7")
      expect((v("%p"))).to.equal("d\nc\nb\na")         -- :run is over, the filter is not
      wait_for(filter); wait_for(map)
      expect((v("%p"))).to.equal("b\nc\nd")            -- sorted, then dd
    end)
  end)
end)

describe("a child calling back", function()
  it("reads and edits its view from :run", function()
    with_view("a\nb\n", function(v)
      local out, ok = v(("run %s -- 1p 1d"):format(v.back))
      expect(ok).to.equal(true); expect(out).to.equal("a")
      expect((v("%p"))).to.equal("b")
    end)
  end)

  it("reads its view from a filter", function()
    with_view("a\nb\n", function(v)
      v(("1!%s -- 2p"):format(v.back))
      expect((v("%p"))).to.equal("b\nb")
    end)
  end)

  it("is refused an edit the filter itself is holding up", function()
    with_view("a\nb\n", function(v)
      local out, ok = v(("%%!%s -- 1d"):format(v.back))
      expect(ok).to.equal(false)
      expect(out:find("change the buffer", 1, true)).to.exist()
      expect((v("%p"))).to.equal("a\nb")
    end)
  end)

  it("is refused through a :run of its own", function()      -- a job inside a job
    with_view("a\nb\n", function(v)
      local inner = ('run %s -- 1d'):format(LVI .. ' -w "$LVI_WID"')
      local _, ok = v(("%%!%s -- %s"):format(v.back, sys.shq(inner)))
      expect(ok).to.equal(false)
      expect((v("%p"))).to.equal("a\nb")
    end)
  end)

  it("queues a detached edit instead", function()
    with_view("a\nb\n", function(v)
      v(("%%!%s -d -- 1d; cat"):format(v.back))
      expect(wait_for(function() return v("%p") == "b" end)).to.equal(true)
    end)
  end)

  it("is refused a quit it is itself holding up", function()
    with_view("a\n", function(v)
      local out, ok = v(("run %s -- q!"):format(v.back))
      expect(ok).to.equal(false); expect(out:find("can't quit", 1, true)).to.exist()
      expect((v("%p"))).to.equal("a")
    end)
  end)

  it("carries a token only in a child that is waited for", function()
    with_view("a\n", function(v)
      expect((v('run echo "$LVI_BUSY"'))).to.equal(v.wid .. ".1")
      local o = path.tmp(); v.tmp[1] = o
      v(('bg echo "[$LVI_BUSY]" >%s'):format(o))
      wait_for(function() return (read(o) or "") ~= "" end)
      expect(read(o)).to.equal("[]\n")
    end)
  end)
end)

describe("jobs under a view", function()
  it("gives a motion the present context, not an earlier hook's", function()
    with_view("a\nb\nc\n", function(v)
      local o = path.tmp(); v.tmp[1] = o
      v("on write true", ([[motion * echo "$LVI_LINE[$LVI_EVENT]" >%s; :]]):format(o), "w", "3", "normal *")
      expect(read(o)).to.equal("3[]\n")
    end)
  end)

  it("gives a text object its marks and blanks them after", function()
    with_view("a\nb\nc\n", function(v)
      v('textobj m printf "line %d %d" $(printf "%s\\n" "$LVI_MARKS" | sed -n "s/^a //p" | cut -d" " -f1) 2; true',
        "2", "mark a", "1", "normal dim")
      expect((v('run echo "[$LVI_MARKS]"'))).to.equal("[]")
      expect((v("%p"))).to.equal("a\nc")
    end)
  end)

  it("tells a hook its event and mark, and nobody else", function()
    with_view("a\n", function(v)
      local o = path.tmp(); v.tmp[1] = o
      v(([[on markset echo "$LVI_EVENT $LVI_MARK" >%s]]):format(o), "normal mQ")
      wait_for(function() return (read(o) or "") ~= "" end)
      expect(read(o)).to.equal("markset Q\n")
      expect((v('run echo "[$LVI_EVENT$LVI_MARK]"'))).to.equal("[]")
    end)
  end)

  -- The keys after the waiting command are in the funnel all the while. A request
  -- from the child must not take them for its own and wait for the keyboard.
  it("answers a child while keys are queued behind the command", function()
    with_view("a\nb\n", function(v)
      v(("normal :run %s -- 1d\rx"):format(v.back))
      expect((v("%p"))).to.equal("")
    end)
  end)

  it("holds the next key until a g@ operator is done", function()
    with_view("a\nb\nc\n", function(v)
      v(([[set operatorfunc=sleep 0.3; %s -- "${LVI_LINE1},${LVI_LINE2}s/^/#/"]]):format(v.back))
      v("1", "normal g@jdd")
      expect((v("%p"))).to.equal("#b\nc")
      v("u"); expect((v("%p"))).to.equal("#a\n#b\nc")    -- the operator is its own undo step
      expect((v('run echo "[$LVI_LINE1$LVI_KIND]"'))).to.equal("[]")
    end)
  end)

  it("pipes registers through their backend", function()
    with_view("a\nb\n", function(v)
      local o = path.tmp(); v.tmp[1] = o
      v(("register + read echo clip write cat >%s"):format(o), 'normal "+yy', 'normal "+p')
      expect(read(o)).to.equal("a\n")
      expect((v("%p"))).to.equal("a\nclip\nb")
    end)
  end)
end)

-- The notice needs a tty to appear, so call it as the poll loop would.
describe("the waiting notice", function()
  local jobs, editor = require("jobs"), require("editor")
  local function during(before, after)
    local ed = editor.new_ed()
    ed.wid, ed.sock_path, ed.loop_live = "t", path.tmp(), true
    jobs.attach(ed)
    ed.interp = coroutine.create(function() ed.exec("true", { free = true }) end)
    assert(coroutine.resume(ed.interp))
    local _, j = ed.kb_blocked()
    ed.message = before
    ed.say_waiting(j)
    expect(ed.message:find("waiting for: true", 1, true)).to.exist()
    if after then ed.message = after end
    while not j.code do sys.poll({ ed.done_fd }, 1000); ed.read_done() end
    ed.run_waiters(function(co) assert(coroutine.resume(co)) end)
    path.reap_sidecars(ed.sock_path)
    return ed.message
  end
  it("goes when the job ends", function() expect(during(nil)).to_not.exist() end)
  it("leaves a message the job sent after it", function()
    expect(during(nil, "hello")).to.equal("hello")
  end)
  it("puts back one the job sent before it", function()
    expect(during("hello")).to.equal("hello")
  end)
end)

os.exit(lust.errors == 0 and 0 or 1)
