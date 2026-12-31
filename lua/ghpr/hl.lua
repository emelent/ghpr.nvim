-- Every colour comes from the active colorscheme. All groups are set with
-- `default`, so a colorscheme or the user can override any Ghpr* group.
local M = {}

local links = {
  GhprHunk = "Folded",
  GhprFiller = "CursorLine",
  GhprNum = "LineNr",
  GhprNumAdd = "Added",
  GhprNumDel = "Removed",
  GhprTitle = "Title",
  GhprMuted = "Comment",
  GhprDir = "Directory",
  GhprFile = "Normal",
  GhprViewed = "Comment",
  GhprCurrent = "Visual",
  GhprAdded = "Added",
  GhprRemoved = "Removed",
  GhprThreadBorder = "FloatBorder",
  GhprThreadAuthor = "Identifier",
  GhprThreadBody = "Normal",
  GhprThreadOpen = "DiagnosticWarn",
  GhprThreadResolved = "DiagnosticOk",
  GhprApproved = "DiagnosticOk",
  GhprChanges = "DiagnosticError",
}

function M.setup()
  for name, target in pairs(links) do
    vim.api.nvim_set_hl(0, name, { link = target, default = true })
  end
  -- Only the background of DiffAdd/DiffDelete, so syntax colours stay visible.
  for name, target in pairs({ GhprAdd = "DiffAdd", GhprDelete = "DiffDelete" }) do
    local src = vim.api.nvim_get_hl(0, { name = target, link = false })
    if src.bg and not src.reverse then
      vim.api.nvim_set_hl(0, name, { bg = src.bg, default = true })
    else
      vim.api.nvim_set_hl(0, name, { link = target, default = true })
    end
  end
end

return M
