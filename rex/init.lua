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
