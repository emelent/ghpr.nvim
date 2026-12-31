-- One review: a tab with the file tree and the diff of the current file.
local config = require("ghpr.config")
local diff = require("ghpr.diff")
local gh = require("ghpr.gh")
local input = require("ghpr.input")
local syntax = require("ghpr.syntax")
local threads = require("ghpr.threads")
local tree = require("ghpr.tree")

local api = vim.api
local ns_line = api.nvim_create_namespace("ghpr_line")
local ns_syntax = api.nvim_create_namespace("ghpr_syntax")
local ns_thread = api.nvim_create_namespace("ghpr_thread")
local ns_tree = api.nvim_create_namespace("ghpr_tree")

local Session = {}
Session.__index = Session

local M = { by_key = {}, columns = {} }

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "ghpr" })
end

local function fail(what, err)
  notify(what .. ": " .. err, vim.log.levels.ERROR)
end

local function scratch(name)
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_name(buf, name)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  return buf
end

local function set_lines(buf, lines)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
end

local function valid_win(win)
  return win ~= nil and api.nvim_win_is_valid(win)
end

local function win_opts(win, opts)
  for k, v in pairs(opts) do
    vim.wo[win][0][k] = v
  end
end

---------------------------------------------------------------------------
-- Opening and loading

function M.open(repo, number)
  local key = repo .. "#" .. number
  local existing = M.by_key[key]
  if existing then
    api.nvim_set_current_tabpage(existing.tab)
    return existing
  end

  local s = setmetatable({
    key = key,
    repo = repo,
    number = number,
    root = vim.fs.root(vim.fn.getcwd(), ".git"),
    files = {},
    order = {},
    threads = {},
    viewed = {},
    collapsed = {},
    contents = {},
    rows = {},
    placed = {},
    nodes = {},
    split = config.options.split,
    full = config.options.full,
    generation = 0,
  }, Session)
  M.by_key[key] = s

  s.tree_buf = scratch(("ghpr://%s/tree"):format(key))
  s.main_buf = scratch(("ghpr://%s/diff"):format(key))
  s.left_buf = scratch(("ghpr://%s/base"):format(key))
  vim.bo[s.tree_buf].filetype = "ghpr-tree"

  vim.cmd("tab split")
  s.tab = api.nvim_get_current_tabpage()
  s.main_win = api.nvim_get_current_win()
  api.nvim_win_set_buf(s.main_win, s.main_buf)
  s:layout()
  s:map_keys()

  s.group = api.nvim_create_augroup("ghpr_" .. key, { clear = true })
  api.nvim_create_autocmd("TabClosed", {
    group = s.group,
    callback = function()
      if not api.nvim_tabpage_is_valid(s.tab) then
        s:dispose()
      end
    end,
  })
  api.nvim_create_autocmd("WinResized", {
    group = s.group,
    callback = function()
      if api.nvim_get_current_tabpage() == s.tab and s.file then
        s:draw_threads()
      end
    end,
  })

  set_lines(s.main_buf, { "Loading " .. key .. "…" })
  s:load()
  return s
end

function Session:dispose()
  if self.closed then
    return
  end
  self.closed = true
  M.by_key[self.key] = nil
  pcall(api.nvim_del_augroup_by_id, self.group)
  for _, buf in ipairs({ self.tree_buf, self.main_buf, self.left_buf }) do
    M.columns[buf] = nil
    pcall(api.nvim_buf_delete, buf, { force = true })
  end
end

function Session:quit()
  if #api.nvim_list_tabpages() > 1 then
    vim.cmd(api.nvim_tabpage_get_number(self.tab) .. "tabclose")
  else
    vim.cmd("tabnew")
    vim.cmd(api.nvim_tabpage_get_number(self.tab) .. "tabclose")
  end
end

-- Loads (or reloads) everything. The view is only replaced once all of it is in.
function Session:load()
  self.generation = self.generation + 1
  local generation = self.generation
  local got, waiting, failed = {}, 4, false

  local function part(name)
    return function(err, value)
      if self.closed or failed or generation ~= self.generation then
        return
      end
      if err then
        failed = true
        self.loading = false
        fail("Could not load " .. self.key, err)
        if not self.pr then
          set_lines(self.main_buf, vim.split("Could not load " .. self.key .. "\n\n" .. err, "\n", { plain = true }))
        end
        self:draw_tree()
        return
      end
      got[name] = value
      waiting = waiting - 1
      if waiting == 0 then
        self.loading = false
        self:loaded(got)
      end
    end
  end

  self.loading = true
  self:draw_tree()
  gh.view(self.repo, self.number, part("pr"))
  gh.files(self.repo, self.number, part("files"))
  gh.threads(self.repo, self.number, part("threads"))
  gh.viewed(self.repo, self.number, part("viewed"))
  if not self.user then
    gh.current_user(function(_, user)
      self.user = user
    end)
  end
end

