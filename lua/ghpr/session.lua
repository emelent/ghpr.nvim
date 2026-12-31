-- One review: a tab with the file tree and the diff of the current file.
local config = require("ghpr.config")
local diff = require("ghpr.diff")
local gh = require("ghpr.gh")
local input = require("ghpr.input")
local notes = require("ghpr.notes")
local syntax = require("ghpr.syntax")
local threads = require("ghpr.threads")
local tree = require("ghpr.tree")

local api = vim.api
local ns_cursor = api.nvim_create_namespace("ghpr_cursor")
local ns_header = api.nvim_create_namespace("ghpr_header")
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

local function escape(text)
  return (text:gsub("%%", "%%%%"))
end

-- Colours a whole row. Not line_hl_group: that is drawn over word highlights.
local function fill(buf, ns, row, group, priority)
  api.nvim_buf_set_extmark(buf, ns, row - 1, 0, {
    end_row = row, end_col = 0, hl_group = group, hl_eol = true, priority = priority, strict = false,
  })
end

---------------------------------------------------------------------------
-- The tab line is hidden in reviews, and the cursor in the tree, where the
-- selected row is already marked.

local tabline -- 'showtabline' from before it was hidden
local function sync_tabline()
  local inside = false
  for _, s in pairs(M.by_key) do
    inside = inside or api.nvim_get_current_tabpage() == s.tab
  end
  if inside and not tabline then
    tabline = vim.o.showtabline
    vim.o.showtabline = 0
  elseif not inside and tabline then
    vim.o.showtabline = tabline
    tabline = nil
  end
end

local guicursor -- the option from before the cursor was hidden
local showing = false
-- Only in normal mode, so it still shows while typing a command or search.
local function hide_cursor(hide)
  if hide and not guicursor then
    guicursor = showing and "" or vim.o.guicursor
    showing = false
    vim.o.guicursor = (guicursor ~= "" and guicursor .. "," or "") .. "n:GhprHiddenCursor"
  elseif not hide and guicursor then
    local before = guicursor
    guicursor = nil
    if before ~= "" then
      vim.o.guicursor = before
      return
    end
    -- With an empty 'guicursor' the terminal is never told to show the cursor
    -- again, so show a plain block first and empty the option once it is drawn.
    showing = true
    vim.o.guicursor = "a:block"
    vim.defer_fn(function()
      if showing then
        showing = false
        vim.o.guicursor = ""
      end
    end, 50)
  end
end

local function sync_cursor()
  local inside = false
  for _, s in pairs(M.by_key) do
    inside = inside or api.nvim_get_current_win() == s.tree_win
  end
  hide_cursor(inside and vim.o.termguicolors)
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
    my_notes = {},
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
        s:draw_tree() -- names are cut to the width
      end
    end,
  })
  api.nvim_create_autocmd("WinScrolled", {
    group = s.group,
    callback = function()
      if not s.split then
        return
      end
      -- When both moved, the focused one leads.
      for _, win in ipairs({ s:diff_win(), s.left_win, s.main_win }) do
        local by = vim.v.event[tostring(win)]
        if by and (by.topline ~= 0 or by.topfill ~= 0) and not s:was_aligned(win) then
          return s:align(win)
        end
      end
    end,
  })
  api.nvim_create_autocmd("CursorMoved", {
    group = s.group,
    callback = function(ev)
      if ev.buf == s.tree_buf then
        s:mark_tree()
        s:follow_tree()
      elseif ev.buf == s.main_buf or ev.buf == s.left_buf then
        s:align_cursor()
        s:mark_row()
      end
    end,
  })
  api.nvim_create_autocmd("WinEnter", {
    group = s.group,
    callback = function()
      sync_cursor()
      s:mark_tree() -- the selected row is brighter while the tree has focus
    end,
  })
  api.nvim_create_autocmd({ "WinLeave", "VimLeavePre" }, {
    group = s.group,
    callback = function()
      hide_cursor(false)
    end,
  })
  api.nvim_create_autocmd("TabEnter", { group = s.group, callback = sync_tabline })
  sync_tabline()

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
  sync_tabline()
  sync_cursor()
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
  self:load_notes()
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
    self:update_thread_list()
  end)
