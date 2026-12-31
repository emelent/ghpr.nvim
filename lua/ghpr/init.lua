local config = require("ghpr.config")
local gh = require("ghpr.gh")
local hl = require("ghpr.hl")

local M = {}

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "ghpr" })
end

local function init()
  hl.setup()
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = vim.api.nvim_create_augroup("ghpr_hl", { clear = true }),
    callback = hl.setup,
  })
end

-- Optional: everything works with the defaults without calling it.
function M.setup(opts)
  config.setup(opts)
end

function M.open(repo, number)
  init()
  return require("ghpr.session").open(repo, number)
end

local decisions = { APPROVED = "✓", CHANGES_REQUESTED = "✗" }

function M.list(repo, state)
  gh.list(repo, state, config.options.list_limit, function(err, prs)
    if err then
      return notify("Could not list pull requests: " .. err, vim.log.levels.ERROR)
    end
    if #prs == 0 then
      return notify(("No %spull requests in %s"):format(state == "all" and "" or state .. " ", repo))
    end
    vim.ui.select(prs, {
      prompt = ("Pull requests in %s (%s)"):format(repo, state),
      format_item = function(pr)
        local tags = pr.isDraft and " [draft]" or ""
        if state == "all" then
          tags = tags .. " [" .. pr.state:lower() .. "]"
        end
        local author = pr.author and pr.author.login or "ghost"
        return ("%s #%d %s%s  @%s"):format(decisions[pr.reviewDecision] or " ", pr.number, pr.title, tags, author)
      end,
    }, function(pr)
      if pr then
        M.open(repo, pr.number)
      end
    end)
  end)
end

-- :Ghpr [<number>|<url>|owner/repo#<number>|open|closed|merged|all]
function M.command(arg)
  arg = vim.trim(arg or "")
  local state = arg == "" and "open" or arg
  local listing = vim.tbl_contains({ "open", "closed", "merged", "all" }, state)
  local number, repo
  if not listing then
    number, repo = gh.parse_ref(arg)
    if not number then
      return notify("Not a pull request: " .. arg, vim.log.levels.ERROR)
    end
  end

  local function go(name)
    if listing then
      M.list(name, state)
    else
      M.open(name, number)
    end
  end
  if repo then
    return go(repo)
  end
  gh.current_repo(function(err, name)
    if err then
      return notify("Could not find this directory's repository: " .. err, vim.log.levels.ERROR)
    end
    go(name)
  end)
end

return M
