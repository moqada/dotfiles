-- blink.cmp の補完ソース: gwtc のプロンプト（gwtc-prompt.md）で `/` に続けて Claude Code の skill / コマンドを補完する
-- 候補は ~/.bin/claude-skills（リポジトリ・ユーザー・有効な plugin の skill とコマンド）から取る。
-- Claude Code 組み込みのコマンド（/review など）はファイルがないので出ない。

--- @module 'blink.cmp'
--- @class blink.cmp.Source
local source = {}

local cmd = vim.fn.expand("~/.bin/claude-skills")

function source.new()
  return setmetatable({ cache = {}, loading = {} }, { __index = source })
end

function source:enabled()
  return vim.fn.expand("%:t") == "gwtc-prompt.md"
end

function source:get_trigger_characters()
  return { "/" }
end

-- `/` から始まる、行頭または空白の直後の単語をカーソル位置まで探す。0-indexed の `/` の位置を返す
local function slash_start(line, col)
  local before = line:sub(1, col)
  local s = before:find("/[%w%-_:]*$")
  if s == nil then return nil end
  if s > 1 and not before:sub(s - 1, s - 1):match("%s") then return nil end
  return s - 1
end

local function to_items(entries, ctx, start)
  local kind = require("blink.cmp.types").CompletionItemKind.Function
  local row = ctx.cursor[1] - 1
  local items = {}
  for _, e in ipairs(entries) do
    table.insert(items, {
      label = e.name,
      filterText = e.name,
      kind = kind,
      labelDetails = { description = e.source },
      documentation = e.desc ~= "" and { kind = "markdown", value = e.desc } or nil,
      textEdit = {
        newText = e.name .. " ",
        range = {
          start = { line = row, character = start },
          ["end"] = { line = row, character = ctx.cursor[2] },
        },
      },
    })
  end
  return items
end

local function parse(out)
  local entries = {}
  for line in out:gmatch("[^\n]+") do
    local name, src, desc = line:match("^([^\t]+)\t([^\t]*)\t(.*)$")
    if name then table.insert(entries, { name = name, source = src, desc = desc }) end
  end
  return entries
end

function source:get_completions(ctx, callback)
  local start = slash_start(ctx.line, ctx.cursor[2])
  local empty = { items = {}, is_incomplete_backward = false, is_incomplete_forward = false }
  if start == nil or vim.fn.executable(cmd) == 0 then
    callback(empty)
    return
  end

  -- gwtc は worktree を cwd にしてエディタを開くので、その worktree の skill を出す
  local cwd = vim.fn.getcwd()
  local respond = function(entries)
    callback({ items = to_items(entries, ctx, start), is_incomplete_backward = false, is_incomplete_forward = false })
  end
  if self.cache[cwd] then
    respond(self.cache[cwd])
    return
  end

  local cancelled = false
  local job = vim.system({ cmd, cwd }, { text = true }, function(res)
    vim.schedule(function()
      if cancelled then return end
      local entries = {}
      if res.code == 0 then
        entries = parse(res.stdout or "")
        self.cache[cwd] = entries
      end
      respond(entries)
    end)
  end)
  return function()
    cancelled = true
    pcall(function() job:kill(15) end)
  end
end

return source