end

---------------------------------------------------------------------------
-- Windows

local STATUSCOLUMN = "%!v:lua.require'ghpr.session'.statuscolumn()"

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
      cursorline = false,
      cursorcolumn = false,
      colorcolumn = "",
      list = false,
      spell = false,
      winfixwidth = true,
      winbar = "",
      scrolloff = 3,
      sidescrolloff = 0,
      winhighlight = "Normal:GhprPanel,NormalNC:GhprPanel,EndOfBuffer:GhprPanel,WinSeparator:GhprBorder",
      fillchars = "eob: ,vert:│",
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
      cursorline = false,
      cursorcolumn = false,
      colorcolumn = "",
      list = false,
      spell = false,
      winbar = "",
      scrolloff = 3,
      sidescrolloff = 0,
      -- The gutter shows the start of headers, which is concealed in the text.
      conceallevel = 2,
      concealcursor = "nvic",
      -- See align(). The options lose the mouse wheel over the other window,
      -- and keep any offset there once was.
      scrollbind = false,
      cursorbind = false,
      statuscolumn = STATUSCOLUMN,
      winhighlight = "Normal:GhprNormal,NormalNC:GhprNormal,EndOfBuffer:GhprPanel,WinSeparator:GhprBorder,SignColumn:GhprNormal",
      fillchars = "eob: ,vert: ",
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
  self:align(self:diff_win())
  self:mark_row()
end

-- The other window side by side, or nil.
function Session:other_win(win)
  local other = win == self.left_win and self.main_win or self.left_win
  if self.split and valid_win(win) and valid_win(other) then
    return other
  end
end

-- Side by side, scrolls the other window to where this one is.
function Session:align(from)
  local to = self:other_win(from)
  if not to then
    return
  end
  local a, b = api.nvim_win_call(from, vim.fn.winsaveview), api.nvim_win_call(to, vim.fn.winsaveview)
  if a.topline ~= b.topline or a.topfill ~= b.topfill then
    api.nvim_win_call(to, function()
      vim.fn.winrestview({ topline = a.topline, topfill = a.topfill, lnum = a.lnum })
    end)
    self.aligned = { win = to, topline = a.topline, topfill = a.topfill }
  end
end

