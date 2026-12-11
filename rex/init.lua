-- tmux / Herdr / Ghostty / iTerm2 から移行した Rex の設定

---------------------------------------------------------------------------
-- tmux (~/.config/tmux/tmux.conf) — prefix ctrl+t
---------------------------------------------------------------------------
rex.bind("ctrl+t>ctrl+t", "pane.send_key", { key = "ctrl+t" })                -- :17 send-prefix
rex.bind("ctrl+t>ctrl+c", "client.tab.new")                                    -- :21 new-window
rex.bind("ctrl+t>ctrl+n", "client.tab.next")                                   -- :30 next-window
rex.bind("ctrl+t>ctrl+p", "client.tab.previous")                               -- :31 previous-window
rex.bind("ctrl+t>-", "pane.split", { direction = "down" })                     -- :54 split-window
rex.bind("ctrl+t>\\", "pane.split", { direction = "right" })                   -- :55 split-window -h
rex.bind("ctrl+t>ctrl+h", "pane.focus", { direction = "left" })                -- :62 select-pane -L
rex.bind("ctrl+t>ctrl+j", "pane.focus", { direction = "down" })                -- :63 select-pane -D
rex.bind("ctrl+t>ctrl+k", "pane.focus", { direction = "up" })                  -- :64 select-pane -U
rex.bind("ctrl+t>ctrl+l", "pane.focus", { direction = "right" })               -- :65 select-pane -R
rex.bind("ctrl+t>shift+h", "pane.resize", { amount = 5, direction = "left" })  -- :72 resize-pane -L 5
rex.bind("ctrl+t>shift+j", "pane.resize", { amount = 5, direction = "down" })  -- :73 resize-pane -D 5
rex.bind("ctrl+t>shift+k", "pane.resize", { amount = 5, direction = "up" })    -- :74 resize-pane -U 5
rex.bind("ctrl+t>shift+l", "pane.resize", { amount = 5, direction = "right" }) -- :75 resize-pane -R 5
rex.bind("ctrl+t>shift+'", "session.switch")                                   -- :84 choose-window
rex.bind("ctrl+t>r", "client.config.reload")                                   -- :121 source-file
rex.bind("ctrl+t>[", "pane.copy_mode.enter")                                   -- tmux デフォルトの copy-mode

-- tmux の bind -r（リピート）の代わり: ctrl+t → ctrl+r で repeat モードに入り、enter / escape で抜ける
rex.mode("repeat", { exclusive = true })
rex.bind("ctrl+t>ctrl+r", "client.mode.enter", { name = "repeat" })
rex.bind("repeat/enter", "client.mode.exit")
rex.bind("repeat/escape", "client.mode.exit")
rex.bind("repeat/shift+h", "pane.resize", { amount = 5, direction = "left" })  -- :72
rex.bind("repeat/shift+j", "pane.resize", { amount = 5, direction = "down" })  -- :73
rex.bind("repeat/shift+k", "pane.resize", { amount = 5, direction = "up" })    -- :74
rex.bind("repeat/shift+l", "pane.resize", { amount = 5, direction = "right" }) -- :75

---------------------------------------------------------------------------
-- Ghostty (~/.config/ghostty/config)
---------------------------------------------------------------------------
-- :8 keybind = shift+enter=text:\n（改行 LF = ctrl+j を送る。iTerm2 の同じキーより優先）
rex.bind("shift+enter", "pane.send_key", { key = "ctrl+j" })

---------------------------------------------------------------------------
-- 個別設定
---------------------------------------------------------------------------
-- cmd+k: Claude Code の voice モード用に alt+k を送る（Ghostty では Karabiner で同じ変換をしていた）
-- Rex デフォルトのセッションピッカーは shift+cmd+k に移す
rex.bind("cmd+k", "pane.send_key", { key = "alt+k" })
rex.bind("shift+cmd+k", "session.switch")

---------------------------------------------------------------------------
-- Worktree の片付け（gwta で作った worktree 用）
---------------------------------------------------------------------------
-- フォーカス中のペインがいる worktree を削除して、このセッションを閉じる。
-- 削除そのものは bin/gwt-remove（gwtr と共通）が行い、未コミットの変更があれば止まる。
local gwt_remove = os.getenv("HOME") .. "/.bin/gwt-remove"

local function pane_cwd(block_id)
  local proc, err = rex.block.call("com.superlogical.terminal", "process", { block_id = block_id })
  if proc == nil then return nil, err end
  if proc.foreground and proc.foreground.cwd then return proc.foreground.cwd end
  for _, p in ipairs(proc.ancestors or {}) do
    if p.cwd then return p.cwd end
  end
  return nil, "the pane has no working directory"
end

