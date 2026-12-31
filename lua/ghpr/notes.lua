-- Private notes on lines, to come back to. They never leave this machine: one
-- JSON file holds them, by pull request.
--   { path, side, line, kind, code, body }; without a line it is on the file.
local list = require("ghpr.list")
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
  return list.open(notes, {
    title = title,
    footer = "<CR> go there · e edit · d remove · q close",
    filetype = "ghpr-notes",
    render = function(note)
      local lines = { { { M.where(note), "GhprTitle" } } }
      if note.code then
        local group = note.kind == "add" and "GhprAdded" or note.kind == "del" and "GhprRemoved" or "GhprMuted"
        lines[2] = { { "  " .. (signs[note.kind] or "  ") .. vim.trim(note.code), group } }
      end
      for n, text in ipairs(vim.split(note.body, "\n", { plain = true })) do
        lines[#lines + 1] = { { (n == 1 and "  ⚑ " or "    ") .. text, "GhprNote" } }
      end
      return lines
    end,
    keys = {
      { { "<CR>", "l", "<2-LeftMouse>" }, "Go to the line", function(note, window)
        window.close()
        actions.open(note)
      end },
      { { "e", "a" }, "Edit the note", function(note, window)
        window.close()
        actions.edit(note)
      end },
      { { "d", "x" }, "Remove the note", function(note, window)
        window.update(actions.remove(note))
      end },
    },
    close = { "q", "<Esc>", "A" },
  })
end

return M
