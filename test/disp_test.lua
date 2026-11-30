-- Tests for disp.lua (display geometry). Run: luajit test/disp_test.lua
package.path = "vendor/lust/?.lua;./?.lua;" .. package.path

local lust = require("lust")
local disp = require("disp")
local describe, it, expect = lust.describe, lust.it, lust.expect

local E = "\195\169"       -- 'é' U+00E9, 2 bytes, width 1
local CJK = "\228\184\150" -- '世' U+4E16, 3 bytes, width 2

describe("disp", function()
  it("expands tabs to the next tab stop", function()
    expect(disp.expand("a\tb", 4)).to.equal("a   b") -- 'a' at 0, tab -> col 4
    expect(disp.expand("\tx", 4)).to.equal("    x")
    expect(disp.expand("abc", 4)).to.equal("abc")    -- untouched when no tab
  end)

  it("computes the display column of a byte (dispcol)", function()
    expect(disp.dispcol("a\tb", 4, 3)).to.equal(4)   -- 'b' sits at col 4
    expect(disp.dispcol("abc", 8, 1)).to.equal(0)
    expect(disp.dispcol("abc", 8, 3)).to.equal(2)
  end)

  it("wraps into segments no wider than W", function()
    expect(disp.segments("abcdef", 3, 8)).to.equal({ "abc", "def" })
    expect(disp.segments("ab", 5, 8)).to.equal({ "ab" })
    expect(disp.segments("", 3, 8)).to.equal({ "" })
  end)

  it("counts segments (nsegs)", function()
    expect(disp.nsegs("abcdef", 3, 8)).to.equal(2)
    expect(disp.nsegs("", 3, 8)).to.equal(1)
    expect(disp.nsegs("abcd", 4, 8)).to.equal(1)
  end)

  it("locates a byte's (sub-row, col) under wrapping", function()
    local s1, c1 = disp.locate("abcdef", 3, 8, 4) -- 'd' starts row 1
    expect(s1).to.equal(1); expect(c1).to.equal(0)
    local s2, c2 = disp.locate("abcdef", 3, 8, 1)
    expect(s2).to.equal(0); expect(c2).to.equal(0)
    local s3 = select(1, disp.locate("abc", 3, 8, 4)) -- cursor past a full row
    expect(s3).to.equal(1)
  end)

  it("finds the byte at a display column (tab-aware)", function()
    expect(disp.byte_at_dispcol("abc", 8, 0)).to.equal(1)
    expect(disp.byte_at_dispcol("abc", 8, 2)).to.equal(3)
    expect(disp.byte_at_dispcol("a\tb", 8, 4)).to.equal(2) -- inside the tab
    expect(disp.byte_at_dispcol("a\tb", 8, 8)).to.equal(3) -- 'b' after the tab
  end)

  it("maps a visual position back to a byte (byteat, inverse of locate)", function()
    expect(disp.byteat("abcdef", 3, 8, 1, 0)).to.equal(4) -- row 1, col 0 -> 'd'
    expect(disp.byteat("abcdef", 3, 8, 0, 1)).to.equal(2) -- 'b'
    expect(disp.byteat("abcdef", 3, 8, 1, 5)).to.equal(6) -- past row -> last ('f')
    expect(disp.byteat("", 3, 8, 0, 0)).to.equal(1)
  end)

  describe("linebreak (wrap only at whitespace)", function()
    it("breaks at the last space instead of mid-word", function()
      -- W=8: hard wrap splits "world" mid-word; linebreak keeps it whole.
      expect(disp.segments("hello world", 8, 8)).to.equal({ "hello wo", "rld" })
      expect(disp.segments("hello world", 8, 8, true)).to.equal({ "hello ", "world" })
    end)

    it("keeps trailing spaces on the upper row", function()
      -- the run of spaces stays with the word it followed; the next row starts
      -- clean at the following word (Vim's rule).
      expect(disp.segments("foo bar baz", 7, 8, true)).to.equal({ "foo ", "bar baz" })
    end)

    it("hard-breaks a word longer than the width (no break point)", function()
      expect(disp.nsegs("antidisestablish", 5, 8, true)).to.equal(4) -- 16 / 5
      expect(disp.segments("antidisestab", 5, 8, true))
        .to.equal({ "antid", "isest", "ab" })
    end)

    it("locates and inverts consistently under linebreak", function()
      -- 'w' begins row 1; the space before it stays at the end of row 0.
      local s, c = disp.locate("hello world", 8, 8, 7, true)
      expect(s).to.equal(1); expect(c).to.equal(0)
      local ssp, csp = disp.locate("hello world", 8, 8, 6, true)  -- the space
      expect(ssp).to.equal(0); expect(csp).to.equal(5)
      expect(disp.byteat("hello world", 8, 8, 1, 0, true)).to.equal(7) -- inverse -> 'w'
    end)
  end)

  describe("UTF-8", function()
    it("measures display width (narrow vs wide)", function()
      expect(disp.width(E, 8)).to.equal(1)          -- 'é' 2 bytes, 1 cell
      expect(disp.width(CJK, 8)).to.equal(2)        -- '世' 3 bytes, 2 cells
      expect(disp.width("a" .. E .. "b", 8)).to.equal(3)
    end)
    it("navigates by character", function()
      local s = "a" .. E .. "b"                     -- bytes: a=1, é=2..3, b=4
      expect(disp.next_char(s, 1)).to.equal(2)
      expect(disp.next_char(s, 2)).to.equal(4)
      expect(disp.prev_char(s, 4)).to.equal(2)
      expect(disp.last_char(s)).to.equal(4)
    end)
    it("dispcol / byte_at_dispcol account for wide chars", function()
      local s = "a" .. CJK .. "b"                   -- a@0, 世@1(w2), b@3
      expect(disp.dispcol(s, 8, 5)).to.equal(3)     -- 'b' is byte 5, col 3
      expect(disp.byte_at_dispcol(s, 8, 1)).to.equal(2) -- col 1 -> 世
      expect(disp.byte_at_dispcol(s, 8, 3)).to.equal(5) -- col 3 -> b
    end)
    it("wrapping keeps multibyte chars whole", function()
      local segs = disp.segments(E .. E .. E, 2, 8) -- three 1-cell chars, W=2
      expect(#segs).to.equal(2)
      expect(segs[1]).to.equal(E .. E)
      expect(segs[2]).to.equal(E)
    end)
  end)

  describe("slice highlight overlay", function()
    it("leaves a styleless interval as plain text (un-themed = invisible)", function()
      local out = disp.slice("hello", 8, 0, 20, { { 0, 3 } })   -- cols 0..2, no sgr
      expect(out).to.equal("hello")
    end)
    it("uses a group's SGR params when the interval carries them", function()
      local out = disp.slice("hello", 8, 0, 20, { { 0, 3, "38;5;2;1" } })
      expect(out).to.equal("\27[38;5;2;1mhel\27[0mlo")
    end)
    it("resets and re-opens between touching intervals of different styles", function()
      local out = disp.slice("abcd", 8, 0, 20, { { 0, 2, "31" }, { 2, 4, "32" } })
      expect(out).to.equal("\27[31mab\27[0m\27[32mcd\27[0m")
    end)
    it("emits nothing extra with no intervals", function()
      expect(disp.slice("hello", 8, 0, 20, nil)).to.equal("hello")
    end)
  end)

  -- A control byte in the buffer (an ANSI-coloured capture, a ^L page break)
  -- must never reach the terminal raw; it draws in caret notation, two columns,
  -- and every width/cursor measurement agrees on that.
  describe("control bytes", function()
    it("slice draws caret notation, never the raw byte", function()
      local out = disp.slice("a\27b\7c\127d\0e", 8, 0, 20, nil)
      expect(out).to.equal("a^[b^Gc^?d^@e")
      expect(out:find("\27", 1, true)).to.be(nil)
    end)
    it("expand substitutes them too (the multi-line output pager)", function()
      expect(disp.expand("a\27b", 8)).to.equal("a^[b")
      expect(disp.expand("plain", 8)).to.equal("plain")   -- fast path still returns as-is
    end)
    it("counts two columns each, in every measurement", function()
      expect(disp.width("a\27b\7c", 8)).to.equal(7)
      expect(disp.dispcol("a\27b", 8, 3)).to.equal(3)     -- 'b' is at column 3
      expect(disp.byte_at_dispcol("a\27b", 8, 1)).to.equal(2)
      expect(disp.byte_at_dispcol("a\27b", 8, 2)).to.equal(2) -- both cells are the byte
      expect(disp.byte_at_dispcol("a\27b", 8, 3)).to.equal(3)
    end)
    it("wraps the pair whole", function()
      expect(disp.nsegs("ab\27", 3, 8)).to.equal(2)       -- ^[ won't fit after "ab"
      expect(disp.segments("ab\27", 3, 8)[2]).to.equal("^[")
    end)
    it("clips at a window edge per cell", function()
      expect(disp.slice("ab\27cd", 8, 0, 3, nil)).to.equal("ab^")
      expect(disp.slice("ab\27cd", 8, 3, 3, nil)).to.equal("[cd")
    end)
    it("styles the pair with the SpecialKey SGR, on top of any interval", function()
      expect(disp.slice("a\13", 8, 0, 5, nil, "36")).to.equal("a\27[36m^M\27[0m")
      expect(disp.slice("a\13", 8, 0, 5, { { 0, 3, "7" } }, "36"))
        .to.equal("\27[7ma\27[0m\27[7;36m^M\27[0m")
      expect(disp.slice("a\13", 8, 0, 5, nil, nil)).to.equal("a^M")  -- un-themed: plain
    end)
  end)

  -- Bytes that are not part of a well-formed char get the same stand-in
  -- treatment: raw, a terminal draws them as nothing or a blank, so damage read
  -- as whitespace. One picture per bad BYTE -- that is how many x it takes.
  describe("invalid UTF-8 bytes", function()
    local FFFD = "\239\191\189"
    local DMG  = "since\128\148 local"      -- an em-dash with its lead byte sliced off
    it("seqlen accepts well-formed chars and rejects the rest", function()
      expect(disp.seqlen(E, 1)).to.equal(2)
      expect(disp.seqlen(CJK, 1)).to.equal(3)
      expect(disp.seqlen("a", 1)).to.equal(1)
      expect(disp.seqlen("\128", 1)).to.be(nil)        -- stray continuation byte
      expect(disp.seqlen("\226b", 1)).to.be(nil)       -- lead byte, no continuation
      expect(disp.seqlen("\226\128", 1)).to.be(nil)    -- truncated 3-byte char
      expect(disp.seqlen("\192\175", 1)).to.be(nil)    -- overlong '/'
      expect(disp.seqlen("\237\160\128", 1)).to.be(nil)-- UTF-16 surrogate half
      expect(disp.seqlen("\248\128\128\128", 1)).to.be(nil) -- F8: never a lead byte
    end)
    it("slice draws one U+FFFD per bad byte, never the raw byte", function()
      expect(disp.slice(DMG, 8, 0, 40, nil)).to.equal("since" .. FFFD .. FFFD .. " local")
      expect(disp.slice("a\226bc", 8, 0, 40, nil)).to.equal("a" .. FFFD .. "bc")
    end)
    it("expand substitutes them too (the multi-line output pager)", function()
      expect(disp.expand(DMG, 8)).to.equal("since" .. FFFD .. FFFD .. " local")
      expect(disp.expand("a" .. E .. "b", 8)).to.equal("a" .. E .. "b")  -- good text intact
    end)
    it("counts one column per bad byte", function()
      expect(disp.width(DMG, 8)).to.equal(13)             -- 'since' 5 + 2 + ' local' 6
      expect(disp.dispcol(DMG, 8, 8)).to.equal(7)         -- the space sits past both
    end)
    it("navigates a bad byte as one char, in both directions", function()
      expect(disp.next_char(DMG, 6)).to.equal(7)          -- over the first bad byte
      expect(disp.next_char(DMG, 7)).to.equal(8)
      expect(disp.prev_char(DMG, 8)).to.equal(7)          -- back onto the second, not to 'e'
      expect(disp.prev_char(DMG, 7)).to.equal(6)
      -- A truncated lead byte must not let a step jump the good chars behind it.
      expect(disp.next_char("a\226bc", 2)).to.equal(3)
      expect(disp.last_char("ab\226")).to.equal(3)
    end)
  end)
end)

os.exit(lust.errors == 0 and 0 or 1)
