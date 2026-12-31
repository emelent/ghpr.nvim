-- Everything GitHub, through the gh CLI. Callbacks run on the main loop as
-- cb(err, result), where err is a string or nil.
local diff = require("ghpr.diff")

local M = {}

function M.run(args, opts, cb)
  if vim.fn.executable("gh") == 0 then
    return cb("the GitHub CLI (gh) is not installed or not on PATH")
  end
  local cmd = vim.list_extend({ "gh" }, args)
  vim.system(cmd, {
    text = true,
    stdin = opts.stdin,
    env = { NO_COLOR = "1", GH_PROMPT_DISABLED = "1" },
  }, vim.schedule_wrap(function(res)
    if res.code ~= 0 then
      local msg = vim.trim(res.stderr or "")
      return cb(msg ~= "" and msg or ("gh exited with code " .. res.code))
    end
    cb(nil, res.stdout or "")
  end))
end

local function decode(text)
  return pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
end

local function run_json(args, opts, cb)
  M.run(args, opts, function(err, out)
    if err then
      return cb(err)
    end
    local ok, data = decode(out)
    if not ok then
      return cb("could not read gh's answer: " .. tostring(data))
    end
    cb(nil, data)
  end)
end

local function graphql(query, vars, cb)
  local body = vim.json.encode({ query = query, variables = vars })
  run_json({ "api", "graphql", "--input", "-" }, { stdin = body }, function(err, res)
    if err then
      return cb(err)
    end
    if res.errors and res.errors[1] then
      return cb(res.errors[1].message)
    end
    cb(nil, res.data)
  end)
end

-- Collects a paginated connection of the pull request.
local function pr_connection(repo, number, field, selection, cb)
  local owner, name = repo:match("^([^/]+)/(.+)$")
  local query = ([[query($owner: String!, $name: String!, $number: Int!, $cursor: String) {
    repository(owner: $owner, name: $name) { pullRequest(number: $number) {
      %s(first: 100, after: $cursor) { pageInfo { hasNextPage endCursor } nodes { %s } }
    } }
  }]]):format(field, selection)
  local all = {}
  local function page(cursor)
    graphql(query, { owner = owner, name = name, number = number, cursor = cursor }, function(err, data)
      if err then
        return cb(err)
      end
      local conn = data.repository.pullRequest[field]
      vim.list_extend(all, conn.nodes)
      if conn.pageInfo.hasNextPage then
        return page(conn.pageInfo.endCursor)
      end
      cb(nil, all)
    end)
  end
  page(nil)
end

local function api_write(method, endpoint, payload, cb)
  M.run({ "api", "-X", method, endpoint, "--input", "-" }, { stdin = vim.json.encode(payload) }, cb)
end

-- "123", "#123", a pull request URL or "owner/repo#123" -> number, repo?
function M.parse_ref(ref)
  ref = vim.trim(ref)
  local repo, n = ref:match("^https?://[^/]+/([^/]+/[^/#]+)/pull/(%d+)")
  if not repo then
    repo, n = ref:match("^([^/#%s]+/[^/#%s]+)#(%d+)$")
  end
  n = n or ref:match("^#?(%d+)$")
  return tonumber(n), repo
end

function M.current_repo(cb)
  M.run({ "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner" }, {}, function(err, out)
    cb(err, out and vim.trim(out))
  end)
end

function M.current_user(cb)
  M.run({ "api", "user", "-q", ".login" }, {}, function(err, out)
    cb(err, out and vim.trim(out))
  end)
end

function M.list(repo, state, limit, cb)
  run_json({
    "pr", "list", "-R", repo, "--state", state, "--limit", tostring(limit),
    "--json", "number,title,state,author,isDraft,reviewDecision",
  }, {}, cb)
end

function M.view(repo, number, cb)
  run_json({
    "pr", "view", tostring(number), "-R", repo,
    "--json", "id,number,title,state,url,baseRefName,baseRefOid,headRefName,headRefOid,isDraft,author,latestReviews",
  }, {}, cb)
end

