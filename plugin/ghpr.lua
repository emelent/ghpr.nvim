if vim.g.loaded_ghpr then
  return
end
vim.g.loaded_ghpr = true

vim.api.nvim_create_user_command("Ghpr", function(cmd)
  require("ghpr").command(cmd.args)
end, {
  nargs = "?",
  desc = "Review a GitHub pull request",
  complete = function(lead)
    return vim.tbl_filter(function(s)
      return vim.startswith(s, lead)
    end, { "open", "closed", "merged", "all" })
  end,
})
