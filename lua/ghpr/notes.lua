-- Private notes on lines, to come back to. They never leave this machine: one
-- JSON file holds them, by pull request.
--   { path, side, line, kind, code, body }; without a line it is on the file.
local threads = require("ghpr.threads")

local M = {}

local signs = { add = "+ ", del = "- ", context = "  " }

function M.file()
  return vim.fs.joinpath(vim.fn.stdpath("data"), "ghpr", "notes.json")
end

-- Everything stored, or nil and the reason. A missing file is an empty store.
local function read()
  local path = M.file()
  if not vim.uv.fs_stat(path) then
    return {}
  end
  local f, err = io.open(path, "r")
  if not f then
    return nil, err
  end
  local text = f:read("*a")
  f:close()
  local ok, all = pcall(vim.json.decode, text)
  if not ok or type(all) ~= "table" then
    return nil, path .. " is not valid JSON"
  end
  return all
end

-- Through a temporary file, so a crash cannot leave half of it.
local function write(all)
  local path = M.file()
  local tmp = ("%s.%d.tmp"):format(path, vim.uv.os_getpid())
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f, err = io.open(tmp, "w")
  if not f then
    return err
  end
  local ok
  ok, err = f:write(vim.json.encode(all))
  local closed, close_err = f:close()
  if ok and closed then
    ok, err = vim.uv.fs_rename(tmp, path)
  else
    ok, err = nil, err or close_err
  end
  if not ok then
    os.remove(tmp)
    return err
  end
end

function M.same(a, b)
  return a.path == b.path and a.side == b.side and a.line == b.line
end

-- The notes of a pull request, or nil and the reason.
function M.load(key)
  local all, err = read()
  if not all then
    return nil, err
  end
  return all[key:lower()] or {}
end

-- Stores a note in place of the one on the same line; an empty body removes it.
-- Reads the file again first, to keep what another Neovim wrote meanwhile.
-- Returns the new list, or nil and the reason.
function M.put(key, note)
  local all, err = read()
  if not all then
    return nil, err
  end
  key = key:lower()
  local list = vim.tbl_filter(function(n)
    return not M.same(n, note)
  end, all[key] or {})
  if note.body ~= "" then
    list[#list + 1] = note
  end
  all[key] = #list > 0 and list or nil
  err = write(all)
  if err then
    return nil, err
  end
  return list
end

function M.where(note)
  if not note.line then
    return note.path
  end
  return ("%s:%d%s"):format(note.path, note.line, note.side == "LEFT" and " (removed)" or "")
end

-- Lines of highlighted chunks; `remark` says what is off about its place.
function M.virt_lines(note, width, remark)
  width = math.max(20, math.min(width, 100))
  local lines = {}
  for _, raw in ipairs(vim.split(note.body, "\n", { plain = true })) do
    for _, text in ipairs(threads.wrap(raw, width - 2)) do
      lines[#lines + 1] = { { #lines == 0 and "⚑ " or "  ", "GhprNote" }, { text, "GhprNote" } }
    end
  end
  if remark then
    lines[#lines + 1] = { { "  " .. remark, "GhprMuted" } }
  end
  return lines
end

-- A window listing notes. actions: open(note), edit(note), and
-- remove(note), which returns the notes that are left.
function M.list(notes, title, actions)
  local ns = vim.api.nvim_create_namespace("ghpr_notes")
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "ghpr-notes"
  local starts, owner = {}, {}

  local function draw()
    local lines, groups = {}, {}
    starts, owner = {}, {}
    for i, note in ipairs(notes) do
      local function add(text, group)
        lines[#lines + 1] = text
        groups[#lines] = group
        owner[#lines] = i
      end
      starts[i] = #lines + 1
      add(M.where(note), "GhprTitle")
      if note.code then
        local group = note.kind == "add" and "GhprAdded" or note.kind == "del" and "GhprRemoved" or "GhprMuted"
        add("  " .. (signs[note.kind] or "  ") .. vim.trim(note.code), group)
      end
      for n, text in ipairs(vim.split(note.body, "\n", { plain = true })) do
        add((n == 1 and "  ⚑ " or "    ") .. text, "GhprNote")
      end
      if i < #notes then
        add("")
      end
    end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for row, group in pairs(groups) do
      vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, { end_col = #lines[row], hl_group = group })
    end
    return #lines
  end

  local count = draw()
  local width = math.min(100, vim.o.columns - 4)
  local height = math.max(1, math.min(math.max(count, 6), math.floor(vim.o.lines * 0.7)))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    style = "minimal",
    border = "rounded",
    title = " " .. title .. " ",
    footer = " <CR> go there · e edit · d remove · q close ",
    footer_pos = "right",
  })
  vim.wo[win][0].cursorline = true
  vim.wo[win][0].wrap = true
  vim.wo[win][0].linebreak = true

  local function index()
    return owner[vim.api.nvim_win_get_cursor(win)[1]] or 1
  end
  local function go(i)
    vim.api.nvim_win_set_cursor(win, { starts[math.max(1, math.min(i, #notes))], 0 })
  end
  local function close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  local function map(keys, desc, fn)
    for _, lhs in ipairs(keys) do
      vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
    end
  end

  map({ "j", "<Down>" }, "Next note", function()
    go(index() + vim.v.count1)
  end)
  map({ "k", "<Up>" }, "Previous note", function()
    go(index() - vim.v.count1)
  end)
  map({ "<CR>", "l", "<2-LeftMouse>" }, "Go to the line", function()
    local note = notes[index()]
    close()
    actions.open(note)
  end)
  map({ "e", "a" }, "Edit the note", function()
    local note = notes[index()]
    close()
    actions.edit(note)
  end)
  map({ "d", "x" }, "Remove the note", function()
    local i = index()
    notes = actions.remove(notes[i])
    if #notes == 0 then
      return close()
    end
    draw()
    go(i)
  end)
  map({ "q", "<Esc>", "A" }, "Close", close)
end

return M
