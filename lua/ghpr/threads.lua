-- Review threads as virtual lines below the code, and in full in a float.
local M = {}

-- Word-wraps one line of text to a display width.
function M.wrap(text, width)
  text = text:gsub("\t", "    ")
  if vim.fn.strdisplaywidth(text) <= width then
    return { text }
  end
  local out, cur = {}, ""
  for word, space in text:gmatch("(%S*)(%s*)") do
    if cur ~= "" and vim.fn.strdisplaywidth(cur .. word) > width then
      out[#out + 1] = (cur:gsub("%s+$", ""))
      cur = ""
    end
    while vim.fn.strdisplaywidth(word) > width do
      local n = width
      while n > 1 and vim.fn.strdisplaywidth(vim.fn.strcharpart(word, 0, n)) > width do
        n = n - 1
      end
      out[#out + 1] = vim.fn.strcharpart(word, 0, n)
      word = vim.fn.strcharpart(word, n)
    end
    cur = cur .. word .. space
  end
  if vim.trim(cur) ~= "" then
    out[#out + 1] = (cur:gsub("%s+$", ""))
  end
  return out
end

local function body_lines(comment)
  local body = comment.body:gsub("\r", ""):gsub("<!%-%-.-%-%->", "")
  return vim.split(vim.trim(body), "\n", { plain = true })
end

function M.summary(t)
  local c = t.comments[1]
  return c and ("@%s: %s"):format(c.author, body_lines(c)[1]) or "(empty thread)"
end

local function state_chunk(t)
  if t.busy then
    return { "… " .. t.busy, "GhprMuted" }
  elseif t.resolved then
    return { "✓ resolved", "GhprThreadResolved" }
  end
  return { "● open", "GhprThreadOpen" }
end

-- Lines of highlighted chunks. Resolved threads take a single line.
function M.virt_lines(t, width, max)
  width = math.max(20, math.min(width, 100))
  local border = "GhprThreadBorder"
  if t.resolved then
    local extra = #t.comments > 1 and (" +%d"):format(#t.comments - 1) or ""
    local text = M.wrap(M.summary(t), width - 20)[1] or ""
    return { { { "╶ ", border }, state_chunk(t), { "  " .. text .. extra, "GhprMuted" } } }
  end

  local lines = {}
  for i, c in ipairs(t.comments) do
    local head = {
      { i == 1 and "╭ " or "├ ", border },
      { "@" .. c.author, "GhprThreadAuthor" },
      { " · " .. c.created:sub(1, 10), "GhprMuted" },
    }
    if i == 1 then
      vim.list_extend(head, { { "  " }, state_chunk(t) })
      if not t.on_file and not t.line then
        head[#head + 1] = { ("  outdated, was line %s"):format(t.original_line or "?"), "GhprMuted" }
      end
    end
    lines[#lines + 1] = head
    for _, raw in ipairs(body_lines(c)) do
      for _, text in ipairs(M.wrap(raw, width - 2)) do
        lines[#lines + 1] = { { "│ ", border }, { text, "GhprThreadBody" } }
      end
    end
  end
  if #lines > max then
    local hidden = #lines - max + 1
    lines = vim.list_slice(lines, 1, max - 1)
    lines[#lines + 1] = { { "╰ ", border }, { ("%d more lines, gt shows all"):format(hidden), "GhprMuted" } }
  else
    lines[#lines + 1] = { { "╰", border } }
  end
  return lines
end

function M.float(list)
  local lines = {}
  for _, t in ipairs(list) do
    lines[#lines + 1] = "# " .. (t.resolved and "Resolved" or "Open") .. " thread"
    for _, c in ipairs(t.comments) do
      vim.list_extend(lines, { "", ("**@%s** · %s"):format(c.author, c.created:sub(1, 16):gsub("T", " ")), "" })
      vim.list_extend(lines, body_lines(c))
    end
    lines[#lines + 1] = ""
  end
  local _, win = vim.lsp.util.open_floating_preview(lines, "markdown", {
    border = "rounded",
    max_width = 100,
    max_height = math.floor(vim.o.lines * 0.7),
    focus_id = "ghpr_thread",
  })
  return win
end

return M