function M.files(repo, number, cb)
  M.run({ "pr", "diff", tostring(number), "-R", repo }, {}, function(err, out)
    if not err then
      return cb(nil, diff.parse(out))
    end
    if not err:find("406", 1, true) and not err:find("exceeded the maximum", 1, true) then
      return cb(err)
    end
    -- Over 300 files GitHub refuses the diff; the files API serves 3000.
    local endpoint = ("repos/%s/pulls/%d/files?per_page=100"):format(repo, number)
    M.run({ "api", "--paginate", "--jq", ".[]", endpoint }, {}, function(api_err, lines)
      if api_err then
        return cb(api_err)
      end
      local entries = {}
      for line in vim.gsplit(lines, "\n", { plain = true, trimempty = true }) do
        local ok, e = decode(line)
        if not ok then
          return cb("could not read the file list: " .. tostring(e))
        end
        entries[#entries + 1] = e
      end
      cb(nil, diff.from_api(entries))
    end)
  end)
end

-- The commit the pull request's diff is taken against.
function M.merge_base(repo, base, head, cb)
  local endpoint = ("repos/%s/compare/%s...%s"):format(repo, base, head)
  M.run({ "api", endpoint, "--jq", ".merge_base_commit.sha" }, {}, function(err, out)
    cb(err, out and vim.trim(out))
  end)
end

-- A file at a commit: from the local clone when it has it, else from GitHub.
function M.content(repo, root, sha, path, cb)
  local function remote()
    local escaped = vim.uri_encode(path, "rfc3986"):gsub("%%2F", "/")
    local endpoint = ("repos/%s/contents/%s?ref=%s"):format(repo, escaped, sha)
    M.run({ "api", "-H", "Accept: application/vnd.github.raw+json", endpoint }, {}, cb)
  end
  if not root then
    return remote()
  end
  vim.system({ "git", "-C", root, "show", sha .. ":" .. path }, { text = true }, vim.schedule_wrap(function(res)
    if res.code == 0 then
      return cb(nil, res.stdout or "")
    end
    remote()
  end))
end

-- Whether the clone at root has the pull request checked out:
-- "ok" (local commits on top are fine), "behind" (right branch, older commit)
-- or "missing".
function M.checkout_state(root, pr, cb)
  if not root then
    return cb("missing")
  end
  local function git(args, done)
    vim.system(vim.list_extend({ "git", "-C", root }, args), { text = true }, vim.schedule_wrap(done))
  end
  git({ "merge-base", "--is-ancestor", pr.headRefOid, "HEAD" }, function(res)
    if res.code == 0 then
      return cb("ok")
    end
    git({ "branch", "--show-current" }, function(branch)
      cb(vim.trim(branch.stdout or "") == pr.headRefName and "behind" or "missing")
    end)
  end)
end

function M.threads(repo, number, cb)
  local selection = [[id isResolved isOutdated path line originalLine diffSide subjectType
    comments(first: 100) { nodes { databaseId body createdAt url author { login } } }]]
  pr_connection(repo, number, "reviewThreads", selection, function(err, nodes)
    if err then
      return cb(err)
    end
    cb(nil, vim.tbl_map(function(n)
      return {
        id = n.id,
        path = n.path,
        resolved = n.isResolved,
        outdated = n.isOutdated,
        line = n.subjectType ~= "FILE" and n.line or nil,
        original_line = n.originalLine,
        on_file = n.subjectType == "FILE",
        side = n.diffSide or "RIGHT",
        comments = vim.tbl_map(function(c)
          return {
            id = c.databaseId,
            body = c.body,
            author = c.author and c.author.login or "ghost",
            created = c.createdAt,
          }
        end, n.comments.nodes),
      }
    end, nodes))
  end)
end

-- Set of paths ticked as viewed. GitHub unticks files that change afterwards.
function M.viewed(repo, number, cb)
  pr_connection(repo, number, "files", "path viewerViewedState", function(err, nodes)
    if err then
      return cb(err)
    end
    local set = {}
    for _, n in ipairs(nodes) do
      if n.viewerViewedState == "VIEWED" then
        set[n.path] = true
      end
    end
    cb(nil, set)
  end)
end

function M.set_viewed(pr_id, paths, viewed, cb)
  local mutation = viewed and "markFileAsViewed" or "unmarkFileAsViewed"
  local function batch(from)
    local decl, fields, vars = { "$id: ID!" }, {}, { id = pr_id }
    for i = from, math.min(from + 49, #paths) do
      decl[#decl + 1] = ("$p%d: String!"):format(i)
      fields[#fields + 1] = ("m%d: %s(input: {pullRequestId: $id, path: $p%d}) { clientMutationId }"):format(i, mutation, i)
      vars["p" .. i] = paths[i]
    end
    local query = ("mutation(%s) { %s }"):format(table.concat(decl, ", "), table.concat(fields, " "))
    graphql(query, vars, function(err)
      if err or from + 50 > #paths then
        return cb(err)
      end
      batch(from + 50)
    end)
  end
  batch(1)
end

function M.set_resolved(thread_id, resolved, cb)
  local mutation = resolved and "resolveReviewThread" or "unresolveReviewThread"
  graphql(("mutation($id: ID!) { %s(input: {threadId: $id}) { thread { id } } }"):format(mutation), { id = thread_id }, cb)
end

-- target: see diff.comment_target
function M.add_comment(repo, number, sha, path, target, body, cb)
  local payload = { body = body, commit_id = sha, path = path }
  if target.file then
    payload.subject_type = "file"
  else
    payload.line, payload.side = target.line, target.side
    payload.start_line, payload.start_side = target.start_line, target.start_side
  end
  api_write("POST", ("repos/%s/pulls/%d/comments"):format(repo, number), payload, cb)
end

function M.reply(repo, number, comment_id, body, cb)
  api_write("POST", ("repos/%s/pulls/%d/comments/%d/replies"):format(repo, number, comment_id), { body = body }, cb)
end

function M.edit_comment(repo, comment_id, body, cb)
  api_write("PATCH", ("repos/%s/pulls/comments/%d"):format(repo, comment_id), { body = body }, cb)
end

function M.delete_comment(repo, comment_id, cb)
  M.run({ "api", "-X", "DELETE", ("repos/%s/pulls/comments/%d"):format(repo, comment_id) }, {}, cb)
end

function M.pr_comment(repo, number, body, cb)
  M.run({ "pr", "comment", tostring(number), "-R", repo, "--body-file", "-" }, { stdin = body }, cb)
end

-- event: "approve", "request-changes" or "comment"
function M.review(repo, number, event, body, cb)
  local args, opts = { "pr", "review", tostring(number), "-R", repo, "--" .. event }, {}
  if body ~= "" then
    vim.list_extend(args, { "--body-file", "-" })
    opts.stdin = body
  end
  M.run(args, opts, cb)
end

return M
