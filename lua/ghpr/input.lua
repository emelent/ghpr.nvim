-- A floating markdown buffer to write a comment or note in. :w or <C-s> sends it,
-- q cancels.
local M = {}

-- opts: title, text, allow_empty, verb ("send")
-- on_submit(body, reopen): call reopen() if sending failed, to get the text back.
function M.open(opts, on_submit)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, "ghpr://input/" .. buf)
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "markdown"
  local original = opts.text or ""
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(original, "\n", { plain = true }))
  vim.bo[buf].modified = false

  local width = math.min(90, vim.o.columns - 4)
  local height = math.max(6, math.min(14, vim.o.lines - 6))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, vim.o.lines - height - 5),
    col = math.floor((vim.o.columns - width) / 2),
    border = "rounded",
    title = " " .. opts.title .. " ",
    footer = (" <C-s> or :w %s · q cancel "):format(opts.verb or "send"),
    footer_pos = "right",
  })
  vim.wo[win][0].wrap = true
  vim.wo[win][0].linebreak = true
  vim.wo[win][0].number = false
  vim.wo[win][0].relativenumber = false

  local function text()
    return vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
  end
  local function close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end

  local sent = false
  local function submit()
    if sent then
      return
    end
    local body = text()
    if body == "" and not opts.allow_empty then
      vim.notify("Nothing written yet", vim.log.levels.WARN, { title = "ghpr" })
      return
    end
    sent = true
    vim.bo[buf].modified = false
    vim.cmd.stopinsert()
    -- Scheduled so that with :wq the :q closes this window, not another one.
    vim.schedule(close)
    on_submit(body, function()
      M.open(vim.tbl_extend("force", opts, { text = body }), on_submit)
    end)
  end

  vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = submit })
  vim.keymap.set({ "n", "i" }, "<C-s>", submit, { buffer = buf, desc = "Send" })
  vim.keymap.set("n", "q", function()
    if text() ~= vim.trim(original) and vim.fn.confirm("Discard what you wrote?", "&Discard\n&Keep", 2) ~= 1 then
      return
    end
    close()
  end, { buffer = buf, desc = "Cancel" })
  if original == "" then
    vim.cmd.startinsert()
  end
end

return M
