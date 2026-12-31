-- Highlights diff rows from the complete old and new versions of the file, so
-- the parser sees real code rather than fragments with both sides mixed.
local M = {}

local MAX_BYTES = 512 * 1024

function M.filetype(path, content)
  return vim.filetype.match({ filename = path, contents = content and vim.split(content, "\n", { plain = true }) or nil })
end

function M.lang(ft)
  local lang = ft and vim.treesitter.language.get_lang(ft)
  if lang and pcall(vim.treesitter.language.add, lang) and vim.treesitter.query.get(lang, "highlights") then
    return lang
  end
end

-- line_map: source line number (1-based) -> 0-based buffer line
function M.apply(buf, ns, content, lang, line_map)
  if #content > MAX_BYTES or next(line_map) == nil then
    return
  end
  local first, last = math.huge, 0
  for n in pairs(line_map) do
    first, last = math.min(first, n), math.max(last, n)
  end
  local ok, parser = pcall(vim.treesitter.get_string_parser, content, lang)
  if not ok then
    return
  end
  -- Injected languages first; if one of their queries is broken, go without.
  if not pcall(parser.parse, parser, { first - 1, last }) then
    parser = vim.treesitter.get_string_parser(content, lang)
    if not pcall(parser.parse, parser) then
      return
    end
  end
  local source = vim.split(content, "\n", { plain = true })

  parser:for_each_tree(function(tree, ltree)
    local name = ltree:lang()
    local query = vim.treesitter.query.get(name, "highlights")
    if not query then
      return
    end
    pcall(function()
      for id, node, meta in query:iter_captures(tree:root(), content, first - 1, last) do
        local capture = query.captures[id]
        if capture:sub(1, 1) ~= "_" and capture ~= "spell" and capture ~= "nospell" and capture ~= "conceal" then
          local range = vim.treesitter.get_range(node, content, meta[id])
          local sr, sc, er, ec = range[1], range[2], range[4], range[5]
          for r = math.max(sr, first - 1), math.min(er, last - 1) do
            local target = line_map[r + 1]
            local len = #(source[r + 1] or "")
            local from = r == sr and sc or 0
            local to = r == er and math.min(ec, len) or len
            if target and to > from then
              vim.api.nvim_buf_set_extmark(buf, ns, target, from, {
                end_col = to,
                hl_group = "@" .. capture .. "." .. name,
                priority = tonumber(meta.priority or (meta[id] and meta[id].priority)) or 100,
                strict = false,
              })
            end
          end
        end
      end
    end)
  end)
end

return M
