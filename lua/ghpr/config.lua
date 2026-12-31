local M = {}

M.defaults = {
  split = false, -- start side by side
  full = false, -- start with whole files instead of only the hunks
  tree_width = 38,
  thread_lines = 14, -- longer threads are cut off in the diff; `gt` shows all of it
  list_limit = 100,
  -- Each action takes one key, a list of keys, or false to leave it unmapped.
  keys = {
    diff = {
      next_change = { "J", "]c" },
      prev_change = { "K", "[c" },
      next_thread = "]t",
      prev_thread = "[t",
      comment = "c", -- also in visual mode, on the selected lines
      reply = "r",
      resolve = "x",
      edit = "e",
      delete = "d",
      show_thread = { "gt", "<CR>" },
      note = "a", -- private, kept on this machine
      focus = { "<Tab>", ";" },
      edit_file = "o", -- open the real file in a tab, at this line
    },
    tree = {
      open = { "<CR>", "l", "o", "<2-LeftMouse>" },
      collapse = "h",
      collapse_all = "H",
      expand_all = "L",
      focus = { "<Tab>", ";" },
    },
    -- Mapped in both the diff and the file tree.
    common = {
      next_file = "]f",
      prev_file = "[f",
      pick_file = "<C-p>",
      viewed = "m",
      split = "s",
      full = "F",
      toggle_tree = "f",
      edit_file = "gf", -- the same, and also from the tree
      review = "v",
      pr_comment = "C",
      notes = "A",
      threads = "T",
      browser = "O",
      refresh = "R",
      help = { "?", "g?" },
      quit = "q",
    },
  },
}

M.options = vim.deepcopy(M.defaults)

function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
end

return M
