-- A floating window listing items of a few lines each; j and k go from one item
-- to the next. The lists of notes and of threads use it.
local M = {}

-- opts: title, footer, filetype, start (index of the item to begin on),
--   render(item): its lines, each a list of { text, group } chunks,
--   keys: { { lhs list, description, fn(item, list) } }, close: lhs list
-- Returns the list: list.close(), list.is_open(), list.update(items). Updating
-- keeps the cursor's place, and closes the window when nothing is left.
function M.open(items, opts)
  local ns = vim.api.nvim_create_namespace("ghpr_list")
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = opts.filetype
  local starts, owner = {}, {}

  local function draw()
    local lines, marks = {}, {}
    starts, owner = {}, {}
    for i, item in ipairs(items) do
      starts[i] = #lines + 1
      for _, chunks in ipairs(opts.render(item)) do
        local text = ""
        for _, c in ipairs(chunks) do
          marks[#marks + 1] = { #lines, #text, #text + #c[1], c[2] }
          text = text .. c[1]
        end
        lines[#lines + 1] = text
        owner[#lines] = i
      end
      if i < #items then
        lines[#lines + 1] = ""
        owner[#lines] = i
      end
    end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, m in ipairs(marks) do
      if m[4] then
        vim.api.nvim_buf_set_extmark(buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
      end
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
    title = " " .. opts.title .. " ",
    footer = " " .. opts.footer .. " ",
    footer_pos = "right",
  })
  vim.wo[win][0].cursorline = true
  vim.wo[win][0].wrap = true
  vim.wo[win][0].linebreak = true

  local list = {}
  local function index()
    return owner[vim.api.nvim_win_get_cursor(win)[1]] or 1
  end
  local function go(i)
    vim.api.nvim_win_set_cursor(win, { starts[math.max(1, math.min(i, #items))], 0 })
  end
  function list.is_open()
    return vim.api.nvim_win_is_valid(win)
  end
  function list.close()
    if list.is_open() then
      vim.api.nvim_win_close(win, true)
    end
  end
  function list.update(new)
    if not list.is_open() then
      return
    end
    if #new == 0 then
      return list.close()
    end
    local i = index()
    items = new
    draw()
    go(i)
  end

  local function map(keys, desc, fn)
    for _, lhs in ipairs(keys) do
      vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
    end
  end
  map({ "j", "<Down>" }, "Next", function()
    go(index() + vim.v.count1)
  end)
  map({ "k", "<Up>" }, "Previous", function()
    go(index() - vim.v.count1)
  end)
  for _, k in ipairs(opts.keys) do
    map(k[1], k[2], function()
      k[3](items[index()], list)
    end)
  end
  map(opts.close, "Close", list.close)
  go(opts.start or 1)
  return list
end

return M