-- Side by side, puts the other window's cursor where the current one's is.
function Session:align_cursor()
  local from = api.nvim_get_current_win()
  local to = (from == self.main_win or from == self.left_win) and self:other_win(from)
  if to then
    local at = api.nvim_win_get_cursor(from)
    api.nvim_win_set_cursor(to, { math.min(at[1], #self.rows), at[2] })
  end
end

-- Whether a window is only where align() put it, rather than scrolled there.
function Session:was_aligned(win)
  local at = self.aligned
  if not at or at.win ~= win then
    return false
  end
  local view = api.nvim_win_call(win, vim.fn.winsaveview)
  return view.topline == at.topline and view.topfill == at.topfill
end

-- Marks the row of the cursor, and lights up the rail along its hunk.
function Session:mark_row()
  if not valid_win(self.main_win) then
    return
  end
  local at = self:cursor_row()
  local r = self.rows[at]
  local l = r and (r.line or r.left or r.right)
  local active = r and (r.hunk or l and l.hunk)
  for _, buf in ipairs({ self.main_buf, self.left_buf }) do
    api.nvim_buf_clear_namespace(buf, ns_cursor, 0, -1)
    local col = M.columns[buf]
    local group = col and r and col.cursor[at]
    if group then
      fill(buf, ns_cursor, at, group, 20)
    end
    if col and col.active ~= active then
      col.active = active
      for _, win in pairs({ self.main_win, self.left_win }) do
        if valid_win(win) and api.nvim_win_get_buf(win) == buf then
          -- Setting the option again queues a redraw of the column.
          vim.wo[win][0].statuscolumn = STATUSCOLUMN
        end
      end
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

-- opts.pos: { side, num } to put the cursor on; opts.thread: "first" or "last";
-- opts.passing: the file may be left again at once, so wait before fetching it
function Session:show_file(index, opts)
  opts = opts or {}
  self.file = index
  self:layout()
  self:render(opts)
  self:reveal(self:current().path)
  self:draw_tree()
  if not opts.passing then
    return self:load_contents()
  end
  vim.defer_fn(function()
    if not self.closed and self.file == index then
      self:load_contents()
    end
  end, 150)
end

-- Shows the file under the tree's cursor in the diff.
function Session:follow_tree()
  local node = self:in_tree() and self:tree_node()
  if node and node.index and node.index ~= self.file then
    self:show_file(node.index, { passing = true })
  end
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
  self:draw_status()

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

local kinds = {
  context = { mark = " ", num = "GhprNum", rail = "GhprRail", cursor = "GhprContextCursor" },
  add = { mark = "+", num = "GhprNumAdd", rail = "GhprRailAdd", line = "GhprAdd", cursor = "GhprAddCursor", word = "GhprAddWord" },
  del = { mark = "-", num = "GhprNumDel", rail = "GhprRailDel", line = "GhprDelete", cursor = "GhprDeleteCursor", word = "GhprDeleteWord" },
}

-- Splits text so its first `width` cells go to the gutter. Returns the gutter's
-- part, padded, and how many bytes of the text it covers.
local function lead(text, width)
  local part = vim.fn.strcharpart(text, 0, width)
  while api.nvim_strwidth(part) > width do
    part = vim.fn.strcharpart(part, 0, vim.fn.strchars(part) - 1)
  end
  return part .. (" "):rep(width - api.nvim_strwidth(part)), #part
end

function Session:draw_side(buf, side, width)
  local gutter = side and width + 4 or 2 * width + 6
  local space = (" "):rep(gutter - 1)
  local lines, cells, cursor, fills = {}, {}, {}, {}
  local conceal = {}
  -- With and without the cursor in the hunk.
  local function cell(rail, rest, hunk)
    return { off = ("%%#%s#▌%s"):format(rail, rest), on = ("%%#%sActive#▌%s"):format(rail, rest), hunk = hunk }
  end

  for i, r in ipairs(self.rows) do
    local l = diff.row_line(r, side)
    if l then
      local k = kinds[l.kind]
      local num
      if side then
        num = ("%" .. width .. "s %s "):format(side == "left" and l.old or l.new, k.mark)
      else
        num = ("%" .. width .. "s %" .. width .. "s %s  "):format(l.old or "", l.new or "", k.mark)
      end
      lines[i] = l.text:gsub("\r$", "")
      cells[i] = cell(k.rail, ("%%#%s#%s"):format(k.num, num), l.hunk)
      fills[i], cursor[i] = k.line, k.cursor
    elseif r.kind == "line" then
      local other = r.left or r.right
      lines[i] = ""
      cells[i] = cell("GhprRail", "%#GhprNum#" .. space, other.hunk)
      fills[i], cursor[i] = "GhprFiller", "GhprFiller"
    else
      -- Side by side, the text of these is only in the left window.
      local text = side == "right" and "" or r.text:gsub("%c", " ")
      local part, bytes = lead(text, gutter - 1)
      lines[i], conceal[i] = text, bytes
      if r.kind == "file" then
        local cut = math.min(r.name, #part)
        local hl = self:header_group()
        cells[i] = { off = ("%%#%s# %s%%#GhprHeaderMuted#%s"):format(hl, escape(part:sub(1, cut)), escape(part:sub(cut + 1))) }
        fills[i] = "GhprHeader"
      else
        cells[i] = cell("GhprRail", "%#GhprHunk#" .. escape(part), r.hunk)
        fills[i], cursor[i] = "GhprHunk", "GhprHunkCursor"
      end
    end
  end
  set_lines(buf, lines)
  M.columns[buf] = { cells = cells, cursor = cursor, width = gutter, blank = "%#GhprRail#▌%#GhprNum#" .. space }

  api.nvim_buf_clear_namespace(buf, ns_line, 0, -1)
  api.nvim_buf_clear_namespace(buf, ns_cursor, 0, -1)
  for i, r in ipairs(self.rows) do
    if fills[i] then
      fill(buf, ns_line, i, fills[i], 10)
    end
    if (conceal[i] or 0) > 0 then
      api.nvim_buf_set_extmark(buf, ns_line, i - 1, 0, { end_col = conceal[i], conceal = "" })
    end
    local l = diff.row_line(r, side)
    for _, w in ipairs(l and l.words or {}) do
      api.nvim_buf_set_extmark(buf, ns_line, i - 1, w[1], { end_col = w[2], hl_group = kinds[l.kind].word, priority = 200 })
    end
  end
end

function Session:header_group()
  return self.viewed[self:current().path] and "GhprHeaderViewed" or "GhprHeader"
end

function M.statuscolumn()
  local col = M.columns[api.nvim_win_get_buf(vim.g.statusline_winid)]
  if not col then
    return ""
  end
  local c = col.cells[vim.v.lnum]
  if not c or vim.v.virtnum ~= 0 then
    return col.blank
  end
  return c.hunk and c.hunk == col.active and c.on or c.off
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

  local noted = {}
  for _, n in ipairs(self.my_notes) do
    if n.path == f.path then
      local row, remark = self:note_row(n)
      noted[row] = noted[row] or {}
      table.insert(noted[row], { note = n, remark = remark })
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
  for row in pairs(vim.tbl_extend("keep", {}, self.placed, noted)) do
    -- Side by side, the other window gets as many empty lines to stay level.
    local on = { [self.main_buf] = {}, [self.left_buf] = {} }
    local function add(side, draw)
      local left = self.split and side == "LEFT" and row > 1
      local win = left and valid_win(self.left_win) and self.left_win or self.main_win
      local col = M.columns[api.nvim_win_get_buf(win)]
      local width = api.nvim_win_get_width(win) - (col and col.width or 0) - 2
      local mine = on[left and self.left_buf or self.main_buf]
      local other = on[left and self.main_buf or self.left_buf]
      for _, line in ipairs(draw(width)) do
        mine[#mine + 1] = line
        other[#other + 1] = { { "" } }
      end
    end
    for _, n in ipairs(noted[row] or {}) do
      add(n.note.side, function(width)
        return notes.virt_lines(n.note, width, n.remark)
      end)
    end
    for _, t in ipairs(self.placed[row] or {}) do
      add(t.side, function(width)
        return threads.virt_lines(t, width, config.options.thread_lines)
      end)
    end
    put(self.main_buf, row, on[self.main_buf])
    if self.split then
      put(self.left_buf, row, on[self.left_buf])
    end
  end
end

-- What changes with the viewed marks: the file's header row and the status lines.
function Session:draw_status()
  local f = self:current()
  local seen = 0
  for _, file in ipairs(self.files) do
    seen = seen + (self.viewed[file.path] and 1 or 0)
  end
  if valid_win(self.tree_win) then
    vim.wo[self.tree_win][0].statusline = (" %s  %d/%d viewed"):format(escape(self.pr and self.pr.headRefName or ""), seen, #self.files)
  end
  if not f or not self.rows[1] then
    return
  end
  local help = config.options.keys.common.help
  help = type(help) == "table" and help[1] or help
  for _, win in pairs({ self.main_win, self.left_win }) do
    if valid_win(win) then
      vim.wo[win][0].statusline = " " .. escape((f.path:gsub("%c", "?"))) .. (help and "%=" .. escape(help) .. " help " or "")
    end
  end

  local hl, name = self:header_group(), self.rows[1].name
  for _, buf in ipairs({ self.main_buf, self.split and self.left_buf or nil }) do
    api.nvim_buf_clear_namespace(buf, ns_header, 0, -1)
    local text = api.nvim_buf_get_lines(buf, 0, 1, false)[1]
    if text ~= "" then
      api.nvim_buf_set_extmark(buf, ns_header, 0, 0, { end_col = name, hl_group = hl, priority = 90 })
      api.nvim_buf_set_extmark(buf, ns_header, 0, name, { end_col = #text, hl_group = "GhprHeaderMuted", priority = 90 })
    end
    local cell = M.columns[buf].cells[1]
    cell.off = cell.off:gsub("^%%#%w+#", "%%#" .. hl .. "#")
  end
  local stats = { { "+" .. f.additions, "GhprAdded" }, { " " }, { "-" .. f.deletions, "GhprRemoved" }, { " " } }
  if self.viewed[f.path] then
    table.insert(stats, 1, { "✓ viewed  ", "GhprViewed" })
  end
  api.nvim_buf_set_extmark(self.main_buf, ns_header, 0, 0, { virt_text = stats, virt_text_pos = "right_align", hl_mode = "combine" })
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
  if #approved > 0 then
    out[#out + 1] = { { "✓ " .. table.concat(approved, ", "), "GhprApproved" } }
  end
  if #changes > 0 then
    out[#out + 1] = { { "✗ " .. table.concat(changes, ", "), "GhprChanges" } }
  end
  local progress = ("%d open thread%s"):format(open, open == 1 and "" or "s")
  out[#out + 1] = { { self.loading and "refreshing…" or progress, "GhprMuted" } }
  if gone > 0 then
    out[#out + 1] = { { ("+%d on files no longer changed"):format(gone), "GhprMuted" } }
  end
  out[#out + 1] = {}
  return out
end

-- Marks the row of the cursor in the tree.
function Session:mark_tree()
  if self.closed then
    return
  end
  api.nvim_buf_clear_namespace(self.tree_buf, ns_cursor, 0, -1)
  if valid_win(self.tree_win) then
    local row = api.nvim_win_get_cursor(self.tree_win)[1]
    fill(self.tree_buf, ns_cursor, row, self:in_tree() and "GhprSelected" or "GhprSelectedInactive", 20)
  end
end

-- Cuts a name to a display width.
local function cut(name, room)
  name = name:gsub("%c", "?")
  if api.nvim_strwidth(name) <= room or room <= 1 then
    return name
  end
  local n = vim.fn.strchars(name)
  while api.nvim_strwidth(name) > room - 1 and n > 1 do
    n = n - 1
    name = vim.fn.strcharpart(name, 0, n)
  end
  return name .. "…"
end

local letters = { added = "A", deleted = "D", renamed = "R", modified = "M" }

function Session:draw_tree(focus_path)
  if self.closed then
    return
  end
  local width = valid_win(self.tree_win) and api.nvim_win_get_width(self.tree_win) or config.options.tree_width
  local out = self:header()
  for _, chunks in ipairs(out) do
    if chunks[1] then
      table.insert(chunks, 1, { " " })
    end
  end
  self.nodes = {}
  local counts = {}
  for _, t in ipairs(self.threads) do
    if not t.resolved then
      counts[t.path] = (counts[t.path] or 0) + 1
    end
  end
  local noted = {}
  for _, n in ipairs(self.my_notes) do
    noted[n.path] = (noted[n.path] or 0) + 1
  end

  local current = self:current()
  local current_row
  for _, item in ipairs(self.root_node and tree.flatten(self.root_node, self.collapsed) or {}) do
    local node = item.node
    local pad = " " .. ("  "):rep(item.depth)
    local line, tail = nil, {}
    -- As in evil-twin, colour alone shows what is done.
    if node.dir then
      local folded = self.collapsed[node.path]
      local inside = tree.files_in(node)
      local seen = #vim.tbl_filter(function(i)
        return self.viewed[self.files[i].path]
      end, inside)
      if folded then
        tail[1] = { (" %d/%d"):format(seen, #inside), "GhprMuted" }
      end
      local hl = seen == #inside and "GhprViewed" or seen > 0 and "GhprPartial" or "GhprDir"
      line = { { pad .. (folded and "▶ " or "▼ ") }, { node.name, hl } }
    else
      local f = self.files[node.index]
      local seen = self.viewed[f.path]
      line = {
        { pad },
        { letters[f.status] .. " ", seen and "GhprViewed" or "GhprRemoved" },
        { node.name, seen and "GhprViewed" or "GhprFile" },
      }
      tail = { { (" +%d"):format(f.additions), "GhprAdded" }, { (" -%d"):format(f.deletions), "GhprRemoved" } }
      if counts[f.path] then
        tail[#tail + 1] = { (" ●%d"):format(counts[f.path]), "GhprThreadOpen" }
      end
      if noted[f.path] then
        tail[#tail + 1] = { (" ⚑%d"):format(noted[f.path]), "GhprNote" }
      end
      if f == current then
        current_row = #out + 1
      end
    end
    local room = width
    for _, chunks in ipairs({ line, tail }) do
      for _, c in ipairs(chunks) do
        room = room - (c == line[#line] and 0 or api.nvim_strwidth(c[1]))
      end
    end
    line[#line][1] = cut(node.name, room)
    vim.list_extend(line, tail)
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
      if c[2] then
        api.nvim_buf_set_extmark(self.tree_buf, ns_tree, i - 1, col, { end_col = col + #c[1], hl_group = c[2] })
      end
      col = col + #c[1]
    end
  end
  if current_row then
    fill(self.tree_buf, ns_tree, current_row, "GhprCurrent", 5)
  end
  self:draw_status()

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
  self:mark_tree()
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

-- Says how to get the pull request's code when the working copy is on something
-- else; with `always`, says msg even when it is not.
function Session:warn_checkout(msg, always)
  gh.checkout_state(self.root, self.pr, function(state)
    local fix = ({ missing = ("gh pr checkout %d"):format(self.number), behind = "git pull" })[state]
    if fix or always then
      -- Kept to one short line: a longer one brings up the "Press ENTER" prompt.
      notify(msg .. (fix and ", run: " .. fix or ""), vim.log.levels.WARN)
    end
  end)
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
    return self:warn_checkout("Can't open " .. vim.fs.basename(path) .. ", it is not in your checkout", true)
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
  self:warn_checkout("This may not match the diff")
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
  self:draw_status()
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
      self:draw_status()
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
    self:reply_to(t)
  end)
end

function Session:reply_to(t)
  input.open({ title = "Reply to @" .. t.comments[1].author }, function(body, reopen)
    gh.reply(self.repo, self.number, t.comments[1].id, body, self:after("Reply added", reopen))
  end)
end

function Session:resolve()
  self:with_thread(function(t)
    self:toggle_resolved(t)
  end)
end

function Session:toggle_resolved(t)
  if t.busy then
    return
  end
  local function draw()
    if not self.closed then
      if self:current() then
        self:draw_threads()
      end
      self:update_thread_list()
    end
  end
  t.busy = t.resolved and "reopening" or "resolving"
  draw()
  gh.set_resolved(t.id, not t.resolved, function(err)
    t.busy = nil
    draw()
    self:after(t.resolved and "Thread reopened" or "Thread resolved")(err)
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
  elseif (self.rows[self:cursor_row()] or {}).kind == "gap" then
    self:toggle_full()
  end
end

-- In the order of the tree; threads on files that left the diff come last.
function Session:sorted_threads()
  local rank, at = self:file_ranks(), {}
  for i, t in ipairs(self.threads) do
    at[t] = i
  end
  local list = vim.list_slice(self.threads)
  table.sort(list, function(a, b)
    local x, y = rank[a.path] or math.huge, rank[b.path] or math.huge
    if x ~= y then
      return x < y
    elseif a.path ~= b.path then
      return a.path < b.path
    elseif a.line ~= b.line then
      return (a.line or 0) < (b.line or 0)
    end
    return at[a] < at[b]
  end)
  return list
end

function Session:goto_thread(t)
  for _, index in ipairs(self.order) do
    if self.files[index].path == t.path then
      self:show_file(index)
      for row, placed in pairs(self.placed) do
        if vim.tbl_contains(placed, t) then
          self:goto_row(row)
        end
      end
      local left = self.split and t.side == "LEFT" and t.line and valid_win(self.left_win)
      return api.nvim_set_current_win(left and self.left_win or self.main_win)
    end
  end
  -- Its file is not in the diff any more, so show the thread by itself. In
  -- focus, or the cursor's move out of the list would close it again.
  api.nvim_set_current_win(threads.float({ t }))
end

function Session:update_thread_list()
  if self.thread_list then
    self.thread_list.update(self:sorted_threads())
  end
end

function Session:list_threads()
  if not self.pr then
    return
  end
  if #self.threads == 0 then
    return notify("No review threads yet")
  end
  local rank, list = self:file_ranks(), self:sorted_threads()
  -- Begin on the thread under the cursor, if there is one.
  local here = not self:in_tree() and self.placed[self:cursor_row()]
  local start
  for i, t in ipairs(list) do
    if here and t == here[1] then
      start = i
    end
  end
  self.thread_list = threads.list(list, {
    title = "Threads on " .. self.key,
    start = start,
    gone = function(t)
      return not rank[t.path]
    end,
  }, {
    open = function(t)
      -- The list may have been reloaded since: find the thread by its id.
      for _, now in ipairs(self.threads) do
        t = now.id == t.id and now or t
      end
      self:goto_thread(t)
    end,
    reply = function(t)
      self:reply_to(t)
    end,
    resolve = function(t)
      self:toggle_resolved(t)
    end,
  })
end

---------------------------------------------------------------------------
-- Private notes

function Session:load_notes()
  local list, err = notes.load(self.key)
  if not list then
    return fail("Could not read your notes", err)
  end
  self.my_notes = list
end

-- The row a note belongs on, and a remark when that is not quite its place.
function Session:note_row(note)
  if not note.line then
    return 1
  end
  local row = diff.find_row(self.rows, note.side, note.line)
  if not row then
    return 1, ("on line %d, which is not shown here"):format(note.line)
  end
  local r = self.rows[row]
  local l = r.line or (note.side == "LEFT" and r.left or r.right)
  return row, l.text ~= note.code and "this line has changed since" or nil
end

-- Stores a note (an empty one is removed) and shows the result.
function Session:put_note(note)
  local list, err = notes.put(self.key, note)
  if not list then
    fail("Could not save your notes", err)
    return false
  end
  self.my_notes = list
  if not self.closed then
    if self:current() then
      self:draw_threads()
    end
    self:draw_tree()
  end
  return true
end

function Session:write_note(note)
  local title = (note.body and "Edit note on %s (empty removes it)" or "Note on %s"):format(notes.where(note))
  input.open({ title = title, text = note.body, allow_empty = note.body ~= nil, verb = "save" }, function(body, reopen)
    if not self:put_note(vim.tbl_extend("force", note, { body = body })) then
      reopen()
    end
  end)
end

-- Writes a note on the line under the cursor, or edits the one that is there.
function Session:note()
  local f = self:current()
  if not f or self:in_tree() then
    return
  end
  local r = self.rows[self:cursor_row()]
  local l = diff.row_line(r, self:side()) or r.right or r.left
  local note = { path = f.path }
  if l then
    -- Unchanged lines count as the new side from either window.
    note.side, note.line = diff.anchor(l)
    note.kind, note.code = l.kind, l.text
  elseif r.kind ~= "file" then
    return notify("No code on this line to put a note on", vim.log.levels.WARN)
  end
  for _, n in ipairs(self.my_notes) do
    if notes.same(n, note) then
      note.body = n.body
    end
  end
  self:write_note(note)
end

-- Each path's place in the tree.
function Session:file_ranks()
  local rank = {}
  for i, index in ipairs(self.order) do
    rank[self.files[index].path] = i
  end
  return rank
end

-- In the order of the tree; notes on files that are gone come last.
function Session:sorted_notes()
  local rank = self:file_ranks()
  local list = vim.list_slice(self.my_notes)
  table.sort(list, function(a, b)
    if a.path ~= b.path then
      local x, y = rank[a.path] or math.huge, rank[b.path] or math.huge
      if x ~= y then
        return x < y
      end
      return a.path < b.path
    end
    if a.line ~= b.line then
      return (a.line or 0) < (b.line or 0)
    end
    return (a.side or "") < (b.side or "")
  end)
  return list
end

function Session:goto_note(note)
  for _, index in ipairs(self.order) do
    if self.files[index].path == note.path then
      self:show_file(index, { pos = note.line and { side = note.side, num = note.line } })
      self:goto_row((self:note_row(note)))
      local left = self.split and note.side == "LEFT" and valid_win(self.left_win)
      return api.nvim_set_current_win(left and self.left_win or self.main_win)
    end
  end
  notify(note.path .. " is not in the diff", vim.log.levels.WARN)
end

function Session:list_notes()
  if #self.my_notes == 0 then
    local key = config.options.keys.diff.note
    key = type(key) == "table" and key[1] or key
    return notify("No notes yet" .. (key and (", press %s on a line to write one"):format(key) or ""))
  end
  notes.list(self:sorted_notes(), "Your notes on " .. self.key, {
    open = function(note)
      self:goto_note(note)
    end,
    edit = function(note)
      self:write_note(note)
    end,
    remove = function(note)
      self:put_note(vim.tbl_extend("force", note, { body = "" }))
      return self:sorted_notes()
    end,
  })
end

---------------------------------------------------------------------------
-- Reviews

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
  show_thread = "Show the whole thread, or the unchanged lines",
  note = "Write or edit your private note on the line",
  notes = "List your notes",
  threads = "List the review threads",
  focus = "Switch between tree and diff",
  open = "Go to the file / fold the directory",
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
  local lines, width = {}, 20
  for _, group in ipairs({ { "common", "Everywhere" }, { "diff", "Diff" }, { "tree", "Tree" } }) do
    lines[#lines + 1] = group[2]
    local names = vim.tbl_keys(config.options.keys[group[1]])
    table.sort(names)
    for _, name in ipairs(names) do
      local keys = config.options.keys[group[1]][name]
      if keys then
        keys = type(keys) == "table" and table.concat(keys, " ") or keys
        lines[#lines + 1] = ("  %-14s %s"):format(keys, labels[name] or name)
        width = math.max(width, api.nvim_strwidth(lines[#lines]) + 2)
      end
    end
    lines[#lines + 1] = ""
  end
  lines[#lines + 1] = "Normal Vim motions, search and yank work as usual."
  width = math.min(math.max(width, #lines[#lines] + 2), vim.o.columns - 6)

  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modifiable = false
  local height = math.max(1, math.min(#lines, vim.o.lines - 6))
  api.nvim_open_win(buf, true, {
    relative = "editor",
    style = "minimal",
    border = "rounded",
    title = " ghpr ",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.floor((vim.o.columns - width) / 2),
  })
  for _, key in ipairs({ "q", "<Esc>", "?" }) do
    vim.keymap.set("n", key, "<Cmd>close<CR>", { buffer = buf, nowait = true })
  end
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
  if node.index ~= self.file then
    self:show_file(node.index)
  end
  self:layout()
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
    notes = { "list_notes" },
    threads = { "list_threads" },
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
