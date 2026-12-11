-- 自分個人を名指ししたレビュー依頼を監視して、Claude Code のレビューを始める。
--
--   rex do ~/src/github.com/moqada/dotfiles/rex/pr-watch.lua
--   rex do ~/src/github.com/moqada/dotfiles/rex/pr-watch.lua dry_run=true once=true
--
-- 引数（KEY=VALUE）
--   interval=120     ポーリング間隔（秒）
--   dry_run=true     何をするかをログに出すだけで、セッション作成や送信をしない
--   once=true        1 回だけ調べて終わる（動作確認用）
--   backfill=true    初回起動時、いま依頼されている PR も対象にする（既定は処理済みとして記録するだけ）
--   max_starts=2     1 回のポーリングで新しく始めるレビューの上限
--   include_bots=true  bot が作った PR も対象にする
--   notify=false     macOS の通知を出さない
--   scope=PATH       対象範囲のファイル（既定 ~/.config/rex-pr-watch/scope）
--
-- 対象範囲（マシンごとに置く。dotfiles には入れない）
--   ~/.config/rex-pr-watch/scope に 1 行 1 つ書く。# から行末はコメント。
--     owner/*        その user / organization のリポジトリすべて
--     owner/repo     そのリポジトリだけ
--   検索条件に user: / repo: として加え、取れた PR も手元でもう一度照合する。
--   ファイルが無いか空なら起動しない（仕事用とプライベート用を取り違えないため）。
--
-- 判定
--   検索条件 user-review-requested:@me は、チーム経由ではなく自分個人への依頼だけを拾う。
--   PR の timeline にある自分宛ての review_requested の時刻を「依頼時刻」とし、
--   state ファイルの処理済み時刻より新しいものだけを扱う。
--   自分の提出済みレビューがあれば再依頼、なければ初回として扱う。
--
-- 動作
--   初回（セッションも worktree も無い）: 新しいセッションで gwtc -y --pr N --prompt <.worktree-review-prompt>
--   再依頼（<repo>/pr-N- のセッションがある）:
--     Claude Code が入力待ち（program_status が done）なら再レビューのプロンプトを貼り付けて送る
--     作業中・権限確認中なら何もせず、次のポーリングでやり直す
--     Claude Code が終了してシェルに戻っていれば claude -c <プロンプト> で会話を引き継いで再開する
--   再依頼（セッションは無いが worktree はある）: そこで新しいセッションを作り claude -c <プロンプト>
--
-- 再レビューのプロンプトは main repo 直下の .worktree-rereview-prompt で差し替えられる。
-- 使える置換: {url} {number} {branch} {title} {head} {last_reviewed} {requested_at}

local args = rex.args or {}
local function flag(v, default)
  if v == nil then return default end
  return v == true or v == 1 or v == "true" or v == "1"
end

local INTERVAL     = tonumber(args.interval) or 120
local DRY_RUN      = flag(args.dry_run, false)
local ONCE         = flag(args.once, false)
local BACKFILL     = flag(args.backfill, false)
local MAX_STARTS   = tonumber(args.max_starts) or 2
local INCLUDE_BOTS = flag(args.include_bots, false)
local NOTIFY       = flag(args.notify, true)

local HOME       = os.getenv("HOME")
local SCOPE_FILE = args.scope or ((os.getenv("XDG_CONFIG_HOME") or (HOME .. "/.config")) .. "/rex-pr-watch/scope")
local STATE_DIR  = HOME .. "/.local/state/rex-pr-watch"
local STATE_FILE = STATE_DIR .. "/state.json"
local env = { PATH = "/opt/homebrew/bin:/usr/local/bin:" .. (os.getenv("PATH") or "/usr/bin:/bin") }

local SHELL_FLAVOR = "com.superlogical.terminal.shell"
local TERMINAL     = "com.superlogical.terminal"

local DEFAULT_REREVIEW_PROMPT = [[
{url} の再レビュー依頼が来ました（{requested_at}）。

1. worktree を PR の最新 head（{head}）に更新してください。未コミットの変更や未 push のコミットがある場合、force push されていてローカルを捨てる必要がある場合は、更新せずに止まって報告してください。
2. 前回レビューしたコミット {last_reviewed} から {head} までの差分を読んでください。{last_reviewed} が辿れなければ PR 全体の差分を読んでください。
3. PR のレビューコメントとその返信を読み、前回の自分の指摘が解消されたかを判定してください。
4. 新しく入った変更をレビューしてください。

結果はこのセッションに出すだけにして、PR へのコメント投稿は私の確認を待ってください。]]

---------------------------------------------------------------------------
-- 小道具
---------------------------------------------------------------------------
local function log(fmt, ...)
  rex.log(os.date("%H:%M:%S ") .. string.format(fmt, ...))
end

local function run(argv, opts)
  opts = opts or {}
  opts.env = opts.env or env
  opts.timeout = opts.timeout or 30
  return rex.exec(argv, opts)
end

local function trim(s) return ((s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

-- 失敗したコマンドの理由。タイムアウトや出力の無い異常終了でも空にしない
local function failure(r)
  if r.timed_out then return "タイムアウト" end
  local msg = trim(r.stderr ~= "" and r.stderr or r.stdout)
  if msg ~= "" then return msg end
  return "終了コード " .. tostring(r.code) .. (r.signal and (" (" .. r.signal .. ")") or "")
end

local function lines(s)
  local t = {}
  for line in (s or ""):gmatch("[^\n]+") do table.insert(t, line) end
  return t
end

local function is_dir(path)
  return run({ "test", "-d", path }, { timeout = 5 }).ok
end

-- シェルに打ち込むための $'...' クォート（init.lua と同じ）
local function shell_quote(s)
  local escaped = s:gsub("\\", "\\\\"):gsub("'", "\\'"):gsub("\r", ""):gsub("\n", "\\n"):gsub("\t", "\\t")
  return "$'" .. escaped .. "'"
end

local function fill(template, vars)
  return (template:gsub("{([%w_]+)}", function(k) return vars[k] end))
end

local function read_file(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function notify(title, message)
  if not NOTIFY or DRY_RUN then return end
  local script = string.format("display notification %q with title %q", message, title)
  run({ "osascript", "-e", script }, { timeout = 5 })
end

---------------------------------------------------------------------------
-- 対象範囲
---------------------------------------------------------------------------
local SCOPE = { owners = {}, repos = {}, qualifiers = {} }

local function load_scope()
  local s = read_file(SCOPE_FILE)
  if s == nil then
    error("対象範囲のファイルがありません: " .. SCOPE_FILE .. "\n"
      .. "1 行に 1 つ、owner/* か owner/repo を書いてください（例: my-org/*）", 0)
  end
  for _, raw in ipairs(lines(s)) do
    local line = trim(raw:gsub("#.*$", ""))
    if line ~= "" then
      local owner = line:match("^([%w%-_.]+)/%*$")
      local repo = line:match("^([%w%-_.]+/[%w%-_.]+)$")
      if owner then
        SCOPE.owners[owner:lower()] = true
        table.insert(SCOPE.qualifiers, "user:" .. owner)
      elseif repo then
        SCOPE.repos[repo:lower()] = true
        table.insert(SCOPE.qualifiers, "repo:" .. repo)
      else
        error(SCOPE_FILE .. ": 読めない行です: " .. raw, 0)
      end
    end
  end
  if #SCOPE.qualifiers == 0 then error(SCOPE_FILE .. " に対象がありません", 0) end
end

local function in_scope(repo)
  local r = (repo or ""):lower()
  return SCOPE.repos[r] or SCOPE.owners[r:match("^([^/]+)/") or ""] or false
end

---------------------------------------------------------------------------
-- state: PR ごとの処理済み依頼時刻
---------------------------------------------------------------------------
local state

local function load_state()
  local s = read_file(STATE_FILE)
  if s == nil or trim(s) == "" then return nil end
  local ok, decoded = pcall(rex.json.decode, s)
  if not ok or type(decoded) ~= "table" then error("state file is broken: " .. STATE_FILE, 0) end
  decoded.prs = decoded.prs or {}
  return decoded
end

local function save_state()
  if DRY_RUN then return end
  run({ "mkdir", "-p", STATE_DIR }, { timeout = 5 })
  local tmp = STATE_FILE .. ".tmp"
  local f = assert(io.open(tmp, "w"))
  f:write(rex.json.encode(state))
  f:close()
  assert(os.rename(tmp, STATE_FILE))
end

local function mark(key, requested_at, result)
  state.prs[key] = { handled_at = requested_at, result = result, at = os.date("!%Y-%m-%dT%H:%M:%SZ") }
  save_state()
end

---------------------------------------------------------------------------
-- GitHub
---------------------------------------------------------------------------
local ME

local function gh_json(argv)
  local r = run(argv)
  if not r.ok then return nil, failure(r) end
  local ok, v = pcall(rex.json.decode, r.stdout)
  if not ok then return nil, "bad JSON from gh" end
  return v
end

local function search_requests()
  -- 複数の user: / repo: は OR として扱われる
  local q = "is:pr is:open user-review-requested:@me archived:false " .. table.concat(SCOPE.qualifiers, " ")
  local v, err = gh_json({ "gh", "api", "-X", "GET", "search/issues", "-f", "q=" .. q, "-f", "per_page=100" })
  if v == nil then return nil, err end
  local prs = {}
  for _, it in ipairs(v.items or {}) do
    local repo = (it.repository_url or ""):match("/repos/(.+)$")
    -- 検索条件の解釈が変わっても範囲外を扱わないよう、手元でも照合する
    if in_scope(repo) then table.insert(prs, {
      key = repo .. "#" .. it.number, repo = repo, number = it.number, title = it.title,
      url = it.html_url, author = (it.user or {}).login, bot = (it.user or {}).type == "Bot",
    }) end
  end
  return prs
end

-- 自分宛ての review_requested の最新時刻
local function latest_request(pr)
  local r = run({ "gh", "api", "--paginate", string.format("repos/%s/issues/%d/timeline?per_page=100", pr.repo, pr.number),
    "--jq", string.format('.[] | select(.event == "review_requested" and .requested_reviewer.login == "%s") | .created_at', ME) },
    { timeout = 60 })
  if not r.ok then return nil, failure(r) end
  local latest
  for _, t in ipairs(lines(r.stdout)) do
    if latest == nil or t > latest then latest = t end
  end
  return latest
end

-- 自分の提出済みレビューのうち最新のコミット
local function last_review_commit(pr)
  local r = run({ "gh", "api", "--paginate", string.format("repos/%s/pulls/%d/reviews?per_page=100", pr.repo, pr.number),
    "--jq", string.format('.[] | select(.user.login == "%s" and .state != "PENDING") | [.submitted_at, .commit_id] | @tsv', ME) },
    { timeout = 60 })
  if not r.ok then return nil, failure(r) end
  local latest_at, commit
  for _, l in ipairs(lines(r.stdout)) do
    local at, c = l:match("^(%S+)\t(%S+)$")
    if at and (latest_at == nil or at > latest_at) then latest_at, commit = at, c end
  end
  return commit or false
end

local function pr_detail(pr)
  local v, err = gh_json({ "gh", "api", string.format("repos/%s/pulls/%d", pr.repo, pr.number) })
  if v == nil then return nil, err end
  return {
    head = v.head.sha, branch = v.head.ref,
    fork = (v.head.repo == nil) or (v.head.repo.full_name ~= pr.repo),
  }
end

---------------------------------------------------------------------------
-- ローカル: リポジトリ・worktree・Rex セッション
---------------------------------------------------------------------------
local GHQ_ROOT

local function worktree_for_branch(main, branch)
  local r = run({ "git", "-C", main, "worktree", "list", "--porcelain" }, { timeout = 10 })
  if not r.ok then return nil end
  local path
  for _, line in ipairs(lines(r.stdout)) do
    local p = line:match("^worktree (.+)$")
    if p then path = p end
    if line == "branch refs/heads/" .. branch then return path end
  end
  return nil
end

-- gwta のセッション名 <repo>/pr-<番号>-<branch>
local function find_session(pr)
  local name = pr.repo:match("([^/]+)$")
  local pattern = "^" .. name:gsub("%p", "%%%0") .. "/pr%-" .. pr.number .. "%-"
  local list = rex.call("session.list") or {}
  for _, s in ipairs(list.sessions or {}) do
    if (s.label or ""):match(pattern) then return s end
  end
  return nil
end

local function is_claude(fg)
  return fg ~= nil and (((fg.argv0 or ""):match("claude$")) or ((fg.path or ""):match("/claude/versions/")))
end

local function is_shell(fg)
  local n = (fg and (fg.argv0 or fg.name) or ""):gsub("^%-", ""):match("([^/]+)$") or ""
  return n == "zsh" or n == "bash" or n == "fish" or n == "sh"
end

-- スクリプトの rex.call / rex.block.call は rex do を起動したセッションの中にしか届かない。
-- 他のセッションのペインは、セッションを指定して rex CLI で扱う。
-- -s / -b が空だと rex は rex do を起動したセッションを既定にしてしまい、
-- 関係のないペインに入力が届く。空の ID は呼ぶ前に止める。
local function rex_cli(argv)
  local full = { "rex" }
  for i, a in ipairs(argv) do
    if (a == "-s" or a == "-b") and (type(argv[i + 1]) ~= "string" or not argv[i + 1]:match("^%a+:%x")) then
      error("refusing to run rex " .. argv[1] .. " with an empty or invalid " .. a .. " target", 0)
    end
    table.insert(full, a)
  end
  local r = run(full, { timeout = 15 })
  if not r.ok then error("rex " .. argv[1] .. " failed: " .. failure(r), 0) end
  return r.stdout
end

local function rex_cli_json(argv)
  local out = rex_cli(argv)
  local ok, v = pcall(rex.json.decode, out)
  if not ok then error("bad JSON from rex " .. argv[1], 0) end
  return v
end

local function block_call(session_id, block_id, method)
  return rex_cli_json({ "block", "call", "-s", session_id, "-b", block_id, method })
end

-- Claude Code が Rex に報告している状態（working / done など）と、その更新時刻
local function claude_status(session_id, block_id, pid)
  local st = block_call(session_id, block_id, "program_status")
  for _, rec in ipairs(st.records or {}) do
    if rec.app == "claude-code" and rec.owner and rec.owner.pid == pid then
      return rec.state, rec.updated_at
    end
  end
  return nil, nil
end

-- セッション内の端末を見て、Claude Code のペインか、何も動いていないシェルのペインを探す。
-- Claude Code のペインが複数あれば、worktree の中で状態が最後に更新されたものを選ぶ。
local function find_target_pane(session, worktree)
  local listed = rex_cli_json({ "block", "ls", "-s", session.session_id, "--json" })
  local claude_panes, shell_panes = {}, {}
  for _, b in ipairs(listed.blocks or listed) do
    if b.creator_name == TERMINAL then
      local proc = block_call(session.session_id, b.block_id, "process")
      local fg = proc and proc.foreground
      local in_wt = (fg and worktree and fg.cwd and fg.cwd:sub(1, #worktree) == worktree) or false
      if is_claude(fg) then
        local st, at = claude_status(session.session_id, b.block_id, fg.pid)
        table.insert(claude_panes, { block = b.block_id, fg = fg, in_wt = in_wt, state = st, at = at or "" })
      elseif is_shell(fg) then
        table.insert(shell_panes, { block = b.block_id, fg = fg, in_wt = in_wt, at = "" })
      end
    end
  end
  local function pick(list)
    local best
    for _, p in ipairs(list) do
      if best == nil or (p.in_wt and not best.in_wt) or (p.in_wt == best.in_wt and p.at > best.at) then best = p end
    end
    return best
  end
  local c = pick(claude_panes)
  if c then return "claude", c end
  local s = pick(shell_panes)
  if s then return "shell", s end
  return nil
end

-- 貼り付け（bracketed paste）で送るので、複数行のプロンプトでも途中で送信されない
local function paste_and_submit(session_id, block_id, text)
  rex_cli({ "api", "call", "-s", session_id, "block.event", rex.json.encode({
    block_id = block_id, event = { type = "paste", payload = { text = text } } }) })
  rex.sleep(0.5)
  rex_cli({ "send-key", "-s", session_id, "-b", block_id, "enter" })
end

local function type_command(session_id, block_id, cmd)
  rex_cli({ "send", "-s", session_id, "-b", block_id, cmd })
  rex_cli({ "send-key", "-s", session_id, "-b", block_id, "enter" })
end

local function create_session(label, cwd, cmd)
  local s, err = rex.call("session.create", {
    label = label,
    initial_windows = { { layout = rex.layout.block{
      flavor = SHELL_FLAVOR, options = { cwd = cwd, initial_input = cmd .. "\r" } } } },
  })
  if s == nil then error("couldn't create a session: " .. tostring(err), 0) end
  return s
end

---------------------------------------------------------------------------
-- プロンプト
---------------------------------------------------------------------------
local function first_prompt(main, pr, d)
  local template = trim(read_file(main .. "/.worktree-review-prompt") or "")
  if template == "" then template = "{url}" end
  return fill(template, { url = pr.url, number = tostring(pr.number), branch = d.branch, title = pr.title })
end

local function rereview_prompt(main, pr, d, last_reviewed, requested_at)
  local template = trim(read_file(main .. "/.worktree-rereview-prompt") or "")
  if template == "" then template = DEFAULT_REREVIEW_PROMPT end
  return fill(template, { url = pr.url, number = tostring(pr.number), branch = d.branch, title = pr.title,
    head = d.head, last_reviewed = last_reviewed or "(なし)", requested_at = requested_at })
end

---------------------------------------------------------------------------
-- 1 件の処理。戻り値: "done" | "skip" | "defer"
---------------------------------------------------------------------------
local function handle(pr, requested_at, starts_left)
  local d, err = pr_detail(pr)
  if d == nil then log("%s: PR の取得に失敗: %s", pr.key, err) return "defer" end
  if d.fork then log("%s: fork からの PR なので対象外", pr.key) return "skip" end

  local main = GHQ_ROOT .. "/github.com/" .. pr.repo
  if not is_dir(main) then log("%s: %s が clone されていないので対象外", pr.key, main) return "skip" end

  local last_reviewed, rerr = last_review_commit(pr)
  if last_reviewed == nil then log("%s: レビュー履歴の取得に失敗: %s", pr.key, rerr) return "defer" end
  local is_re = last_reviewed ~= false
  local session = find_session(pr)
  local worktree = worktree_for_branch(main, d.branch)
  local repo_name = pr.repo:match("([^/]+)$")

  -- 再依頼で、セッションがある
  if is_re and session then
    local prompt = rereview_prompt(main, pr, d, last_reviewed, requested_at)
    local kind, pane = find_target_pane(session, worktree)
    if kind == "claude" then
      local st = pane.state
      if st ~= "done" and st ~= "idle" then
        log("%s: 再依頼。Claude Code が %s なので次回に回す（%s）", pr.key, tostring(st or "状態不明"), session.label)
        return "defer"
      end
      log("%s: 再依頼。%s の Claude Code に再レビューを送る", pr.key, session.label)
      if not DRY_RUN then paste_and_submit(session.session_id, pane.block, prompt) end
    elseif kind == "shell" then
      log("%s: 再依頼。%s で claude -c を起動して再レビュー", pr.key, session.label)
      if not DRY_RUN then type_command(session.session_id, pane.block, "claude -c " .. shell_quote(prompt)) end
    else
      log("%s: 再依頼。%s に送り先のペインが無い（別のプログラムが前面）ので次回に回す", pr.key, session.label)
      return "defer"
    end
    notify("再レビュー依頼", string.format("%s #%d %s", repo_name, pr.number, pr.title))
    return "done"
  end

  -- 初回で、セッションがある（手動で始めている）
  if session then
    log("%s: セッション %s が既にあるので何もしない", pr.key, session.label)
    return "done"
  end

  if starts_left <= 0 then
    log("%s: このポーリングで始めるレビューの上限に達したので次回に回す", pr.key)
    return "defer"
  end

  if worktree then
    local label = repo_name .. "/" .. worktree:match("([^/]+)$")
    local cmd
    if is_re then
      cmd = "claude -c " .. shell_quote(rereview_prompt(main, pr, d, last_reviewed, requested_at))
    else
      cmd = "claude " .. shell_quote(first_prompt(main, pr, d))
    end
    log("%s: %s。worktree %s で新しいセッション %s を作る", pr.key, is_re and "再依頼" or "初回", worktree, label)
    if not DRY_RUN then create_session(label, worktree, cmd) end
  else
    -- gwta がセッション名を <repo>/pr-<番号>-<branch> に付け直す
    local label = repo_name .. "/pr-" .. pr.number
    local cmd = "gwtc -y --pr " .. pr.number .. " --prompt " .. shell_quote(first_prompt(main, pr, d))
    log("%s: %s。新しいセッションで gwtc --pr %d を実行", pr.key, is_re and "再依頼（worktree 無し）" or "初回", pr.number)
    if not DRY_RUN then create_session(label, main, cmd) end
  end
  notify(is_re and "再レビュー依頼" or "レビュー依頼", string.format("%s #%d %s", repo_name, pr.number, pr.title))
  return "started"
end

---------------------------------------------------------------------------
-- ポーリング
---------------------------------------------------------------------------
local seen = {}     -- 前回のポーリングで依頼中だった PR
local pending = {}  -- 次回やり直す PR

local search_failures = 0  -- 連続した検索の失敗回数

local function poll()
  local prs, err = search_requests()
  if prs == nil then
    search_failures = search_failures + 1
    log("検索に失敗（連続 %d 回目。次の周期で再試行）: %s", search_failures, err)
    return
  end
  if search_failures > 0 then
    log("検索が復旧した（連続 %d 回失敗していた）", search_failures)
    search_failures = 0
  end

  local current = {}
  local starts_left = MAX_STARTS
  for _, pr in ipairs(prs) do
    current[pr.key] = true
    -- 依頼中のまま残っている PR は、新しく現れたときと保留中のときだけ調べる
    if not seen[pr.key] or pending[pr.key] then
      if pr.bot and not INCLUDE_BOTS then
        if not seen[pr.key] then log("%s: bot (%s) の PR なので対象外", pr.key, pr.author) end
      else
        local requested_at, terr = latest_request(pr)
        if requested_at == nil then
          log("%s: timeline の取得に失敗: %s", pr.key, tostring(terr or "依頼イベントが見つからない"))
          pending[pr.key] = true
        else
          local handled = (state.prs[pr.key] or {}).handled_at
          if handled ~= nil and handled >= requested_at then
            pending[pr.key] = nil
          else
            local ok, result = pcall(handle, pr, requested_at, starts_left)
            if not ok then
              log("%s: 失敗: %s", pr.key, tostring(result))
              pending[pr.key] = true
            elseif result == "defer" then
              pending[pr.key] = true
            else
              if result == "started" then starts_left = starts_left - 1 end
              pending[pr.key] = nil
              mark(pr.key, requested_at, result)
            end
          end
        end
      end
    end
  end
  -- 依頼が外れた PR（レビューした・依頼が取り消された・閉じられた）
  for key in pairs(pending) do
    if not current[key] then pending[key] = nil end
  end
  seen = current
end

-- 初回起動: いまの依頼を処理済みとして記録する（backfill=true なら処理する）
local function bootstrap()
  local prs, err = search_requests()
  if prs == nil then error("検索に失敗: " .. tostring(err), 0) end
  state = { version = 1, prs = {} }
  for _, pr in ipairs(prs) do
    local requested_at = latest_request(pr)
    if requested_at then state.prs[pr.key] = { handled_at = requested_at, result = "baseline" } end
  end
  save_state()
  log("初回起動: いま依頼されている %d 件を処理済みとして記録した（%s）", #prs, STATE_FILE)
end

---------------------------------------------------------------------------
-- main
---------------------------------------------------------------------------
do
  load_scope()
  local r = run({ "gh", "api", "user", "--jq", ".login" })
  if not r.ok then error("gh api user failed: " .. failure(r), 0) end
  ME = trim(r.stdout)
  GHQ_ROOT = trim(run({ "ghq", "root" }, { timeout = 5 }).stdout)
  if GHQ_ROOT == "" then error("ghq root failed", 0) end

  state = load_state()
  if state == nil then
    if BACKFILL then
      state = { version = 1, prs = {} }
    else
      bootstrap()
    end
  end
  log("@%s 宛てのレビュー依頼を %d 秒ごとに監視する%s（範囲: %s）", ME, INTERVAL,
    DRY_RUN and "（dry run）" or "", table.concat(SCOPE.qualifiers, " "))
  poll()
  if ONCE then
    rex.stop(0)
  else
    rex.every(INTERVAL, poll)
  end
end
