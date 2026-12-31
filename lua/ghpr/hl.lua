-- The same look as evil-twin.nvim: panels, tints and line colours blended from
-- the active colorscheme. A Ghpr* group set by the user or the colorscheme wins.
local M = {}

local function blend(from, to, amount)
  local out = 0
  for shift = 16, 0, -8 do
    local a, b = bit.band(bit.rshift(from, shift), 255), bit.band(bit.rshift(to, shift), 255)
    out = out * 256 + math.floor(a + (b - a) * amount + 0.5)
  end
  return out
end

-- The first colour the colorscheme gives one of these groups.
local function pick(attr, groups, fallback)
  for _, g in ipairs(groups) do
    local hl = vim.api.nvim_get_hl(0, { name = g, link = false })
    local c = hl[attr]
    if hl.reverse then
      c = hl[attr == "fg" and "bg" or "fg"]
    end
    if c then
      return c
    end
  end
  return fallback
end

local function palette()
  local dark = vim.o.background == "dark"
  local own_bg = pick("bg", { "Normal" })
  local bg = own_bg or (dark and 0x101010 or 0xf8f8f8)
  local fg = pick("fg", { "Normal" }, dark and 0xe0e0e0 or 0x202020)
  local green = pick("fg", { "diffAdded", "GitSignsAdd", "Added" }, 0x2ea043)
  local red = pick("fg", { "diffRemoved", "GitSignsDelete", "Removed" }, 0xf85149)
  local amber = pick("fg", { "DiagnosticWarn", "WarningMsg" }, 0xbb8009)
  local muted = pick("fg", { "Comment" }, blend(bg, fg, 0.5))
  local num = pick("fg", { "LineNr" }, muted)
  local function tint(n)
    return blend(bg, fg, n)
  end
  local panel = tint(0.04)
  return {
    -- No background of its own keeps a transparent editor transparent.
    GhprNormal = { fg = fg, bg = own_bg },
    GhprPanel = { fg = fg, bg = panel },
    GhprSelected = { bg = blend(pick("bg", { "Visual" }, tint(0.2)), fg, 0.12), bold = true },
    GhprSelectedInactive = { bg = tint(0.12) },
    GhprCurrent = { bg = tint(0.12) },
    GhprBorder = { fg = tint(0.18), bg = panel },
    GhprHeader = { fg = fg, bg = panel },
    GhprHeaderMuted = { fg = muted, bg = panel },
    GhprHeaderViewed = { fg = green, bg = panel },
    GhprHunk = { fg = muted, bg = tint(0.09) },
    GhprHunkCursor = { bg = tint(0.16) },
    GhprFiller = { bg = tint(0.06) },
    GhprNum = { fg = num, bg = own_bg },
    GhprNumAdd = { fg = green, bg = blend(bg, green, 0.2) },
    GhprNumDel = { fg = red, bg = blend(bg, red, 0.2) },
    GhprAdd = { bg = blend(bg, green, 0.2) },
    GhprDelete = { bg = blend(bg, red, 0.2) },
    GhprAddWord = { bg = blend(bg, green, 0.45) },
    GhprDeleteWord = { bg = blend(bg, red, 0.45) },
    GhprContextCursor = { bg = tint(0.08) },
    GhprAddCursor = { bg = blend(bg, green, 0.3) },
    GhprDeleteCursor = { bg = blend(bg, red, 0.3) },
    GhprRail = { fg = tint(0.2), bg = panel },
    GhprRailAdd = { fg = blend(bg, green, 0.4), bg = panel },
    GhprRailDel = { fg = blend(bg, red, 0.4), bg = panel },
    GhprRailActive = { fg = blend(bg, fg, 0.55), bg = panel },
    GhprRailAddActive = { fg = green, bg = panel },
    GhprRailDelActive = { fg = red, bg = panel },
    -- Only a foreground, as these are drawn on more than one background.
    GhprTitle = { fg = fg, bold = true },
    GhprMuted = { fg = muted },
    GhprDir = { fg = fg },
    GhprFile = { fg = fg },
    GhprViewed = { fg = green },
    GhprPartial = { fg = amber },
    GhprAdded = { fg = green },
    GhprRemoved = { fg = red },
    GhprThreadBorder = { fg = tint(0.35) },
    GhprThreadAuthor = { fg = pick("fg", { "Identifier" }, fg), bold = true },
    GhprThreadBody = { fg = fg },
    GhprThreadOpen = { fg = amber },
    GhprThreadResolved = { fg = green },
    GhprNote = { fg = pick("fg", { "DiagnosticInfo" }, fg) },
    GhprApproved = { fg = green },
    GhprChanges = { fg = red },
  }
end

-- Used when the terminal has no true colour.
local links = {
  GhprNormal = "Normal",
  GhprPanel = "NormalFloat",
  GhprSelected = "Visual",
  GhprSelectedInactive = "CursorLine",
  GhprCurrent = "CursorLine",
  GhprBorder = "WinSeparator",
  GhprHeader = "Title",
  GhprHeaderMuted = "Comment",
  GhprHeaderViewed = "Added",
  GhprHunk = "Folded",
  GhprHunkCursor = "Visual",
  GhprFiller = "NonText",
  GhprNum = "LineNr",
  GhprNumAdd = "DiffAdd",
  GhprNumDel = "DiffDelete",
  GhprAdd = "DiffAdd",
  GhprDelete = "DiffDelete",
  GhprAddWord = "DiffText",
  GhprDeleteWord = "DiffText",
  GhprContextCursor = "CursorLine",
  GhprAddCursor = "Visual",
  GhprDeleteCursor = "Visual",
  GhprRail = "LineNr",
  GhprRailAdd = "Added",
  GhprRailDel = "Removed",
  GhprRailActive = "CursorLineNr",
  GhprRailAddActive = "Added",
  GhprRailDelActive = "Removed",
  GhprTitle = "Title",
  GhprMuted = "Comment",
  GhprDir = "NormalFloat",
  GhprFile = "NormalFloat",
  GhprViewed = "Added",
  GhprPartial = "Changed",
  GhprAdded = "Added",
  GhprRemoved = "Removed",
  GhprThreadBorder = "Comment",
  GhprThreadAuthor = "Identifier",
  GhprThreadBody = "Normal",
  GhprThreadOpen = "DiagnosticWarn",
  GhprThreadResolved = "DiagnosticOk",
  GhprNote = "DiagnosticInfo",
  GhprApproved = "DiagnosticOk",
  GhprChanges = "DiagnosticError",
}

local ours = {} -- what each group looked like when it was last set here

function M.setup()
  local colours = vim.o.termguicolors and palette() or nil
  for name, target in pairs(links) do
    local now = vim.api.nvim_get_hl(0, { name = name })
    if next(now) == nil or vim.deep_equal(now, ours[name]) then
      vim.api.nvim_set_hl(0, name, colours and colours[name] or { link = target })
      ours[name] = vim.api.nvim_get_hl(0, { name = name })
    end
  end
  vim.api.nvim_set_hl(0, "GhprHiddenCursor", { blend = 100, nocombine = true })
end

return M
