-- Unified diff parsing and the row model the diff view is drawn from.
--
-- file: { path, old_path, status, additions, deletions, binary, omitted, hunks }
-- hunk: { header, old_start, old_count, new_start, new_count, lines }
-- line: { kind = "context"|"add"|"del", old, new, text, hunk }
--   `hunk` is the hunk's index; lines added around the hunks in the full-file
--   view have none, and GitHub takes no comments on them.
local M = {}

local escapes = { a = "\a", b = "\b", t = "\t", n = "\n", v = "\v", f = "\f", r = "\r", ['"'] = '"', ["\\"] = "\\" }

-- Git C-quotes paths with unusual characters: "a/caf\303\251.txt".
local function unquote(path)
  local inner = path:match('^"(.*)"$')
  if not inner then
    return (path:gsub("\t$", ""))
  end
  local out, i = {}, 1
  while i <= #inner do
    local c = inner:sub(i, i)
    if c ~= "\\" then
      out[#out + 1] = c
      i = i + 1
    else
      local oct = inner:match("^%d%d%d", i + 1)
      if oct then
        out[#out + 1] = string.char(tonumber(oct, 8))
        i = i + 4
      else
        local e = inner:sub(i + 1, i + 1)
        out[#out + 1] = escapes[e] or e
        i = i + 2
      end
    end
  end
  return table.concat(out)
end

local function strip_prefix(path)
  return (unquote(path):gsub("^[ab]/", "", 1))
end

local function header_paths(rest)
  local a, b = rest:match('^(".-[^\\]") (.+)$')
  if not a then
    a, b = rest:match('^(.-) (".+")$')
  end
  if a then
    return strip_prefix(a), strip_prefix(b)
  end
  -- Both names are equal unless the file was renamed, and then the
  -- "rename from/to" lines give them. That also settles paths with " b/".
  local half = (#rest - 1) / 2
  if half == math.floor(half) and rest:sub(3, half) == rest:sub(half + 4) then
    local p = rest:sub(3, half)
    return p, p
  end
  a, b = rest:match("^a/(.*) b/(.*)$")
  return a or rest, b or rest
end

function M.parse(text)
  local files, file, hunk = {}, nil, nil
  local old, new, old_left, new_left = 0, 0, 0, 0

  for raw in vim.gsplit(text, "\n", { plain = true }) do
    if hunk and (old_left > 0 or new_left > 0) then
      local mark, line = raw:sub(1, 1), raw:sub(2)
      local l
      if mark == "+" then
        l = { kind = "add", new = new, text = line }
        new, new_left = new + 1, new_left - 1
        file.additions = file.additions + 1
      elseif mark == "-" then
        l = { kind = "del", old = old, text = line }
        old, old_left = old + 1, old_left - 1
        file.deletions = file.deletions + 1
      elseif mark ~= "\\" then
        l = { kind = "context", old = old, new = new, text = line }
        old, old_left = old + 1, old_left - 1
        new, new_left = new + 1, new_left - 1
      end
      if l then
        l.hunk = #file.hunks
        hunk.lines[#hunk.lines + 1] = l
      end
    elseif raw:sub(1, 11) == "diff --git " then
      local a, b = header_paths(raw:sub(12))
      file = { old_path = a, path = b, status = "modified", additions = 0, deletions = 0, hunks = {} }
      files[#files + 1], hunk = file, nil
    elseif file then
      local os, oc, ns, nc = raw:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
      if os then
        hunk = {
          header = raw,
          old_start = tonumber(os),
          old_count = tonumber(oc) or 1,
          new_start = tonumber(ns),
          new_count = tonumber(nc) or 1,
          lines = {},
        }
        file.hunks[#file.hunks + 1] = hunk
        old, new, old_left, new_left = hunk.old_start, hunk.new_start, hunk.old_count, hunk.new_count
      elseif not hunk then
        if vim.startswith(raw, "new file mode") then
          file.status = "added"
        elseif vim.startswith(raw, "deleted file mode") then
          file.status = "deleted"
        elseif vim.startswith(raw, "rename from ") then
          file.status, file.old_path = "renamed", unquote(raw:sub(13))
        elseif vim.startswith(raw, "rename to ") then
          file.path = unquote(raw:sub(11))
        elseif vim.startswith(raw, "Binary files") or vim.startswith(raw, "GIT binary patch") then
          file.binary = true
        elseif vim.startswith(raw, "--- ") and raw ~= "--- /dev/null" then
          file.old_path = strip_prefix(raw:sub(5))
        elseif vim.startswith(raw, "+++ ") and raw ~= "+++ /dev/null" then
          file.path = strip_prefix(raw:sub(5))
        end
      end
    end
  end
  return files
end

-- Builds files from entries of GET /repos/{repo}/pulls/{n}/files.
function M.from_api(entries)
  local status = { added = "added", copied = "added", removed = "deleted", renamed = "renamed" }
  return vim.tbl_map(function(e)
    local f = {
      path = e.filename,
      old_path = e.previous_filename or e.filename,
      status = status[e.status] or "modified",
      additions = e.additions,
      deletions = e.deletions,
      hunks = {},
    }
    if e.patch and e.patch ~= "" then
      f.hunks = M.parse("diff --git a/x b/x\n" .. e.patch)[1].hunks
    elseif (e.changes or 0) > 0 then
      f.omitted = true
    elseif f.status ~= "renamed" then
      f.binary = true
    end
    return f
  end, entries)
end

function M.split_lines(text)
  local lines = vim.split((text:gsub("\r\n", "\n")), "\n", { plain = true })
  if lines[#lines] == "" then
    lines[#lines] = nil
  end
  return lines
end

-- Every line of the file, with the hunks in place.
function M.expand(file, content)
  local text = M.split_lines(content)
  local out, new, offset, hi = {}, 1, 0, 1 -- old = new + offset
  while hi <= #file.hunks or new <= #text do
    local h = file.hunks[hi]
    -- An empty range names the line before the position.
    local pos = h and h.new_start + (h.new_count == 0 and 1 or 0)
    if h and (new >= pos or new > #text) then
      vim.list_extend(out, h.lines)
      local old_end = h.old_start + (h.old_count == 0 and 1 or h.old_count)
      local new_end = h.new_start + (h.new_count == 0 and 1 or h.new_count)
      new = math.max(new, new_end)
      offset = old_end - new_end
      hi = hi + 1
    else
      out[#out + 1] = { kind = "context", old = new + offset, new = new, text = text[new] }
      new = new + 1
    end
  end
  return out
end

-- Pairs removals with additions by position, for side by side.
local function pair(lines, rows)
  local i = 1
  while i <= #lines do
    if lines[i].kind == "context" then
      rows[#rows + 1] = { kind = "line", left = lines[i], right = lines[i] }
      i = i + 1
    else
      local dels, adds = {}, {}
      while lines[i] and lines[i].kind ~= "context" do
        local side = lines[i].kind == "del" and dels or adds
        side[#side + 1] = lines[i]
        i = i + 1
      end
      for k = 1, math.max(#dels, #adds) do
        rows[#rows + 1] = { kind = "line", left = dels[k], right = adds[k] }
      end
    end
  end
end

local vdiff = vim.text and vim.text.diff or vim.diff

local function tokens(s)
  local out, pos, i = {}, {}, 1
  while i <= #s do
    local _, e = s:find("^[%w_\128-\255]+", i)
    if not e then
      _, e = s:find("^%s+", i)
    end
    e = e or i
    out[#out + 1], pos[#pos + 1] = s:sub(i, e), i - 1
    i = e + 1
  end
  pos[#pos + 1] = #s
  return out, pos
end

-- Byte ranges that differ between two lines, or nil when they have too little
-- in common for word highlights to help.
function M.words(old, new)
  if old == "" or new == "" or #old > 500 or #new > 500 or old == new then
    return nil
  end
  local a, pa = tokens(old)
  local b, pb = tokens(new)
  local ok, idx = pcall(vdiff, table.concat(a, "\n") .. "\n", table.concat(b, "\n") .. "\n", { result_type = "indices" })
  if not ok then
    return nil
  end
  local ra, rb, changed = {}, {}, 0
  for _, h in ipairs(idx) do
    if h[2] > 0 then
      local s, e = pa[h[1]], pa[h[1] + h[2]]
      ra[#ra + 1] = { s, e }
      changed = changed + e - s
    end
    if h[4] > 0 then
      local s, e = pb[h[3]], pb[h[3] + h[4]]
      rb[#rb + 1] = { s, e }
      changed = changed + e - s
    end
  end
  if changed > 0.7 * (#old + #new) then
    return nil
  end
  return ra, rb
end

-- Sets `words` on the lines of a hunk that replace one another.
local function mark_words(hunk)
  if hunk.marked then
    return
  end
  hunk.marked = true
  local rows = {}
  pair(hunk.lines, rows)
  for _, r in ipairs(rows) do
    local l, n = r.left, r.right
    if l and n and l ~= n then
      l.words, n.words = M.words((l.text:gsub("\r$", "")), (n.text:gsub("\r$", "")))
    end
  end
end

-- One row per buffer line. Row 1 stands for the file as a whole: it carries
-- file comments and threads that no longer map to a line.
--   { kind = "file", text, name } (name: how many bytes of the text it takes) or
--   { kind = "hunk", text, hunk } / { kind = "gap"|"info", text } or
--   { kind = "line", line } inline / { kind = "line", left, right } split
function M.rows(file, opts)
  local name = file.path
  if file.status == "renamed" then
    name = file.old_path .. " → " .. file.path
  end
  name = name:gsub("%c", "?")
  local label = ({ added = " (new)", deleted = " (deleted)" })[file.status] or ""
  local rows = { { kind = "file", text = name .. label, name = #name } }
  for _, h in ipairs(file.hunks) do
    mark_words(h)
  end
  local function add(lines)
    if opts.split then
      pair(lines, rows)
    else
      for _, l in ipairs(lines) do
        rows[#rows + 1] = { kind = "line", line = l }
      end
    end
  end

  if #file.hunks == 0 then
    local why = file.binary and "Binary file"
      or file.omitted and "GitHub left out this diff because it is too large"
      or "No changes to the content"
    rows[#rows + 1] = { kind = "info", text = why }
  elseif opts.content and file.status ~= "added" and file.status ~= "deleted" then
    add(M.expand(file, opts.content))
  else
    local consumed = 0
    for i, h in ipairs(file.hunks) do
      local first = h.old_count == 0 and h.old_start + 1 or h.old_start
      local gap = first - 1 - consumed
      if gap > 0 then
        rows[#rows + 1] = { kind = "gap", text = ("▸ %d unchanged line%s"):format(gap, gap == 1 and "" or "s") }
      end
      rows[#rows + 1] = { kind = "hunk", text = h.header, hunk = i }
      add(h.lines)
      consumed = first - 1 + h.old_count
    end
  end
  return rows
end

-- The diff line of a row as seen from one window: "left", "right" or nil (inline).
function M.row_line(row, side)
  if row and row.kind == "line" then
    if side then
      return row[side]
    end
    return row.line
  end
end

-- GitHub's side and line number for a diff line.
function M.anchor(line, side)
  if side == "left" or (not side and line.kind == "del") then
    return "LEFT", line.old
  end
  return "RIGHT", line.new
end

function M.is_change(row)
  if row.kind ~= "line" then
    return false
  end
  return (row.line or row.left or row.right).kind ~= "context"
end

-- Index of the row showing a line number of GitHub's LEFT or RIGHT side.
function M.find_row(rows, side, num)
  for i, row in ipairs(rows) do
    if row.kind == "line" then
      if side == "LEFT" then
        local l = row.line or row.left
        if l and l.old == num then
          return i
        end
      else
        local l = row.line or row.right
        if l and l.new == num then
          return i
        end
      end
    end
  end
end

-- Where a comment on rows first..last goes, or nil and the reason it can't.
function M.comment_target(rows, first, last, side)
  local a, b
  for i = first, last do
    local l = M.row_line(rows[i], side)
    if l then
      a, b = a or l, l
    end
  end
  if not a then
    if first == last and rows[first].kind == "file" then
      return { file = true }
    end
    return nil, "No code on this line to comment on"
  end
  if not a.hunk or not b.hunk then
    return nil, "GitHub only takes comments on lines that are part of the diff"
  end
  if a.hunk ~= b.hunk then
    return nil, "A comment cannot span more than one hunk"
  end
  local t = {}
  t.side, t.line = M.anchor(b, side)
  if a ~= b then
    t.start_side, t.start_line = M.anchor(a, side)
  end
  return t
end

return M