function Session:loaded(got)
  local first = self.pr == nil
  local path = self:current() and self:current().path
  local pos = path and self:position()
  if self.pr and self.pr.headRefOid ~= got.pr.headRefOid then
    self.contents = {}
  end
  self.pr, self.files, self.threads, self.viewed = got.pr, got.files, got.threads, got.viewed
  self.root_node = tree.build(self.files)
  self:check_checkout()
  self.order = {}
  for _, item in ipairs(tree.flatten(self.root_node, {})) do
    if item.node.index then
      self.order[#self.order + 1] = item.node.index
    end
  end
  if first then
    tree.each_dir(self.root_node, function(dir)
      self.collapsed[dir.path] = self:all_viewed(dir) or nil
    end)
  end

  if #self.files == 0 then
    self.file = nil
    set_lines(self.main_buf, { "This pull request changes no files." })
    self:draw_tree()
    return
  end

  -- The same file after a refresh; at first the one that still needs a look.
  local target
  for _, i in ipairs(self.order) do
    local p = self.files[i].path
    if path == p or (not path and not target and not self.viewed[p]) then
      target = i
      if path then
        break
      end
    end
  end
  self:show_file(target or self.order[1], { pos = pos })

  if self.merge_base_for ~= self.pr.headRefOid then
    local head = self.pr.headRefOid
    gh.merge_base(self.repo, self.pr.baseRefOid, head, function(err, sha)
      if self.closed or err or self.pr.headRefOid ~= head then
        return -- only costs the colours of removed lines
      end
      self.merge_base, self.merge_base_for = sha, head
      self:load_contents()
    end)
  end
end

-- Warns when the working copy is not the code under review.
function Session:check_checkout()
  gh.checkout_state(self.root, self.pr, function(state)
    if self.closed then
      return
    end
    self.checkout = state
    self:draw_tree()
    if state == "missing" then
      -- One short line: anything longer brings up the "Press ENTER" prompt.
      notify(("PR branch not checked out, run: gh pr checkout %d"):format(self.number), vim.log.levels.WARN)
    elseif state == "behind" then
      notify("Your branch is behind the PR, run: git pull", vim.log.levels.WARN)
    end
  end)
end

function Session:reload_threads()
  gh.threads(self.repo, self.number, function(err, list)
    if self.closed then
      return
    end
    if err then
      return fail("Could not refresh the threads", err)
    end
    self.threads = list
    if self.file then
      self:draw_threads()
    end
    self:draw_tree()
  end)
end

---------------------------------------------------------------------------
-- Windows

function Session:layout()
  if not valid_win(self.main_win) then
    -- The diff window was closed by hand: put it back next to what is left.
    local anchor = valid_win(self.tree_win) and self.tree_win or api.nvim_tabpage_get_win(self.tab)
    self.main_win = api.nvim_open_win(self.main_buf, false, { split = "right", win = anchor })
  end
  if api.nvim_win_get_buf(self.main_win) ~= self.main_buf then
    api.nvim_win_set_buf(self.main_win, self.main_buf)
  end

  if self.split and not valid_win(self.left_win) then
    self.left_win = api.nvim_open_win(self.left_buf, false, { split = "left", win = self.main_win })
  elseif not self.split and valid_win(self.left_win) then
    api.nvim_win_close(self.left_win, true)
    self.left_win = nil
  end

  if not self.tree_hidden and not valid_win(self.tree_win) then
    self.tree_win = api.nvim_open_win(self.tree_buf, false, {
      split = "left",
      win = valid_win(self.left_win) and self.left_win or self.main_win,
      width = config.options.tree_width,
    })
    win_opts(self.tree_win, {
      number = false,
      relativenumber = false,
      signcolumn = "no",
      foldcolumn = "0",
      statuscolumn = "",
      wrap = false,
      cursorline = true,
      list = false,
      spell = false,
      winfixwidth = true,
      winbar = "",
    })
  elseif self.tree_hidden and valid_win(self.tree_win) then
    api.nvim_win_close(self.tree_win, true)
    self.tree_win = nil
  end

  for _, win in pairs({ self.main_win, self.left_win }) do
    win_opts(win, {
      number = false,
      relativenumber = false,
      signcolumn = "no",
      foldcolumn = "0",
      foldenable = false,
      wrap = false,
      cursorline = true,
      list = false,
      spell = false,
      scrollbind = self.split,
      cursorbind = self.split,
      statuscolumn = "%!v:lua.require'ghpr.session'.statuscolumn()",
    })
  end

  if self.split then
    if valid_win(self.tree_win) then
      api.nvim_win_set_width(self.tree_win, config.options.tree_width)
    end
    local total = api.nvim_win_get_width(self.left_win) + api.nvim_win_get_width(self.main_win)
    api.nvim_win_set_width(self.left_win, math.floor(total / 2))
  end
end

-- Which side of the diff the cursor is in; nil when inline.
function Session:side()
  if self.split then
    return api.nvim_get_current_win() == self.left_win and "left" or "right"
  end
end

-- The diff window to act in: the current one, or the main one from the tree.
function Session:diff_win()
  local cur = api.nvim_get_current_win()
  if self.split and cur == self.left_win then
    return cur
  end
  return self.main_win
end

function Session:cursor_row()
  return api.nvim_win_get_cursor(self:diff_win())[1]
end

function Session:in_tree()
  return api.nvim_get_current_win() == self.tree_win
end

function Session:goto_row(row)
  row = math.max(1, math.min(row, #self.rows))
  for _, win in pairs({ self.main_win, self.left_win }) do
    if valid_win(win) then
      api.nvim_win_set_cursor(win, { row, 0 })
      api.nvim_win_call(win, function()
        vim.cmd("normal! zz")
      end)
    end
  end
end

---------------------------------------------------------------------------
-- Drawing the diff

function Session:current()
  return self.file and self.files[self.file]
end

-- The cursor's place by line number, which survives switching views.
function Session:position()
  if not valid_win(self.main_win) then
    return
  end
  local at = self:cursor_row()
  for i = at, #self.rows do
    local r = self.rows[i]
    local l = r.line or r.right or r.left
    if l then
      local side, num = diff.anchor(l)
      return { side = side, num = num }
    end
    if i == 1 then
      return
    end
  end
end

-- opts.pos: { side, num } to put the cursor on; opts.thread: "first" or "last"
function Session:show_file(index, opts)
  opts = opts or {}
  self.file = index
  self:layout()
  self:render(opts)
  self:reveal(self:current().path)
  self:draw_tree()
  self:load_contents()
end

-- The two versions of the current file: for colours and the full-file view.
function Session:load_contents()
  local f = self:current()
  if not f or f.binary then
    return
  end
  local c = self.contents[f.path]
  if not c then
    c = {}
    self.contents[f.path] = c
  end
  local function fetch(which, sha, path)
    if not sha or c[which] or c[which .. "_busy"] then
      return
    end
    c[which .. "_busy"] = true
    gh.content(self.repo, self.root, sha, path, function(err, text)
      c[which .. "_busy"] = nil
      if self.closed or self.contents[f.path] ~= c then
        return
      end
      if err then
        if which == "new" and self.full and self:current() == f then
          fail("Could not fetch the whole file", err)
        end
        return
      end
      c[which] = text:gsub("\r\n", "\n")
      if self:current() == f then
        if which == "new" and self.full then
          self:render({ pos = self:position() })
        else
          self:draw_syntax()
        end
      end
    end)
  end
  if f.status ~= "deleted" then
    fetch("new", self.pr.headRefOid, f.path)
  end
  if f.status ~= "added" then
    fetch("old", self.merge_base_for == self.pr.headRefOid and self.merge_base or nil, f.old_path)
  end
end

function Session:render(opts)
  opts = opts or {}
  local f = self:current()
  local c = self.contents[f.path] or {}
  self.rows = diff.rows(f, { split = self.split, content = self.full and c.new or nil })

  local width = 1
  for _, r in ipairs(self.rows) do
    for _, l in pairs({ r.line, r.left, r.right }) do
      width = math.max(width, #tostring(l.old or 0), #tostring(l.new or 0))
    end
  end

  if self.split then
    self:draw_side(self.left_buf, "left", width)
    self:draw_side(self.main_buf, "right", width)
  else
    self:draw_side(self.main_buf, nil, width)
  end
  self:draw_syntax()
  self:draw_threads()
  self:draw_winbar()

  local row
  if opts.thread then
    local at = vim.tbl_keys(self.placed)
    table.sort(at)
    row = opts.thread == "last" and at[#at] or at[1]
  elseif opts.pos then
    row = diff.find_row(self.rows, opts.pos.side, opts.pos.num)
  end
  if not row then
    for i, r in ipairs(self.rows) do
      if diff.is_change(r) then
        row = i
        break
      end
    end
  end
  self:goto_row(row or 1)
end

local marks = { add = "+", del = "-", context = " " }

function Session:draw_side(buf, side, width)
  local lines, columns = {}, {}
  local blank = (" "):rep(side and width + 3 or 2 * width + 4)
  for i, r in ipairs(self.rows) do
    local l = diff.row_line(r, side)
    if l then
      lines[i] = l.text:gsub("\r$", "")
      local hl = l.kind == "add" and "GhprNumAdd" or l.kind == "del" and "GhprNumDel" or "GhprNum"
      local nums
      if side then
        nums = ("%" .. width .. "s"):format(side == "left" and l.old or l.new)
      else
        nums = ("%" .. width .. "s %" .. width .. "s"):format(l.old or "", l.new or "")
      end
      columns[i] = ("%%#%s#%s %s "):format(hl, nums, marks[l.kind])
    else
      lines[i] = r.kind == "line" and "" or r.text
      columns[i] = blank
    end
  end
  set_lines(buf, lines)
  M.columns[buf] = { lines = columns, blank = blank }

  api.nvim_buf_clear_namespace(buf, ns_line, 0, -1)
  for i, r in ipairs(self.rows) do
    local l = diff.row_line(r, side)
    local hl
    if l then
      hl = l.kind == "add" and "GhprAdd" or l.kind == "del" and "GhprDelete" or nil
    else
      hl = ({ file = "GhprTitle", hunk = "GhprHunk", info = "GhprMuted", line = "GhprFiller" })[r.kind]
    end
    if hl then
      api.nvim_buf_set_extmark(buf, ns_line, i - 1, 0, { line_hl_group = hl, priority = 10 })
    end
  end
end

function M.statuscolumn()
  local col = M.columns[api.nvim_win_get_buf(vim.g.statusline_winid)]
  if not col then
    return ""
  end
  return vim.v.virtnum == 0 and col.lines[vim.v.lnum] or col.blank
end

function Session:draw_syntax()
  local f = self:current()
  local c = self.contents[f.path] or {}
  local sample = c.new or c.old
  local ft = syntax.filetype(f.path, sample)
  local lang = syntax.lang(ft)
  local shown = self.split and { [self.left_buf] = "left", [self.main_buf] = "right" } or { [self.main_buf] = "inline" }
  for buf, side in pairs(shown) do
    api.nvim_buf_clear_namespace(buf, ns_syntax, 0, -1)
    -- Without a parser, Vim's own syntax files do a fair job on the rows.
    vim.bo[buf].syntax = not lang and ft or ""
    if lang then
      local maps = { old = {}, new = {} }
      for i, r in ipairs(self.rows) do
        local l = diff.row_line(r, side ~= "inline" and side or nil)
        if l then
          local which = (side == "left" or l.kind == "del") and "old" or "new"
          maps[which][l[which]] = i - 1
        end
      end
      for which, map in pairs(maps) do
        if c[which] then
          syntax.apply(buf, ns_syntax, c[which], lang, map)
        end
      end
    end
  end
end

function Session:draw_threads()
  local f = self:current()
  self.placed = {}
  for _, t in ipairs(self.threads) do
    if t.path == f.path then
      local row = t.line and diff.find_row(self.rows, t.side, t.line) or 1
      self.placed[row] = self.placed[row] or {}
      table.insert(self.placed[row], t)
    end
  end

  for _, buf in ipairs({ self.main_buf, self.left_buf }) do
    api.nvim_buf_clear_namespace(buf, ns_thread, 0, -1)
  end
  if not valid_win(self.main_win) then
    return
  end
  local function put(buf, row, lines)
    api.nvim_buf_set_extmark(buf, ns_thread, row - 1, 0, { virt_lines = lines })
  end
  for row, list in pairs(self.placed) do
    -- Side by side, the other window gets as many empty lines to stay level.
    local on = { [self.main_buf] = {}, [self.left_buf] = {} }
    for _, t in ipairs(list) do
      local left = self.split and t.side == "LEFT" and row > 1
      local win = left and valid_win(self.left_win) and self.left_win or self.main_win
      local col = M.columns[api.nvim_win_get_buf(win)]
      local width = api.nvim_win_get_width(win) - (col and #col.blank or 0) - 2
      local mine = on[left and self.left_buf or self.main_buf]
      local other = on[left and self.main_buf or self.left_buf]
      for _, line in ipairs(threads.virt_lines(t, width, config.options.thread_lines)) do
        mine[#mine + 1] = line
        other[#other + 1] = { { "" } }
      end
    end
    put(self.main_buf, row, on[self.main_buf])
    if self.split then
      put(self.left_buf, row, on[self.left_buf])
    end
  end
end

local function escape(text)
  return (text:gsub("%%", "%%%%"))
end

function Session:draw_winbar()
  local f = self:current()
  local bar = ("%%#GhprTitle# %s %%#GhprAdded#+%d %%#GhprRemoved#-%d"):format(escape(f.path), f.additions, f.deletions)
  if self.viewed[f.path] then
    bar = bar .. " %#GhprViewed#✓ viewed"
  end
  vim.wo[self.main_win][0].winbar = bar
  if self.split and valid_win(self.left_win) then
    vim.wo[self.left_win][0].winbar = ("%%#GhprMuted# %s (base)"):format(escape(f.old_path))
  end
end

---------------------------------------------------------------------------
-- Drawing the tree

function Session:all_viewed(node)
  for _, i in ipairs(tree.files_in(node)) do
    if not self.viewed[self.files[i].path] then
      return false
    end
  end
  return true
end

-- Unfolds the directories above a path.
function Session:reveal(path)
  tree.each_dir(self.root_node, function(dir)
    if vim.startswith(path, dir.path .. "/") then
      self.collapsed[dir.path] = nil
    end
  end)
end

function Session:header()
  local pr = self.pr
  if not pr then
    return { { { self.key, "GhprTitle" } }, { { self.loading and "loading…" or "failed to load", "GhprMuted" } }, {} }
  end
  local approved, changes = {}, {}
  for _, r in ipairs(pr.latestReviews or {}) do
    local who = r.author and r.author.login or "ghost"
    if r.state == "APPROVED" then
      approved[#approved + 1] = who
    elseif r.state == "CHANGES_REQUESTED" then
      changes[#changes + 1] = who
    end
  end
  local seen = 0
  for _, f in ipairs(self.files) do
    seen = seen + (self.viewed[f.path] and 1 or 0)
  end
  local present = {}
  for _, f in ipairs(self.files) do
    present[f.path] = true
  end
  local open, gone = 0, 0
  for _, t in ipairs(self.threads) do
    if not t.resolved then
      if present[t.path] then
        open = open + 1
      else
        gone = gone + 1
      end
    end
  end
  local state = pr.isDraft and pr.state == "OPEN" and "draft" or pr.state:lower()
  local out = {
    { { ("#%d "):format(pr.number), "GhprMuted" }, { pr.title, "GhprTitle" } },
    { { ("%s · @%s"):format(state, pr.author and pr.author.login or "ghost"), "GhprMuted" } },
    { { ("%s ← %s"):format(pr.baseRefName, pr.headRefName), "GhprMuted" } },
  }
  if self.checkout == "missing" then
    out[#out + 1] = { { "! branch not checked out", "GhprThreadOpen" } }
  elseif self.checkout == "behind" then
    out[#out + 1] = { { "! branch behind, git pull", "GhprThreadOpen" } }
  end
  if #approved > 0 then
    out[#out + 1] = { { "✓ " .. table.concat(approved, ", "), "GhprApproved" } }
  end
  if #changes > 0 then
    out[#out + 1] = { { "✗ " .. table.concat(changes, ", "), "GhprChanges" } }
  end
  local progress = ("%d/%d viewed · %d open thread%s"):format(seen, #self.files, open, open == 1 and "" or "s")
  out[#out + 1] = { { self.loading and "refreshing…" or progress, "GhprMuted" } }
  if gone > 0 then
    out[#out + 1] = { { ("+%d on files no longer changed"):format(gone), "GhprMuted" } }
  end
  out[#out + 1] = {}
  return out
end

function Session:draw_tree(focus_path)
  if self.closed then
    return
  end
  local out = self:header()
  self.nodes = {}
  local counts = {}
  for _, t in ipairs(self.threads) do
    if not t.resolved then
      counts[t.path] = (counts[t.path] or 0) + 1
    end
  end

  local current = self:current()
  local current_row
  for _, item in ipairs(self.root_node and tree.flatten(self.root_node, self.collapsed) or {}) do
    local node = item.node
    local pad = ("  "):rep(item.depth)
    local line
    if node.dir then
      local folded = self.collapsed[node.path]
      line = { { pad .. (folded and "▸ " or "▾ "), "GhprMuted" }, { node.name .. "/", "GhprDir" } }
      if folded then
        local inside = tree.files_in(node)
        local seen = #vim.tbl_filter(function(i)
          return self.viewed[self.files[i].path]
        end, inside)
        line[#line + 1] = { (" %d/%d"):format(seen, #inside), "GhprMuted" }
      end
    else
      local f = self.files[node.index]
      local seen = self.viewed[f.path]
      line = {
        { pad .. (seen and "✓ " or "  "), "GhprApproved" },
        { node.name, seen and "GhprViewed" or "GhprFile" },
        { (" +%d"):format(f.additions), "GhprAdded" },
        { (" -%d"):format(f.deletions), "GhprRemoved" },
      }
      if counts[f.path] then
        line[#line + 1] = { (" ●%d"):format(counts[f.path]), "GhprThreadOpen" }
      end
      if f == current then
        current_row = #out + 1
      end
    end
    out[#out + 1] = line
    self.nodes[#out] = node
  end

  local lines = {}
  for i, chunks in ipairs(out) do
    lines[i] = table.concat(vim.tbl_map(function(c)
      return c[1]
    end, chunks))
  end
  set_lines(self.tree_buf, lines)
  api.nvim_buf_clear_namespace(self.tree_buf, ns_tree, 0, -1)
  for i, chunks in ipairs(out) do
    local col = 0
    for _, c in ipairs(chunks) do
      api.nvim_buf_set_extmark(self.tree_buf, ns_tree, i - 1, col, { end_col = col + #c[1], hl_group = c[2] })
      col = col + #c[1]
    end
  end
  if current_row then
    api.nvim_buf_set_extmark(self.tree_buf, ns_tree, current_row - 1, 0, { line_hl_group = "GhprCurrent", priority = 5 })
  end

  if not valid_win(self.tree_win) then
    return
  end
  -- Follow the open file, unless the user is moving around in the tree.
  local row = not self:in_tree() and current_row or nil
  if focus_path then
    row = self:tree_row(focus_path)
  end
  if row then
    api.nvim_win_set_cursor(self.tree_win, { row, 0 })
  end
end

-- The row of a path, or of the folded directory it is hidden in.
function Session:tree_row(path)
  for row, node in pairs(self.nodes) do
    if node.path == path or (node.dir and self.collapsed[node.path] and vim.startswith(path, node.path .. "/")) then
      return row
    end
  end
end

function Session:tree_node()
  return self.nodes[api.nvim_win_get_cursor(self.tree_win)[1]]
end

---------------------------------------------------------------------------
-- Moving around

function Session:step_file(delta)
  for i, index in ipairs(self.order) do
    if index == self.file then
      local target = self.order[i + delta]
      if target then
        self:show_file(target)
      else
        notify(delta > 0 and "Last file" or "First file")
      end
      return
    end
  end
end

function Session:step_change(delta)
  local rows, i = self.rows, self:cursor_row()
  i = i + delta
  while rows[i] do
    if diff.is_change(rows[i]) and not (rows[i - 1] and diff.is_change(rows[i - 1])) then
      vim.cmd("normal! m'")
      return self:goto_row(i)
    end
    i = i + delta
  end
  notify(delta > 0 and "No more changes in this file" or "No earlier changes in this file")
end

function Session:step_thread(delta)
  local at, best = self:cursor_row(), nil
  for row in pairs(self.placed) do
    if (row - at) * delta > 0 and (not best or (best - row) * delta > 0) then
      best = row
    end
  end
  if best then
    return self:goto_row(best)
  end
  local has = {}
  for _, t in ipairs(self.threads) do
    has[t.path] = true
  end
  local pos
  for i, index in ipairs(self.order) do
    pos = index == self.file and i or pos
  end
  local i = (pos or 1) + delta
  while self.order[i] do
    if has[self.files[self.order[i]].path] then
      return self:show_file(self.order[i], { thread = delta > 0 and "first" or "last" })
    end
    i = i + delta
  end
  notify("No more threads")
end

function Session:pick_file()
  vim.ui.select(self.order, {
    prompt = "Changed files",
    format_item = function(i)
      local f = self.files[i]
      return ("%s %s +%d -%d"):format(self.viewed[f.path] and "✓" or " ", f.path, f.additions, f.deletions)
    end,
  }, function(i)
    if i and not self.closed then
      self:show_file(i)
      api.nvim_set_current_win(self.main_win)
    end
  end)
end

function Session:focus()
  if self:in_tree() then
    self:layout()
    return api.nvim_set_current_win(self.main_win)
  end
  self.tree_hidden = false
  self:layout()
  self:draw_tree()
  api.nvim_set_current_win(self.tree_win)
end

function Session:toggle_tree()
  self.tree_hidden = valid_win(self.tree_win)
  self:layout()
  self:draw_tree()
end

function Session:toggle_split()
  if not self:current() then
    return
  end
  local pos = self:position()
  self.split = not self.split
  self:layout()
  self:render({ pos = pos })
end

function Session:toggle_full()
  if not self:current() then
    return
  end
  local pos = self:position()
  self.full = not self.full
  self:render({ pos = pos })
  self:load_contents()
end

-- Opens the file on disk where the cursor is. A removed line has no place in
-- it, so the nearest line that still exists is used.
function Session:edit_file()
  local f = self:current()
  if self:in_tree() then
    local node = self:tree_node()
    if not node or node.dir then
      return
    end
    f = self.files[node.index]
  end
  if not f then
    return
  end
  local path = vim.fs.joinpath(self.root or vim.fn.getcwd(), f.path)
  if not vim.uv.fs_stat(path) then
    return notify(f.path .. " does not exist in this checkout", vim.log.levels.WARN)
  end
  local line = 1
  if f == self:current() then
    local at = self:cursor_row()
    for distance = 0, #self.rows do
      local found
      for _, i in ipairs({ at + distance, at - distance }) do
        local r = self.rows[i]
        local l = r and (r.line or r.right)
        found = found or (l and l.new)
      end
      if found then
        line = found
        break
      end
    end
  end
  vim.cmd("tab drop " .. vim.fn.fnameescape(path))
  api.nvim_win_set_cursor(0, { math.min(line, api.nvim_buf_line_count(0)), 0 })
  vim.cmd("normal! zz")
  self:check_checkout() -- the branch may have been switched since loading
end

---------------------------------------------------------------------------
-- Viewed marks

function Session:toggle_viewed()
  if not self.pr then
    return
  end
  local node
  if self:in_tree() then
    node = self:tree_node()
    if not node then
      return
    end
  else
    if not self:current() then
      return
    end
    node = { index = self.file, path = self:current().path }
  end

  local want = not self:all_viewed(node)
  local paths = {}
  for _, i in ipairs(tree.files_in(node)) do
    local path = self.files[i].path
    if (self.viewed[path] or false) ~= want then
      paths[#paths + 1] = path
      self.viewed[path] = want or nil
    end
  end
  if want then
    -- Fold the directories this completed.
    tree.each_dir(self.root_node, function(dir)
      if (vim.startswith(node.path, dir.path .. "/") or dir.path == node.path) and self:all_viewed(dir) then
        self.collapsed[dir.path] = true
      end
    end)
  end
  self:draw_winbar()
  self:draw_tree(node.path)
  if want and valid_win(self.tree_win) then
    api.nvim_set_current_win(self.tree_win)
  end

  gh.set_viewed(self.pr.id, paths, want, function(err)
    if not err or self.closed then
      return
    end
    fail("Could not update the viewed marks", err)
    for _, path in ipairs(paths) do
      self.viewed[path] = not want or nil
    end
    if self:current() then
      self:draw_winbar()
    end
    self:draw_tree()
  end)
end

---------------------------------------------------------------------------
-- Comments and threads

function Session:comment()
  local f = self:current()
  if not f or self:in_tree() then
    return
  end
  local first, last = self:cursor_row(), nil
  last = first
  local mode = api.nvim_get_mode().mode
  if mode == "v" or mode == "V" or mode == "\22" then
    first, last = vim.fn.line("v"), vim.fn.line(".")
    if first > last then
      first, last = last, first
    end
    api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  end
  local target, why = diff.comment_target(self.rows, first, last, self:side())
  if not target then
    return notify(why, vim.log.levels.WARN)
  end

  local where = f.path
  if target.start_line then
    where = ("%s:%d-%d"):format(f.path, target.start_line, target.line)
  elseif target.line then
    where = ("%s:%d"):format(f.path, target.line)
  end
  -- Pinned to the commit on screen, whatever is pushed while writing.
  local sha = self.pr.headRefOid
  input.open({ title = "Comment on " .. where }, function(body, reopen)
    gh.add_comment(self.repo, self.number, sha, f.path, target, body, self:after("Comment added", reopen))
  end)
end

-- A callback for writes: report, then refresh the threads or bring the text back.
function Session:after(done, reopen)
  return function(err)
    if err then
      fail("GitHub refused", err)
      if reopen then
        reopen()
      end
      return
    end
    notify(done)
    if not self.closed then
      self:reload_threads()
    end
  end
end

-- Calls fn with the thread under the cursor, asking when there are several.
function Session:with_thread(fn)
  local list = not self:in_tree() and self.placed[self:cursor_row()]
  if not list then
    return notify("No thread on this line")
  end
  if #list == 1 then
    return fn(list[1])
  end
  vim.ui.select(list, {
    prompt = "Thread",
    format_item = function(t)
      return (t.resolved and "✓ " or "● ") .. threads.summary(t)
    end,
  }, function(t)
    if t then
      fn(t)
    end
  end)
end

function Session:reply()
  self:with_thread(function(t)
    input.open({ title = "Reply to @" .. t.comments[1].author }, function(body, reopen)
      gh.reply(self.repo, self.number, t.comments[1].id, body, self:after("Reply added", reopen))
    end)
  end)
end

function Session:resolve()
  self:with_thread(function(t)
    if t.busy then
      return
    end
    t.busy = t.resolved and "reopening" or "resolving"
    self:draw_threads()
    gh.set_resolved(t.id, not t.resolved, function(err)
      t.busy = nil
      if not self.closed then
        self:draw_threads()
      end
      self:after(t.resolved and "Thread reopened" or "Thread resolved")(err)
    end)
  end)
end

function Session:with_own_comment(verb, fn)
  self:with_thread(function(t)
    if not self.user then
      return notify("Still finding out who you are, try again in a moment", vim.log.levels.WARN)
    end
    local mine = {}
    for i = #t.comments, 1, -1 do
      if t.comments[i].author == self.user then
        mine[#mine + 1] = t.comments[i]
      end
    end
    if #mine == 0 then
      return notify("None of the comments in this thread are yours")
    end
    if #mine == 1 then
      return fn(mine[1])
    end
    vim.ui.select(mine, {
      prompt = verb .. " which comment?",
      format_item = function(c)
        return c.body:gsub("%s+", " "):sub(1, 100)
      end,
    }, function(c)
      if c then
        fn(c)
      end
    end)
  end)
end

function Session:edit()
  self:with_own_comment("Edit", function(c)
    input.open({ title = "Edit comment", text = c.body:gsub("\r", "") }, function(body, reopen)
      gh.edit_comment(self.repo, c.id, body, self:after("Comment updated", reopen))
    end)
  end)
end

function Session:delete()
  self:with_own_comment("Delete", function(c)
    local text = c.body:gsub("%s+", " "):sub(1, 80)
    if vim.fn.confirm("Delete this comment?\n" .. text, "&Delete\n&Cancel", 2) == 1 then
      gh.delete_comment(self.repo, c.id, self:after("Comment deleted"))
    end
  end)
end

function Session:show_thread()
  local list = self.placed[self:cursor_row()]
  if list then
    threads.float(list)
  end
end

function Session:review()
  if not self.pr then
    return
  end
  local kinds = {
    { label = "Approve", event = "approve", optional = true },
    { label = "Request changes", event = "request-changes" },
    { label = "Comment", event = "comment" },
  }
  vim.ui.select(kinds, {
    prompt = "Review #" .. self.number,
    format_item = function(k)
      return k.label
    end,
  }, function(kind)
    if not kind then
      return
    end
    local title = kind.label .. " #" .. self.number .. (kind.optional and " (text is optional)" or "")
    input.open({ title = title, allow_empty = kind.optional }, function(body, reopen)
      gh.review(self.repo, self.number, kind.event, body, function(err)
        if err then
          fail("GitHub refused the review", err)
          return reopen()
        end
        notify("Review submitted")
        if not self.closed then
          self:load()
        end
      end)
    end)
  end)
end

function Session:pr_comment()
  input.open({ title = "Comment on #" .. self.number }, function(body, reopen)
    gh.pr_comment(self.repo, self.number, body, function(err)
      if err then
        fail("GitHub refused the comment", err)
        return reopen()
      end
      notify("Comment posted")
    end)
  end)
end

function Session:browser()
  if self.pr then
    vim.ui.open(self.pr.url)
  end
end

---------------------------------------------------------------------------
-- Keys

local labels = {
  next_change = "Next change",
  prev_change = "Previous change",
  next_thread = "Next thread (crosses files)",
  prev_thread = "Previous thread (crosses files)",
  comment = "Comment on the line, the selection, or the file (first row)",
  reply = "Reply to the thread",
  resolve = "Resolve / reopen the thread",
  edit = "Edit your comment",
  delete = "Delete your comment",
  show_thread = "Show the whole thread",
  focus = "Switch between tree and diff",
  open = "Open the file / fold the directory",
  collapse = "Fold the directory",
  collapse_all = "Fold everything",
  expand_all = "Unfold everything",
  next_file = "Next file",
  prev_file = "Previous file",
  pick_file = "Pick a changed file",
  viewed = "Mark the file or directory as viewed",
  split = "Inline / side by side",
  full = "Whole file / hunks only",
  toggle_tree = "Show / hide the tree",
  edit_file = "Open the file at this line",
  review = "Submit a review",
  pr_comment = "Comment on the pull request",
  browser = "Open in the browser",
  refresh = "Refresh",
  help = "This help",
  quit = "Close the review",
}

function Session:help()
  local lines = {}
  for _, group in ipairs({ "diff", "tree", "common" }) do
    vim.list_extend(lines, { "# " .. (group == "common" and "Everywhere" or "In the " .. group), "" })
    local names = vim.tbl_keys(config.options.keys[group])
    table.sort(names)
    for _, name in ipairs(names) do
      local keys = config.options.keys[group][name]
      if keys then
        keys = type(keys) == "table" and table.concat(keys, " ") or keys
        lines[#lines + 1] = ("  %-22s %s"):format(keys, labels[name] or name)
      end
    end
    lines[#lines + 1] = ""
  end
  vim.lsp.util.open_floating_preview(lines, "", { border = "rounded", focus_id = "ghpr_help", max_height = vim.o.lines - 4 })
end

function Session:open()
  local node = self:tree_node()
  if not node then
    return
  end
  if node.dir then
    self.collapsed[node.path] = not self.collapsed[node.path] or nil
    return self:draw_tree(node.path)
  end
  self:show_file(node.index)
  api.nvim_set_current_win(self.main_win)
end

function Session:collapse()
  local node = self:tree_node()
  if not node then
    return
  end
  local target = node.dir and not self.collapsed[node.path] and node or nil
  if not target then
    -- The innermost directory around it.
    tree.each_dir(self.root_node, function(dir)
      if vim.startswith(node.path, dir.path .. "/") and (not target or #dir.path > #target.path) then
        target = dir
      end
    end)
  end
  if target then
    self.collapsed[target.path] = true
    self:draw_tree(target.path)
  end
end

function Session:collapse_all()
  local node = self:tree_node()
  if self.root_node then
    tree.each_dir(self.root_node, function(dir)
      self.collapsed[dir.path] = true
    end)
    self:draw_tree(node and node.path)
  end
end

function Session:expand_all()
  local node = self:tree_node()
  self.collapsed = {}
  self:draw_tree(node and node.path)
end

function Session:map_keys()
  local actions = {
    next_change = { "step_change", 1 },
    prev_change = { "step_change", -1 },
    next_thread = { "step_thread", 1 },
    prev_thread = { "step_thread", -1 },
    next_file = { "step_file", 1 },
    prev_file = { "step_file", -1 },
    viewed = { "toggle_viewed" },
    split = { "toggle_split" },
    full = { "toggle_full" },
    refresh = { "load" },
  }
  local function map(bufs, group)
    for name, keys in pairs(config.options.keys[group]) do
      local method, arg = name, nil
      if actions[name] then
        method, arg = actions[name][1], actions[name][2]
      end
      if keys and Session[method] then
        for _, lhs in ipairs(type(keys) == "table" and keys or { keys }) do
          for _, buf in ipairs(bufs) do
            vim.keymap.set(name == "comment" and { "n", "x" } or "n", lhs, function()
              self[method](self, arg)
            end, { buffer = buf, nowait = true, silent = true, desc = labels[name] })
          end
        end
      end
    end
  end
  local diffs = { self.main_buf, self.left_buf }
  map(diffs, "diff")
  map({ self.tree_buf }, "tree")
  map({ self.main_buf, self.left_buf, self.tree_buf }, "common")
end

return M
