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