rex.action{
  name        = "worktree_remove",
  title       = "Worktree: Remove and Close Session",
  description = "Remove the git worktree of the focused pane, then close this session",
  keywords    = "gwtr git worktree remove delete",
  run         = function(ctx, args)
    local cwd, err = pane_cwd(ctx.block_id)
    if cwd == nil then error("Can't tell the pane's directory: " .. tostring(err), 0) end

    -- 対象の確認（main worktree や git 管理外なら gwt-remove がエラーを返す）
    local plan = rex.exec({ gwt_remove, "--dry-run", "--keep-session", cwd }, { timeout = 30 })
    if not plan.ok then error((plan.stderr ~= "" and plan.stderr or plan.stdout):gsub("%s+$", ""), 0) end
    local info = {}
    for k, v in plan.stdout:gmatch("([%w_]+)=([^\n]*)") do info[k] = v end
    local name = info.worktree:match("([^/]+)$")
    local branch = info.branch
    local dirty = info.dirty == "yes"

    -- worktree 名やブランチ名は長いので 1 段目は短い固定の言葉にし、名前は subtitle に回す
    local items = {}
    local warn = dirty and "discards changes" or nil
    table.insert(items, { id = "remove", icon = "folder",
      title = "Remove worktree", subtitle = name, detail = warn })
    if branch ~= "(detached)" then
      table.insert(items, { id = "remove_branch", icon = "branch",
        title = "Remove worktree + branch", subtitle = branch, detail = warn })
    end
    table.insert(items, { id = "cancel", title = "Cancel" })

    local choice = rex.ui.pick{
      title = dirty and "Uncommitted changes! Remove worktree and close session?"
                    or "Remove worktree and close session?",
      items = items,
    }
    if choice == nil or choice == "cancel" then return end

    -- アクションには約 30 秒の時間制限があり、大きな worktree の削除は間に合わない。
    -- そのため削除はこのセッションの新しいタブで実行し、進み具合をそこに出す。
    -- 成功すると gwt-remove が最後にこのセッションを閉じる。失敗したらタブがエラーを表示したまま残る。
    local argv = { gwt_remove, "--keep-session", "--close-session", ctx.session_id }
    if dirty then table.insert(argv, "--force") end
    if choice == "remove_branch" then table.insert(argv, "--delete-branch") end
    table.insert(argv, info.worktree)
    local _, werr = rex.session.new_window{
      window_label = "Removing worktree",
      layout = rex.layout.block{
        flavor  = "com.superlogical.terminal.shell",
        options = { command = argv, cwd = info.main, exit = { on_completion = false } },
      },
    }
    if werr ~= nil then error("Couldn't open a tab to remove the worktree: " .. tostring(werr), 0) end
  end,
}

