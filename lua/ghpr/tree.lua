-- The file tree as data: nested directories, with single-child chains joined.
local M = {}

-- Node: { name, path, dir = true, children } or { name, path, index }
function M.build(files)
  local root = { dir = true, path = "", name = "", children = {}, by = {} }
  for i, f in ipairs(files) do
    local node, prefix = root, ""
    local parts = vim.split(f.path, "/", { plain = true })
    for p = 1, #parts - 1 do
      prefix = prefix == "" and parts[p] or prefix .. "/" .. parts[p]
      local child = node.by[parts[p]]
      if not child then
        child = { dir = true, path = prefix, name = parts[p], children = {}, by = {} }
        node.by[parts[p]] = child
        table.insert(node.children, child)
      end
      node = child
    end
    table.insert(node.children, { name = parts[#parts], path = f.path, index = i })
  end

  local function finish(node)
    for i, c in ipairs(node.children) do
      if c.dir then
        while #c.children == 1 and c.children[1].dir do
          local only = c.children[1]
          only.name = c.name .. "/" .. only.name
          c = only
        end
        node.children[i] = c
        finish(c)
      end
    end
    table.sort(node.children, function(a, b)
      if (a.dir or false) ~= (b.dir or false) then
        return a.dir or false
      end
      return a.name < b.name
    end)
  end
  finish(root)
  return root
end

-- Visible nodes in order, each as { node, depth }.
function M.flatten(root, collapsed)
  local out = {}
  local function walk(node, depth)
    for _, c in ipairs(node.children) do
      out[#out + 1] = { node = c, depth = depth }
      if c.dir and not collapsed[c.path] then
        walk(c, depth + 1)
      end
    end
  end
  walk(root, 0)
  return out
end

function M.each_dir(node, fn)
  for _, c in ipairs(node.children) do
    if c.dir then
      fn(c)
      M.each_dir(c, fn)
    end
  end
end

-- Indexes of every file beneath a node (or the file itself).
function M.files_in(node, out)
  out = out or {}
  if node.index then
    out[#out + 1] = node.index
  else
    for _, c in ipairs(node.children) do
      M.files_in(c, out)
    end
  end
  return out
end

return M
