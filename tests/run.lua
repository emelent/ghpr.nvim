-- nvim --headless --clean -u NONE -l tests/run.lua
vim.opt.rtp:prepend(vim.fn.getcwd())
vim.o.columns, vim.o.lines = 160, 45
local diff, gh = require("ghpr.diff"), require("ghpr.gh")
local tests, eq = {}, vim.deep_equal
local function check(got, want, what)
  if not eq(got, want) then
    error(("%s\n  got:  %s\n  want: %s"):format(what or "", vim.inspect(got), vim.inspect(want)), 2)
  end
end
local function test(name, fn) tests[#tests + 1] = { name, fn } end

local sample = table.concat({
  "diff --git a/src/app/main.lua b/src/app/main.lua", "index 1..2 100644",
  "--- a/src/app/main.lua", "+++ b/src/app/main.lua",
  "@@ -1,3 +1,4 @@", " local a = 1", "-local b = 2", "+local b = 3", "+local c = 4", " return a",
  "@@ -10,2 +11,1 @@ fn", " x()", "--- dashes",
  'diff --git "a/caf\\303\\251.txt" "b/caf\\303\\251.txt"', "new file mode 100644",
  "--- /dev/null", '+++ "b/caf\\303\\251.txt"', "@@ -0,0 +1 @@", "+hi", "\\ No newline at end of file",
  "diff --git a/old name.md b/new name.md", "similarity index 100%", "rename from old name.md", "rename to new name.md",
  "diff --git a/logo.png b/logo.png", "Binary files a/logo.png and b/logo.png differ", "",
}, "\n")
local before = "local a = 1\nlocal b = 2\nreturn a\n4\n5\n6\n7\n8\n9\nx()\n-- dashes\n"
local after = "local a = 1\nlocal b = 3\nlocal c = 4\nreturn a\n4\n5\n6\n7\n8\n9\nx()\n"

test("parse", function()
  local f = diff.parse(sample)
  check(#f, 4)
  check({ f[1].path, f[1].additions, f[1].deletions, #f[1].hunks }, { "src/app/main.lua", 2, 2, 2 })
  check(f[1].hunks[2].lines[2], { kind = "del", old = 11, text = "-- dashes", hunk = 2 })
  check({ f[2].path, f[2].status, f[2].additions }, { "café.txt", "added", 1 })
  check({ f[3].old_path, f[3].path, f[3].status }, { "old name.md", "new name.md", "renamed" })
  check(f[4].binary, true)
end)

test("expand rebuilds both versions of the file", function()
  local lines = diff.expand(diff.parse(sample)[1], after)
  local old, new = {}, {}
  for _, l in ipairs(lines) do
    if l.old then check(#old + 1, l.old); old[#old + 1] = l.text end
    if l.new then check(#new + 1, l.new); new[#new + 1] = l.text end
  end
  check(table.concat(old, "\n") .. "\n", before)
  check(table.concat(new, "\n") .. "\n", after)
end)

test("words", function()
  local rows = diff.rows(diff.parse(sample)[1], {})
  check({ rows[4].line.words, rows[5].line.words, rows[6].line.words }, { { { 10, 11 } }, { { 10, 11 } } })
  check(rows[8], { kind = "gap", text = "▸ 6 unchanged lines" })
  check(diff.words("abc", "xyz"), nil, "nothing in common")
  check(diff.words("", "text"), nil, "a blank line that got text")
  check(diff.words("text", ""), nil, "a line that was blanked")
end)

test("highlights", function()
  local hl = require("ghpr.hl")
  local function get(name) return vim.api.nvim_get_hl(0, { name = name }) end
  vim.o.termguicolors = true
  vim.api.nvim_set_hl(0, "GhprNote", { fg = 0x123456 })
  vim.api.nvim_set_hl(0, "Normal", { fg = 0xffffff, bg = 0x000000 })
  hl.setup()
  local panel = get("GhprPanel").bg
  vim.api.nvim_set_hl(0, "Normal", { fg = 0x000000, bg = 0xffffff })
  hl.setup()
  check(get("GhprPanel").bg ~= panel, true, "follows the colorscheme")
  check(get("GhprNote").fg, 0x123456, "the user's own colour stays")
end)

test("comment targets", function()
  local f = diff.parse(sample)[1]
  local rows = diff.rows(f, {})
  -- 1 file, 2 hunk, 3 a, 4 -b, 5 +b, 6 +c, 7 return, 8 gap, 9 hunk, 10 x, 11 -dashes
  check(diff.comment_target(rows, 1, 1), { file = true })
  check(diff.comment_target(rows, 4, 4), { side = "LEFT", line = 2 })
  check(diff.comment_target(rows, 4, 6), { side = "RIGHT", line = 3, start_side = "LEFT", start_line = 2 })
  check(diff.comment_target(rows, 2, 3), { side = "RIGHT", line = 1 })
  check((diff.comment_target(rows, 3, 10)), nil)
  check((diff.comment_target(rows, 2, 2)), nil)
  local split = diff.rows(f, { split = true })
  check(diff.comment_target(split, 3, 3, "left"), { side = "LEFT", line = 1 })
  check((diff.comment_target(split, 5, 5, "left")), nil, "filler")
  local full = diff.rows(f, { content = after })
  local outside = diff.find_row(full, "RIGHT", 7)
  check((diff.comment_target(full, outside, outside)), nil, "outside the diff")
end)

test("refs", function()
  check({ gh.parse_ref("#12") }, { 12 })
  check({ gh.parse_ref("a/b#3") }, { 3, "a/b" })
  check({ gh.parse_ref("https://github.com/a/b.c/pull/9/files") }, { 9, "a/b.c" })
  check(gh.parse_ref("nope"), nil)
end)

test("wrap", function()
  local wrap = require("ghpr.threads").wrap
  check(wrap("one two three", 8), { "one two", "three" })
  check(wrap("abcdefghij", 4), { "abcd", "efgh", "ij" })
  check(wrap("", 10), { "" })
end)

test("checkout state", function()
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, "p")
  local function git(...)
    local r = vim.system({ "git", "-C", root, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", ... }, { text = true }):wait()
    assert(r.code == 0, r.stderr)
    return vim.trim(r.stdout)
  end
  local function state(oid)
    local got
    gh.checkout_state(root, { headRefOid = oid, headRefName = "feat" }, function(s) got = s end)
    vim.wait(5000, function() return got end, 5)
    return got
  end
  git("init", "-q", "-b", "main")
  git("commit", "-q", "--allow-empty", "-m", "one")
  git("checkout", "-q", "-b", "feat")
  git("commit", "-q", "--allow-empty", "-m", "two")
  local head = git("rev-parse", "HEAD")
  check(state(head), "ok")
  git("commit", "-q", "--allow-empty", "-m", "local work")
  check(state(head), "ok", "ahead")
  check(state(("1"):rep(40)), "behind", "commit not fetched yet")
  git("checkout", "-q", "main")
  check(state(head), "missing")
end)

-- The whole UI against a fake GitHub.
local calls = {}
local function fake()
  local none = vim.fn.tempname() -- no notes, and never the user's own
  require("ghpr.notes").file = function() return none end
  local function thread(id, line, extra)
    return vim.tbl_extend("force", { id = id, path = "src/app/main.lua", line = line, side = "RIGHT", resolved = false,
      comments = { { id = 7, author = "me", body = "hello **there**", created = "2026-01-02T03:04:05Z" } } }, extra or {})
  end
  gh.view = function(_, n, cb) cb(nil, { id = "PR", number = n, title = "A 100% title", state = "OPEN", url = "u", baseRefName = "main",
    baseRefOid = "b", headRefName = "feat", headRefOid = "h", author = { login = "bob" }, latestReviews = { { author = { login = "amy" }, state = "APPROVED" } } }) end
  gh.files = function(_, _, cb) cb(nil, diff.parse(sample)) end
  gh.threads = function(_, _, cb) cb(nil, { thread("T1", 2), thread("T2", nil, { outdated = true, original_line = 5 }), thread("T3", 11, { resolved = true }) }) end
  gh.checkout_state = function(_, _, cb) cb("missing") end
  gh.viewed = function(_, _, cb) cb(nil, {}) end
  gh.current_user = function(cb) cb(nil, "me") end
  gh.merge_base = function(_, _, _, cb) cb(nil, "base") end
  gh.content = function(_, _, sha, _, cb) cb(nil, sha == "h" and after or before) end
  for _, name in ipairs({ "set_viewed", "set_resolved", "add_comment", "reply" }) do
    gh[name] = function(...) local a = { ... }; calls[#calls + 1] = { name, unpack(a, 1, #a - 1) }; a[#a](nil) end
  end
  vim.notify = function(msg, level) if level == vim.log.levels.ERROR then error(msg) end end
end
local function press(keys) vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false) end

test("review session", function()
  fake()
  local said = {}
  vim.notify = function(msg, level) if level == vim.log.levels.ERROR then error(msg) end said[#said + 1] = msg end
  local s = require("ghpr").open("o/r", 1)
  local function goto_line(side, num) vim.api.nvim_set_current_win(s.main_win); s:goto_row(diff.find_row(s.rows, side, num)) end
  check(s:current().path, "src/app/main.lua")
  check(said, {}, "opening a review warns about nothing")
  check(#s.placed[1], 1, "outdated thread sits on the file row")
  local ns = vim.api.nvim_get_namespaces()
  check(#vim.api.nvim_buf_get_extmarks(s.main_buf, ns.ghpr_syntax, 0, -1, {}) > 5, true, "syntax colours")
  vim.cmd.redraw()

  check(vim.o.showtabline, 0, "no tab line")
  check(require("ghpr.session").columns[s.main_buf].active, 1, "the hunk's rail is lit")
  s:goto_row(8)
  press("<CR>")
  check(s.full, true, "<CR> on the unchanged lines shows them")
  press("F")

  goto_line("RIGHT", 2)
  press("Vjc")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "looks", "odd" })
  press("<C-s>")
  vim.wait(20)
  check(calls[#calls], { "add_comment", "o/r", 1, "h", "src/app/main.lua", { side = "RIGHT", line = 3, start_side = "RIGHT", start_line = 2 }, "looks\nodd" })
  check(vim.api.nvim_get_current_win(), s.main_win, "input closed")

  goto_line("RIGHT", 2)
  press("r")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "ok" })
  vim.cmd("stopinsert | wq")
  vim.wait(20)
  check(calls[#calls], { "reply", "o/r", 1, 7, "ok" })
  check(vim.api.nvim_win_is_valid(s.main_win), true, ":wq only closes the input")

  goto_line("RIGHT", 2)
  press("x")
  check(calls[#calls], { "set_resolved", "T1", true })

  press("s")
  check(vim.api.nvim_win_is_valid(s.left_win), true)
  check(vim.api.nvim_buf_line_count(s.left_buf), vim.api.nvim_buf_line_count(s.main_buf))
  vim.cmd.redraw()
  vim.api.nvim_set_current_win(s.left_win)
  s:goto_row(diff.find_row(s.rows, "LEFT", 2))
  press("c")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "left" })
  press("<C-s>")
  vim.wait(20)
  check(calls[#calls][6], { side = "LEFT", line = 2 })

  goto_line("RIGHT", 2)
  press("F")
  check(diff.find_row(s.rows, "RIGHT", 7) ~= nil, true, "whole file shown")
  check(s:position(), { side = "RIGHT", num = 2 }, "cursor kept")
  press("F")
  press("s")
  check(s.left_win, nil)

  local root = vim.fn.tempname()
  s.root = root
  press("o")
  check(said[#said], "Can't open main.lua, it is not in your checkout, run: gh pr checkout 1")
  vim.fn.mkdir(root .. "/src/app", "p")
  vim.fn.writefile(diff.split_lines(after), root .. "/src/app/main.lua")
  s.root = root
  for _, case in ipairs({ { "RIGHT", 3, 3 }, { "LEFT", 2, 2 } }) do
    goto_line(case[1], case[2])
    press("o")
    check(vim.fn.expand("%:t"), "main.lua", "o opens the file")
    check({ vim.fn.line("."), vim.bo.buftype, vim.bo.modifiable }, { case[3], "", true })
    check(said[#said], "This may not match the diff, run: gh pr checkout 1")
    vim.cmd("tabclose")
    check(vim.api.nvim_get_current_tabpage(), s.tab, "back in the review")
  end

  local before_open = #said
  gh.checkout_state = function(_, _, cb) cb("ok") end
  press("o")
  check(#said, before_open, "no warning on the right branch")
  vim.cmd("tabclose")

  goto_line("RIGHT", 2)
  press("]t")
  check(s.rows[s:cursor_row()].line.new, 11)
  press("]f")
  check(s:current().path, "café.txt")
  press("[f")
  press("m")
  check(calls[#calls], { "set_viewed", "PR", { "src/app/main.lua" }, true })
  check(vim.api.nvim_get_current_win(), s.tree_win, "focus moves to the tree")
  check(s.collapsed["src/app"], true, "finished directory folds")
  check(s:tree_node().path, "src/app")
  press("<CR>")
  check(s.collapsed["src/app"], nil)
  press("m")
  check(calls[#calls], { "set_viewed", "PR", { "src/app/main.lua" }, false })
  press("?")
  check(vim.api.nvim_win_get_config(0).relative, "editor", "help")
  press("q")
  press("R")
  press("f")
  check(s.tree_hidden, true)
  press("f")
  vim.api.nvim_set_current_win(s.main_win)
  press("q")
  check({ s.closed, #vim.api.nvim_list_tabpages() }, { true, 1 })
  check(vim.o.showtabline, 1)
  check(vim.o.guicursor:find("Ghpr"), nil, "cursor restored")
end)

test("notes", function()
  fake()
  local notes = require("ghpr.notes")
  local file = vim.fn.tempname() .. "/ghpr/notes.json"
  notes.file = function() return file end
  local said = {}
  vim.notify = function(msg) said[#said + 1] = msg end
  local path, sent = "src/app/main.lua", #calls
  local s = require("ghpr").open("o/r", 1)
  local function goto_line(side, num) vim.api.nvim_set_current_win(s.main_win); s:goto_row(diff.find_row(s.rows, side, num)) end
  local function write(...)
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { ... })
    press("<C-s>")
    vim.wait(20)
  end
  local function shown(buf)
    local out = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_get_namespaces().ghpr_thread, 0, -1, { details = true })) do
      for _, line in ipairs(m[4].virt_lines) do
        if line[1][2] == "GhprNote" then out[#out + 1] = { m[2] + 1, line[1][1] .. line[2][1] } end
      end
    end
    return out
  end
  local function tree_text() return table.concat(vim.api.nvim_buf_get_lines(s.tree_buf, 0, -1, false), "\n") end

  press("A")
  check(said[#said], "No notes yet, press a on a line to write one")
  goto_line("RIGHT", 3)
  press("a")
  write("check this", "twice")
  goto_line("LEFT", 2)
  press("a")
  write("why removed?")
  s:goto_row(1)
  press("a")
  write("whole file")
  check(notes.load("O/R#1"), s.my_notes, "stored, whatever the case of the name")
  check(#s.my_notes, 3)
  check(#calls, sent, "nothing goes to GitHub")
  check(shown(s.main_buf), { { 1, "⚑ whole file" }, { 4, "⚑ why removed?" }, { 6, "⚑ check this" }, { 6, "  twice" } })
  check(tree_text():find("main.lua +2 -2 ●2 ⚑3", 1, true) ~= nil, true, "counted in the tree")

  press("s")
  check(shown(s.left_buf), { { 4, "⚑ why removed?" } }, "side by side, on its own side")
  press("s")

  goto_line("RIGHT", 3)
  press("a")
  check(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "check this", "twice" }, "a again edits")
  write("edited")
  check(#s.my_notes, 3)

  -- Another Neovim adds one, and one is on a line that is not in the hunks.
  notes.put("o/r#1", { path = "café.txt", side = "RIGHT", line = 1, kind = "add", code = "hi", body = "other" })
  notes.put("o/r#1", { path = path, side = "RIGHT", line = 7, kind = "context", code = "6", body = "far" })
  press("R")
  check(vim.tbl_map(function(n) return n.body end, s:sorted_notes()), { "whole file", "why removed?", "edited", "far", "other" })
  press("A")
  press("4j")
  press("<CR>")
  check({ s:current().path, s.rows[s:cursor_row()].line.new }, { "café.txt", 1 }, "jumps across files")
  press("Ajj<CR>")
  check({ s:current().path, s.rows[s:cursor_row()].line.new }, { path, 3 })
  press("Ajjj<CR>")
  check(s:cursor_row(), 1, "a note out of view sits on the file row")
  press("F")
  check(select(2, s:note_row(s:sorted_notes()[4])), nil, "in place in the whole file")
  press("F")

  press("Ajd")
  check(#s.my_notes, 4)
  check(vim.api.nvim_get_current_line(), path .. ":3", "the list stays open on the next one")
  press("q")
  goto_line("RIGHT", 3)
  press("a")
  write("")
  check(#s.my_notes, 3, "emptying removes")

  vim.fn.writefile({ "{broken" }, file)
  goto_line("RIGHT", 3)
  press("a")
  write("keep me")
  check(said[#said]:find("Could not save your notes", 1, true), 1)
  check(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "keep me" }, "the text comes back")
  check(vim.fn.readfile(file), { "{broken" }, "an unreadable file is left alone")
  vim.cmd("stopinsert | close!")
  s:quit()
end)

test("the diff follows the tree", function()
  fake()
  local fetched, content = {}, gh.content
  gh.content = function(r, root, sha, path, cb) fetched[path] = true; content(r, root, sha, path, cb) end
  local s = require("ghpr").open("o/r", 1)
  local function move(path)
    vim.api.nvim_win_set_cursor(s.tree_win, { s:tree_row(path), 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = s.tree_buf })
  end
  press("<Tab>")
  check(vim.api.nvim_get_current_win(), s.tree_win)
  move("café.txt")
  check(s:current().path, "café.txt")
  check(vim.api.nvim_get_current_win(), s.tree_win, "focus stays in the tree")
  check(s:tree_node().path, "café.txt")
  move("new name.md")
  vim.wait(300)
  check({ fetched["café.txt"], fetched["new name.md"] }, { nil, true }, "files passed by are not fetched")
  move("src/app")
  check(s:current().path, "new name.md", "a directory changes nothing")
  move("src/app/main.lua")
  s:goto_row(6)
  press("<CR>")
  check({ vim.api.nvim_get_current_win(), s:cursor_row() }, { s.main_win, 6 }, "<CR> keeps the place")
  s:quit()
end)

test("side by side stays level", function()
  fake()
  local old, new = {}, {}
  for i = 1, 300 do old[i] = " line " .. i; new[i] = old[i] end
  gh.files = function(_, _, cb)
    cb(nil, diff.parse("diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1,300 +1,301 @@\n+first\n" .. table.concat(old, "\n") .. "\n"))
  end
  local s = require("ghpr").open("o/r", 1)
  local function top(win) return vim.api.nvim_win_call(win, function() return vim.fn.winsaveview().topline end) end
  local function level(what) check(top(s.left_win), top(s.main_win), what) end
  s:goto_row(150)
  press("s")
  press("s")
  press("s")
  level("after toggling")
  for _, win in ipairs({ s.left_win, s.main_win }) do -- as the wheel does
    vim.api.nvim_win_call(win, function() vim.fn.winrestview({ topline = 40, lnum = 50 }) end)
    s:align(win)
    check({ top(s.left_win), top(s.main_win) }, { 40, 40 })
    s:goto_row(200)
  end
  s:quit()
end)

test("thread list", function()
  fake()
  local said, real = {}, gh.threads
  vim.notify = function(msg) said[#said + 1] = msg end
  local resolved = false
  gh.threads = function(r, n, cb)
    real(r, n, function(_, list)
      list[1].resolved = resolved
      list[#list + 1] = { id = "T0", path = "gone.lua", line = 3, side = "RIGHT", resolved = false,
        comments = { { id = 8, author = "amy", body = "why?", created = "2026-01-02T03:04:05Z" }, { id = 9, author = "me", body = "x", created = "2026-01-02T03:04:05Z" } } }
      list[#list + 1] = { id = "T4", path = "café.txt", line = 1, side = "RIGHT", resolved = false, comments = { { id = 10, author = "amy", body = "hm", created = "2026-01-02T03:04:05Z" } } }
      cb(nil, list)
    end)
  end
  local s = require("ghpr").open("o/r", 1)
  local function lines() return vim.api.nvim_buf_get_lines(0, 0, -1, false) end
  s:goto_row(1)
  press("T")
  check(vim.bo.filetype, "ghpr-threads")
  check(vim.tbl_map(function(t) return t.id end, s:sorted_threads()), { "T2", "T1", "T3", "T4", "T0" })
  check(lines()[1], "src/app/main.lua  ● open  outdated, was line 5")
  check({ lines()[4], lines()[5] }, { "src/app/main.lua:2  ● open", "  @me hello **there**" })
  check({ lines()[13], lines()[14] }, { "gone.lua:3  ● open  no longer in the diff", "  @amy why?  +1 reply" })

  press("j")
  resolved = true
  press("x")
  check(calls[#calls], { "set_resolved", "T1", true })
  check(vim.api.nvim_get_current_line(), "src/app/main.lua:2  ✓ resolved", "stays open, up to date")
  press("<CR>")
  check(vim.api.nvim_get_current_win(), s.main_win)
  check(s.rows[s:cursor_row()].line.new, 2)
  press("T")
  check(vim.api.nvim_get_current_line(), "src/app/main.lua:2  ✓ resolved", "begins on the thread under the cursor")
  press("2j<CR>")
  check({ s:current().path, s.rows[s:cursor_row()].line.new }, { "café.txt", 1 }, "jumps across files")

  press("Tjr")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "because" })
  press("<C-s>")
  vim.wait(20)
  check(calls[#calls], { "reply", "o/r", 1, 8, "because" }, "reply without its file in the diff")
  press("Tj<CR>")
  check(table.concat(lines(), "\n"):find("why?", 1, true) ~= nil, true, "shown by itself")
  press("q")
  check(vim.api.nvim_get_current_win(), s.main_win)

  gh.set_resolved = function(_, _, cb) cb("no permission") end
  press("Tx")
  check(said[#said], "GitHub refused: no permission")
  check(vim.api.nvim_get_current_line(), "café.txt:1  ● open", "back to how it was")
  press("q")
  gh.threads = function(_, _, cb) cb(nil, {}) end
  press("R")
  press("T")
  check(said[#said], "No review threads yet")
  s:quit()
end)

local failed = 0
for _, t in ipairs(tests) do
  local ok, err = xpcall(t[2], debug.traceback)
  print((ok and "ok   " or "FAIL ") .. t[1] .. (ok and "" or "\n" .. err))
  failed = failed + (ok and 0 or 1)
end
os.exit(failed == 0 and 0 or 1)