-- PR のレビューを始める: リポジトリ → PR → プロンプト（デフォルトのまま / nvim で書く）の順に選び、新しいセッションで gwtc --pr を実行する。
-- その PR のセッションがもうあればそこへ移動し、worktree だけ残っていればそこでシェルを開く。
local cmd_env = { PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" }

local function git_main_repo(dir)
  local r = rex.exec({ "git", "-C", dir, "rev-parse", "--path-format=absolute", "--git-common-dir" },
    { env = cmd_env, timeout = 10 })
  if not r.ok then return nil end
  return (r.stdout:gsub("%s+$", ""):gsub("/%.git$", ""))
end

-- branch 名 → worktree のパス
local function worktrees_by_branch(main)
  local r = rex.exec({ "git", "-C", main, "worktree", "list", "--porcelain" }, { env = cmd_env, timeout = 10 })
  local map, path = {}, nil
  if not r.ok then return map end
  for line in r.stdout:gmatch("[^\n]+") do
    local p = line:match("^worktree (.+)$")
    if p then path = p end
    local b = line:match("^branch refs/heads/(.+)$")
    if b and path then map[b] = path end
  end
  return map
end

-- シェルに打ち込むための $'...' クォート（改行を含む文字列も 1 行で打ち込める）
local function shell_quote(s)
  local escaped = s:gsub("\\", "\\\\"):gsub("'", "\\'"):gsub("\r", ""):gsub("\n", "\\n"):gsub("\t", "\\t")
  return "$'" .. escaped .. "'"
end

local function lines(s)
  local t = {}
  for line in s:gmatch("[^\n]+") do table.insert(t, line) end
  return t
end

-- 1. リポジトリを選ぶ（フォーカス中のペインのリポジトリを先頭に）
local function pick_repo(ctx)
  local current
  local cwd = pane_cwd(ctx.block_id)
  if cwd then current = git_main_repo(cwd) end
  local r = rex.exec({ "ghq", "list", "-p" }, { env = cmd_env, timeout = 15 })
  if not r.ok then error("ghq list failed: " .. (r.stderr:gsub("%s+$", "")), 0) end
  local root = rex.exec({ "ghq", "root" }, { env = cmd_env, timeout = 5 }).stdout:gsub("%s+$", "")
  local items = {}
  if current then
    table.insert(items, { id = current, icon = "folder", title = current:sub(#root + 2):gsub("^[^/]+/", ""),
      detail = "current" })
  end
  for _, p in ipairs(lines(r.stdout)) do
    if p ~= current then
      table.insert(items, { id = p, icon = "folder", title = (p:sub(#root + 2):gsub("^[^/]+/", "")) })
    end
  end
  return rex.ui.pick{ title = "Repo", placeholder = "Repository to review a pull request in",
    items = items }
end

-- 2. PR を選ぶ
local function pick_pr(main, repo)
  local r = rex.exec({ "gh", "pr", "list", "--limit", "100",
    "--json", "number,title,url,headRefName,author,isDraft,isCrossRepository" },
    { cwd = main, env = cmd_env, timeout = 25 })
  if not r.ok then error("gh pr list failed: " .. (r.stderr:gsub("%s+$", "")), 0) end
  local prs = rex.json.decode(r.stdout)
  if #prs == 0 then error("No open pull requests in " .. repo, 0) end

  -- gwta のセッション名 <repo>/pr-<番号>-<branch> から、既に開いているセッションを探す
  local sessions = {}
  local list = rex.call("session.list") or {}
  for _, s in ipairs(list.sessions or {}) do
    local n = (s.label or ""):match("^" .. repo:gsub("%p", "%%%0") .. "/pr%-(%d+)%-")
    if n then sessions[n] = s.session_id end
  end
  local worktrees = worktrees_by_branch(main)

  local items, by_id = {}, {}
  for _, pr in ipairs(prs) do
    local id = tostring(pr.number)
    local detail
    if sessions[id] then detail = "open"
    elseif worktrees[pr.headRefName] then detail = "worktree"
    elseif pr.isCrossRepository then detail = "fork"
    elseif pr.isDraft then detail = "draft" end
    table.insert(items, { id = id, icon = "branch", title = "#" .. id .. " " .. pr.title,
      subtitle = pr.headRefName .. " · @" .. ((pr.author or {}).login or "?"), detail = detail })
    by_id[id] = pr
  end
  local choice = rex.ui.pick{ title = "PR", placeholder = repo .. ": number, title, branch, author",
    items = items }
  if choice == nil then return nil end
  return by_id[choice], sessions[choice], worktrees[by_id[choice].headRefName]
end

-- リポジトリごとのデフォルトプロンプト: main repo 直下の .worktree-review-prompt（なければ "{url}"）
-- {url} {number} {branch} {title} を PR の値に置き換える
local function review_prompt(main, pr)
  local template = "{url}"
  local f = io.open(main .. "/.worktree-review-prompt", "r")
  if f then
    template = f:read("*a"):gsub("%s+$", "")
    f:close()
  end
  local vars = { url = pr.url, number = tostring(pr.number), branch = pr.headRefName, title = pr.title }
  return (template:gsub("{(%w+)}", function(k) return vars[k] end))
end

-- 3. デフォルトのプロンプトで始めるか、nvim で書くか
local function pick_prompt_mode(prompt, number)
  return rex.ui.pick{ title = "Prompt", placeholder = "#" .. number .. ": start with the default prompt?",
    items = {
      { id = "default", title = "Use default", subtitle = (prompt:gsub("%s*\n%s*", " ")) },
      { id = "edit", title = "Edit in nvim",
        subtitle = "the worktree is created while you write" },
    } }
end

rex.action{
  name        = "pr_review",
  title       = "Worktree: Review PR",
  description = "Pick a repository and a pull request, then start gwtc --pr in a new session (default prompt or nvim)",
  keywords    = "gwtc gwta pull request review worktree claude",
  run         = function(ctx, args)
    local main = pick_repo(ctx)
    if main == nil then return end
    local repo = main:match("([^/]+)$")

    local pr, session, wt = pick_pr(main, repo)
    if pr == nil then return end
    local number = tostring(pr.number)

    -- 既に開いているセッションへ移動
    if session then
      rex.client.queue("session.select", { session_id = session })
      return
    end
    if pr.isCrossRepository then error("PR #" .. number .. " is from a fork, which gwta doesn't support", 0) end

    local options, label
    if wt then
      -- worktree だけ残っていればそこでシェルを開く
      label = repo .. "/" .. wt:match("([^/]+)$")
      options = { cwd = wt }
    else
      local prompt = review_prompt(main, pr)
      local mode = pick_prompt_mode(prompt, number)
      if mode == nil then return end
      -- edit: gwtc がすぐにエディタ（skill を補完できる）を開き、その裏で worktree を作る
      local cmd = "gwtc -y --pr " .. number .. (mode == "edit" and " --edit" or "")
        .. " --prompt " .. shell_quote(prompt)
      -- 名前は gwta が <repo>/pr-<番号>-<branch> に付け直す
      label = repo .. "/pr-" .. number
      options = { cwd = main, initial_input = cmd .. "\r" }
    end
    local s, cerr = rex.call("session.create", {
      label = label,
      initial_windows = { { layout = rex.layout.block{
        flavor = "com.superlogical.terminal.shell", options = options } } },
    })
    if s == nil then error("Couldn't create a session: " .. tostring(cerr), 0) end
    rex.client.queue("session.select", { session_id = s.session_id })
  end,
}
