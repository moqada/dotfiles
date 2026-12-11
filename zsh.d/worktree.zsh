# Git worktree add helper — see `gwta --help` for usage
#
# Setup:
#   If .worktree-setup exists in the main repo root, it is executed after
#   worktree creation with cwd set to the new worktree.
#   Arguments passed: $1 = main repo path, $2 = worktree path
#
#   Example .worktree-setup:
#     #!/bin/bash
#     main_repo="$1"
#     ln -sf "$main_repo/.envrc" .envrc
#     yarn install

function gwta() {
    local worktree_name=""
    local branch_name=""
    local base_branch=""
    local skip_setup=false
    local auto_confirm=false
    local checkout_mode=false
    local pr_number=""
    local pr_interactive=false
    local -a post_command=()
    local post_command_given=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -b|--branch)
                if [[ $# -lt 2 ]]; then
                    echo "Error: $1 requires a value"
                    return 1
                fi
                branch_name="$2"; shift 2 ;;
            --base)
                if [[ $# -lt 2 ]]; then
                    echo "Error: $1 requires a value"
                    return 1
                fi
                base_branch="$2"; shift 2 ;;
            -c|--checkout) checkout_mode=true; shift ;;
            --pr)
                # Accept optional PR number or URL; otherwise enter interactive mode
                if [[ $# -ge 2 && "$2" =~ ^([0-9]+|https?://) ]]; then
                    pr_number="$2"; shift 2
                else
                    pr_interactive=true; shift
                fi ;;
            -y|--yes) auto_confirm=true; shift ;;
            --no-setup) skip_setup=true; shift ;;
            -h|--help) _gwta_usage; return 0 ;;
            --) shift; post_command=("$@"); post_command_given=true; break ;;
            -*) echo "Unknown option: $1"; _gwta_usage; return 1 ;;
            *) worktree_name="$1"; shift ;;
        esac
    done

    if [[ "$checkout_mode" == true && -n "$branch_name" ]]; then
        echo "Error: --checkout and --branch cannot be used together"
        return 1
    fi

    if [[ -n "$pr_number" || "$pr_interactive" == true ]]; then
        if [[ -n "$branch_name" ]]; then
            echo "Error: --pr cannot be used with --branch"
            return 1
        fi
        if [[ -n "$base_branch" ]]; then
            echo "Error: --pr cannot be used with --base"
            return 1
        fi
    fi

    # Resolve main repo (works from main repo or any worktree)
    local git_common_dir
    git_common_dir=$(git rev-parse --git-common-dir 2>/dev/null)
    if [[ -z "$git_common_dir" ]]; then
        echo "Error: Not in a git repository"
        return 1
    fi

    # :A resolves symlinks like realpath(3)
    local main_repo="${git_common_dir:A}"
    main_repo="${main_repo%/.git}"

    local ghq_root
    ghq_root=$(ghq root 2>/dev/null)
    if [[ -z "$ghq_root" || "$main_repo" != "$ghq_root"/* ]]; then
        echo "Error: Not in a ghq-managed repository"
        return 1
    fi

    local rel_path="${main_repo#$ghq_root/}"

    # --- PR resolution (sets base_branch + enables checkout mode) ---
    local pr_auto_name=""
    local pr_url=""
    if [[ -n "$pr_number" || "$pr_interactive" == true ]]; then
        if ! command -v gh >/dev/null 2>&1; then
            echo "Error: gh command not found"
            return 1
        fi

        if [[ "$pr_interactive" == true ]]; then
            local selected
            selected=$( \
                gh pr list --limit 50 --json number,headRefName,title,author \
                    --jq '.[] | "#\(.number)\t[\(.headRefName)]\t@\(.author.login)\t\(.title)"' \
                | peco --prompt "Pull Request>" \
            )
            if [[ -z "$selected" ]]; then
                echo "Error: PR selection cancelled"
                return 1
            fi
            pr_number="${selected%%$'\t'*}"
            pr_number="${pr_number#\#}"
        fi

        local pr_info pr_actual_number pr_branch is_cross_repo
        if ! pr_info=$(gh pr view "$pr_number" \
            --json number,headRefName,isCrossRepository,url \
            --jq '"\(.number)\t\(.headRefName)\t\(.isCrossRepository)\t\(.url)"' 2>&1); then
            echo "Error: Failed to fetch PR information"
            echo "$pr_info"
            return 1
        fi
        IFS=$'\t' read -r pr_actual_number pr_branch is_cross_repo pr_url <<< "$pr_info"
        pr_number="$pr_actual_number"

        if [[ "$is_cross_repo" == "true" ]]; then
            echo "Error: PR #$pr_number is from a fork. Cross-repository PRs are not supported."
            return 1
        fi

        # Fetch the PR head so origin/<branch> is available locally
        git fetch origin "$pr_branch" 2>/dev/null

        checkout_mode=true
        base_branch="origin/$pr_branch"

        if [[ -z "$worktree_name" ]]; then
            local sanitized="${pr_branch//\//-}"
            pr_auto_name="pr-${pr_number}-${sanitized}"
            worktree_name="$pr_auto_name"
        fi
    fi

    # --- Branch selection ---
    if [[ -z "$base_branch" ]]; then
        git fetch --prune origin 2>/dev/null

        local default_branch
        default_branch=$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null)
        default_branch="${default_branch#refs/remotes/origin/}"
        if [[ -z "$default_branch" ]]; then
            for candidate in main master develop; do
                if git show-ref --verify --quiet "refs/remotes/origin/$candidate" 2>/dev/null; then
                    default_branch="$candidate"
                    break
                fi
            done
        fi

        local peco_prompt
        if [[ "$checkout_mode" == true ]]; then
            peco_prompt="Checkout branch>"
        else
            peco_prompt="Base branch>"
        fi

        base_branch=$( \
            { \
              [[ -n "$default_branch" ]] && echo "origin/$default_branch"; \
              git branch -r --sort=-committerdate \
                | sed 's/^ *//' \
                | grep -v 'HEAD' \
                | grep -v "^origin/${default_branch}$"; \
              git branch --sort=-committerdate \
                | sed 's/^ *//' \
                | sed -E 's/^[*+] //'; \
            } | awk '!seen[$0]++' \
              | peco --prompt "$peco_prompt" \
        )

        if [[ -z "$base_branch" ]]; then
            echo "Error: Branch selection cancelled"
            return 1
        fi
    fi

    # --- Worktree name ---
    if [[ -z "$worktree_name" ]]; then
        if [[ "$checkout_mode" == true ]]; then
            # Derive worktree name from branch: origin/feature/foo → feature-foo
            local derived_name="$base_branch"
            derived_name="${derived_name#origin/}"
            derived_name="${derived_name//\//-}"
            worktree_name="$derived_name"
        elif [[ "$auto_confirm" == true ]]; then
            echo "Error: Worktree name is required"
            return 1
        else
            local date_prefix
            date_prefix=$(date +%Y%m%d)
            echo -n "Worktree name (auto-prefix: ${date_prefix}-): "
            read -r worktree_name
            if [[ -z "$worktree_name" ]]; then
                echo "Error: Worktree name is required"
                return 1
            fi
        fi
    fi

    local branch_base="$worktree_name"
    if [[ -n "$pr_auto_name" ]]; then
        : # PR-derived names keep the pr-<num>-<branch> form without a date prefix
    elif [[ "$worktree_name" =~ ^[0-9]{8}- ]]; then
        branch_base="${worktree_name#[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-}"
    else
        worktree_name="$(date +%Y%m%d)-${worktree_name}"
    fi

    if [[ "$checkout_mode" != true && -z "$branch_name" ]]; then
        branch_name="feature/${branch_base}"
    fi

    local worktree_path="$HOME/worktrees/${rel_path}/${worktree_name}"

    # --- Post-setup command (prompt interactively unless given via `--` or -y) ---
    # A bare trailing `--` means "no command" and also skips the prompt.
    if [[ "$auto_confirm" != true && "$post_command_given" != true ]]; then
        echo -n "Run after setup (blank=skip, ':e'=edit in \$EDITOR): "
        local post_command_input
        read -r post_command_input
        if [[ "$post_command_input" == ":e" ]]; then
            local tmpfile
            tmpfile=$(mktemp "${TMPDIR:-/tmp}/gwta-cmd.XXXXXX") || return 1
            # Pre-fill the PR URL so it can be embedded in the command (e.g. a prompt)
            [[ -n "$pr_url" ]] && print -r -- "$pr_url" > "$tmpfile"
            "${EDITOR:-vi}" "$tmpfile"
            post_command_input=$(<"$tmpfile")
            rm -f "$tmpfile"
        fi
        if [[ -n "$post_command_input" ]]; then
            # (z) = shell-style word split, (Q) = strip one level of quoting
            post_command=( ${(Q)${(z)post_command_input}} )
        fi
    fi

    echo ""
    if [[ -n "$pr_number" ]]; then
        echo "  PR:       #$pr_number"
    fi
    echo "  Worktree: $worktree_path"
    if [[ "$checkout_mode" == true ]]; then
        echo "  Branch:   $base_branch (checkout)"
    else
        echo "  Branch:   $branch_name"
        echo "  Base:     $base_branch"
    fi
    if (( ${#post_command[@]} > 0 )); then
        echo "  Command:  ${post_command[*]}"
    fi
    echo ""
    if [[ "$auto_confirm" != true ]]; then
        echo -n "Proceed? [Y/n] "
        read -r confirm
        if [[ "$confirm" =~ ^[Nn] ]]; then
            echo "Cancelled"
            return 0
        fi
    fi

    local -a worktree_args=()
    if [[ "$checkout_mode" == true ]]; then
        if [[ "$base_branch" == origin/* ]]; then
            # `git worktree add <path> origin/<branch>` checks out a detached HEAD.
            # Create (or reuse) a local branch so the worktree is on a real branch
            # tracking the remote — required for `gh pr` and pushing to work.
            local local_branch="${base_branch#origin/}"
            if git show-ref --verify --quiet "refs/heads/$local_branch"; then
                worktree_args+=("$worktree_path" "$local_branch")
            else
                worktree_args+=(--track -b "$local_branch" "$worktree_path" "$base_branch")
            fi
        else
            worktree_args+=("$worktree_path" "$base_branch")
        fi
    else
        worktree_args+=(-b "$branch_name")
        # Prevent auto-tracking remote branch to avoid accidental push to e.g. master
        if [[ "$base_branch" == origin/* ]]; then
            worktree_args+=(--no-track)
        fi
        worktree_args+=("$worktree_path" "$base_branch")
    fi
    if ! git worktree add "${worktree_args[@]}"; then
        echo "Error: Failed to create worktree"
        return 1
    fi

    echo ""
    echo "Worktree created successfully."

    if [[ "$skip_setup" != true ]]; then
        _gwta_setup "$main_repo" "$worktree_path"
    fi

    cd "$worktree_path" || return 1
    echo ""
    echo "Ready: $worktree_path"

    # Inside a Rex terminal, label the current session <repo>/<worktree>
    # (one worktree = one Rex session; start gwta from a fresh session)
    if [[ -n "$REX_BLOCK" ]] && command -v rex >/dev/null 2>&1; then
        local rex_label="${main_repo:t}/${worktree_name}"
        if rex session rename "$rex_label" >/dev/null 2>&1; then
            echo "Rex session: $rex_label"
        else
            echo "Warning: failed to rename Rex session"
        fi
    fi

    if (( ${#post_command[@]} > 0 )); then
        echo ""
        echo "Running: ${post_command[*]}"
        "${post_command[@]}"
    fi
}

function _gwta_usage() {
    cat <<'USAGE'
Usage: gwta [options] [worktree-name] [-- command [args...]]

Create a git worktree under ~/worktrees/<repo>/<date>-<name>.
After creation, cd into the new worktree. A post-setup command can be given
after `--`, or entered at the interactive prompt (type `:e` at the prompt
to open $EDITOR for multi-line input; with --pr, the PR URL is pre-filled);
it runs from inside the worktree once setup has completed. A bare trailing
`--` skips the prompt without running anything.

Options:
  -b, --branch NAME    Branch name (default: feature/<worktree-name>)
  --base BRANCH        Base branch (default: interactive selection via peco)
  -c, --checkout       Checkout existing branch (no new branch created)
  --pr [NUMBER|URL]    Checkout a Pull Request's head branch into a worktree
                       (omit to pick interactively via `gh pr list`)
  -y, --yes            Skip confirmation prompt
  --no-setup           Skip post-creation setup
  -h, --help           Show this help message

Examples:
  gwta release-drafter                       # interactive
  gwta 20260324-custom-name                  # date prefix preserved
  gwta -b fix/urgent-bug hotfix              # custom branch name
  gwta --base origin/develop new-feature     # remote base
  gwta --base feature/wip new-feature        # local base
  gwta -y --base origin/main my-task         # non-interactive

  # PR review (checkout existing branch):
  gwta -c                                    # interactive branch selection
  gwta -c --base origin/feature/foo          # specify branch directly
  gwta -c --base origin/feature/foo my-name  # custom worktree name

  # PR review by PR number (uses gh; same-repo PRs only):
  gwta --pr 123                              # worktree name: pr-123-<branch>
  gwta --pr                                  # interactive PR selection
  gwta --pr 123 my-name                      # custom worktree name
  gwta --pr 123 -- claude                    # checkout PR + launch claude

  # Run a command after setup (everything after `--` is the command):
  gwta my-task -- claude "foo bar prompt"    # start a Claude Code session
  gwta -c -- claude                          # checkout + launch claude
USAGE
}

# gwta + Claude Code — see `gwtc --help` for usage
function gwtc() {
    local -a gwta_args=() claude_args=()
    local pr_mode=false pr_ref="" auto_yes=false
    local skip_setup=false
    local prompt_given=false prompt_arg="" edit_prompt=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help) _gwtc_usage; return 0 ;;
            --) shift; claude_args=("$@"); break ;;
            --pr)
                pr_mode=true; gwta_args+=("$1"); shift
                # same rule as gwta: an optional PR number or URL follows
                if [[ $# -gt 0 && "$1" =~ ^([0-9]+|https?://) ]]; then
                    pr_ref="$1"; gwta_args+=("$1"); shift
                fi ;;
            -y|--yes) auto_yes=true; gwta_args+=("$1"); shift ;;
            --no-setup) skip_setup=true; shift ;;
            --edit) edit_prompt=true; shift ;;
            --prompt)
                if [[ $# -lt 2 ]]; then
                    echo "Error: $1 requires a value"
                    return 1
                fi
                prompt_given=true; prompt_arg="$2"; shift 2 ;;
            *) gwta_args+=("$1"); shift ;;
        esac
    done

    if ! command -v claude >/dev/null 2>&1; then
        echo "Error: claude command not found"
        return 1
    fi

    # The editor opens unless --prompt is given without --edit.
    # mktemp(1) on macOS only accepts trailing X's, so use a temp dir to give
    # the file a .md name (filetype; nvim completes skills in gwtc-prompt.md).
    local open_editor=true tmpdir="" prompt_file="" prompt="$prompt_arg"
    [[ "$prompt_given" == true && "$edit_prompt" != true ]] && open_editor=false
    if [[ "$open_editor" == true ]]; then
        tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/gwtc.XXXXXX") || return 1
        prompt_file="$tmpdir/gwtc-prompt.md"
        : > "$prompt_file"
    fi

    local start_dir="$PWD" main_repo="" setup_status_file=""
    if [[ "$open_editor" == true && "$auto_yes" == true && -n "$pr_ref" ]]; then
        # --- Editor first ---
        # gwta asks nothing with -y and a PR number, so create the worktree (and
        # start setup) in the background while the prompt is written.
        local git_common_dir
        git_common_dir=$(git rev-parse --git-common-dir 2>/dev/null) || {
            echo "Error: Not in a git repository"; rm -rf "$tmpdir"; return 1; }
        main_repo="${git_common_dir:A:h}"
        # no job-control messages over the editor (`wait` still works), and
        # don't lower the job's priority
        setopt local_options no_monitor no_notify no_bg_nice
        (
            gwta --no-setup "${gwta_args[@]}" -- || exit 1
            [[ "$PWD" != "$start_dir" ]] || exit 1
            local st=""
            [[ "$skip_setup" != true ]] && st=$(_gwtc_start_setup "$main_repo" "$PWD")
            print -r -- "$PWD"$'\n'"$st" > "$tmpdir/result"
        ) </dev/null >"$tmpdir/gwta.log" 2>&1 &
        local job=$!

        if [[ "$prompt_given" == true ]]; then
            print -r -- "$prompt_arg" > "$prompt_file"
        elif [[ "$pr_mode" == true ]]; then
            _gwtc_review_prompt "$main_repo" "$pr_ref" > "$prompt_file"
        fi
        "${EDITOR:-vi}" "$prompt_file"
        prompt=$(<"$prompt_file")

        if kill -0 "$job" 2>/dev/null; then
            echo "Waiting for the worktree to be created..."
        fi
        wait "$job"
        local rc=$?
        cat "$tmpdir/gwta.log"
        if (( rc != 0 )) || [[ ! -s "$tmpdir/result" ]]; then
            echo ""
            echo "Error: failed to create the worktree (the prompt is kept in $prompt_file)"
            return 1
        fi
        local -a result=("${(@f)$(<"$tmpdir/result")}")
        rm -rf "$tmpdir"
        cd "${result[1]}" || return 1
        setup_status_file="${result[2]:-}"
    else
        # gwta returns 0 on "Cancelled" too, so detect success by the cd into the
        # new worktree. Setup is run here instead (see _gwtc_start_setup), and
        # the bare `--` suppresses gwta's post-setup command prompt.
        gwta --no-setup "${gwta_args[@]}" -- || { [[ -n "$tmpdir" ]] && rm -rf "$tmpdir"; return 1; }
        if [[ "$PWD" == "$start_dir" ]]; then
            [[ -n "$tmpdir" ]] && rm -rf "$tmpdir"
            return 0
        fi
        main_repo="${$(git rev-parse --git-common-dir):A:h}"
        if [[ "$skip_setup" != true ]]; then
            setup_status_file=$(_gwtc_start_setup "$main_repo" "$PWD")
        fi

        if [[ "$open_editor" == true ]]; then
            if [[ "$prompt_given" == true ]]; then
                print -r -- "$prompt_arg" > "$prompt_file"
            elif [[ "$pr_mode" == true ]]; then
                _gwtc_review_prompt "$main_repo" > "$prompt_file"
            fi
            echo ""
            echo "Opening \$EDITOR for the initial prompt (empty = start claude without a prompt)..."
            "${EDITOR:-vi}" "$prompt_file"
            prompt=$(<"$prompt_file")
            rm -rf "$tmpdir"
        fi
    fi

    # --- Launch claude ---
    local -a launch=(claude "${claude_args[@]}")
    if [[ -n "$setup_status_file" ]]; then
        launch+=(--append-system-prompt "$(_gwtc_setup_notice "$setup_status_file")")
    fi
    echo ""
    if [[ -n "${prompt//[[:space:]]/}" ]]; then
        echo "Running: claude${claude_args:+ ${claude_args[*]}} <prompt>"
        "${launch[@]}" "$prompt"
    else
        echo "Running: claude${claude_args:+ ${claude_args[*]}}"
        "${launch[@]}"
    fi
}

# Start .worktree-setup for a worktree gwtc created. Inside Rex, it runs in a
# background "setup" tab so the prompt can be written (and claude started)
# while it runs; progress goes to a status file in the worktree's git dir
# (outside the work tree, removed together with the worktree): "running" →
# exit code. Prints the status file path (claude is told to check it), or
# nothing when setup ran here synchronously or there is no setup script.
# Messages go to stderr.
function _gwtc_start_setup() {
    local main_repo="$1" wt_path="$2"
    [[ -f "$main_repo/.worktree-setup" ]] || return 0
    if [[ -n "$REX_BLOCK" ]] && command -v rex >/dev/null 2>&1; then
        local status_file="${$(git -C "$wt_path" rev-parse --git-dir):A}/gwtc-setup.status"
        print running > "$status_file"
        # --interactive: load ~/.zshrc so PATH matches a normal shell (as gwta's setup does)
        # The tab closes by itself on success; on failure it stays until Enter
        # so the error can be read.
        if rex window new setup -s "$REX_BLOCK" --focus=false \
            --interactive -c "$wt_path" \
            -- bash -c '
                echo "Running .worktree-setup..."
                bash "$1/.worktree-setup" "$1" "$2"
                rc=$?
                echo "$rc" > "$3"
                if [[ $rc -ne 0 ]]; then
                    echo ""
                    echo "Setup failed (exit $rc). Press Enter to close this tab."
                    read -r
                fi
            ' gwtc-setup "$main_repo" "$wt_path" "$status_file" >/dev/null; then
            echo "" >&2
            echo "Running .worktree-setup in the \"setup\" tab (status: $status_file)" >&2
            print -r -- "$status_file"
            return 0
        fi
        echo "Warning: failed to open a Rex tab; running setup here instead" >&2
        rm -f "$status_file"
    fi
    _gwta_setup "$main_repo" "$wt_path" >&2
}

# Print the default review prompt for a PR (default: the current branch's): the
# main repo's .worktree-review-prompt (or "{url}") with {url} {number} {branch}
# {title} replaced. The Rex pr_review action reads the same file.
function _gwtc_review_prompt() {
    local main_repo="$1" pr_ref="${2:-}" template="{url}" info url number branch title
    [[ -f "$main_repo/.worktree-review-prompt" ]] && template=$(<"$main_repo/.worktree-review-prompt")
    info=$(gh pr view ${pr_ref:+"$pr_ref"} --json url,number,headRefName,title \
        --jq '"\(.url)\t\(.number)\t\(.headRefName)\t\(.title)"' 2>/dev/null) || return 0
    IFS=$'\t' read -r url number branch title <<< "$info"
    template="${template//\{url\}/$url}"
    template="${template//\{number\}/$number}"
    template="${template//\{branch\}/$branch}"
    template="${template//\{title\}/$title}"
    print -r -- "$template"
}

function _gwtc_setup_notice() {
    local status_file="$1"
    cat <<NOTICE
この worktree の .worktree-setup（依存パッケージのインストールなど）は、別のタブ（setup）で実行中の可能性がある。
状態は次のファイルに書かれている: ${status_file}
- running: 実行中
- 0: 完了
- それ以外の数値: 失敗（終了コード）

依存パッケージが必要なコマンド（テスト、lint、型チェック、ビルド、アプリの起動など）を実行する前に、このファイルを確認すること。
running の間は完了を待つ（例: until [ "\$(cat '${status_file}')" != running ]; do sleep 5; done）。
失敗していたらユーザーに伝えて、指示を待つ。
setup と競合するため、依存パッケージのインストール（yarn install や npm install など）を自分で実行しないこと。
コードを読む、計画を立てるなど、依存パッケージが不要な作業は待たずに進めてよい。
NOTICE
}

function _gwtc_usage() {
    cat <<'USAGE'
Usage: gwtc [gwta options] [worktree-name] [-- claude args...]

Create a worktree with gwta, then write the initial prompt in $EDITOR and
start Claude Code inside the worktree.

Inside a Rex terminal, .worktree-setup runs in a background "setup" tab while the prompt
is written, so claude starts without waiting for it. claude is told (via
--append-system-prompt) to wait for setup before running commands that need
dependencies. Outside Rex, setup runs first, as in gwta.

With --pr, the editor is pre-filled with the PR URL, or with the main repo's
.worktree-review-prompt where {url} {number} {branch} {title} are replaced
(e.g. `/code-review:code-review {url}`). Leave the prompt empty
to start claude without one. --prompt TEXT uses TEXT as the prompt without
opening the editor; add --edit to open the editor pre-filled with TEXT.
Arguments after `--` are passed to claude.

With -y and --pr NUMBER (nothing to ask), the editor opens first and the
worktree is created (and setup started) in the background meanwhile; claude
starts once both are done. Otherwise the editor opens after gwta.

All other options are passed to gwta (see `gwta --help`).

Examples:
  gwtc my-task                               # new branch + claude
  gwtc --pr 123                              # PR worktree + claude (URL pre-filled)
  gwtc -y --pr 123                           # editor first, worktree in the background
  gwtc --pr                                  # pick a PR interactively
  gwtc --pr 123 -- --model opus              # pass options to claude
  gwtc -y --pr 123 --prompt '/review ...'    # no editor (Rex pr_review: default prompt)
  gwtc -y --pr 123 --edit --prompt '...'     # editor pre-filled (Rex pr_review: edit)
USAGE
}

function gwtr() {
    local auto_confirm=false
    local self_mode=false
    local -a remove_opts=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -y|--yes) auto_confirm=true; shift ;;
            -f|--force) remove_opts+=(--force); shift ;;
            -b|--delete-branch) remove_opts+=(--delete-branch); shift ;;
            --keep-session) remove_opts+=(--keep-session); shift ;;
            --self) self_mode=true; shift ;;
            -h|--help) _gwtr_usage; return 0 ;;
            -*) echo "Unknown option: $1"; _gwtr_usage; return 1 ;;
            *) echo "Unexpected argument: $1"; _gwtr_usage; return 1 ;;
        esac
    done

    local gwt_remove="${${(%):-%x}:A:h:h}/bin/gwt-remove"
    [[ -x "$gwt_remove" ]] || gwt_remove="$HOME/.bin/gwt-remove"
    if [[ ! -x "$gwt_remove" ]]; then
        echo "Error: gwt-remove not found"
        return 1
    fi

    local git_common_dir
    if ! git_common_dir=$(git rev-parse --git-common-dir 2>/dev/null); then
        echo "Error: Not in a git repository"
        return 1
    fi
    # :A resolves symlinks, :h strips the trailing /.git → main repo path
    local main_repo="${git_common_dir:A:h}"
    local current_wt="${$(git rev-parse --show-toplevel 2>/dev/null):A}"

    local -a to_remove=()
    if [[ "$self_mode" == true ]]; then
        # Remove the worktree we're in and close this Rex session
        if [[ "$current_wt" == "$main_repo" ]]; then
            echo "Error: --self must be run inside a linked worktree, not the main one"
            return 1
        fi
        to_remove=("$current_wt")
    else
        # Build candidates from `git worktree list --porcelain`, one "<path>\t[<branch>]"
        # per worktree, excluding the main worktree and the one we're currently inside
        # (use --self for that one). Each porcelain record ends with a blank line;
        # process substitution (`< <(...)`) is used over `$(...)` so the final record's
        # terminating blank line survives and flushes the last worktree.
        local -a candidates=()
        local wt_path="" wt_branch="" line
        while IFS= read -r line; do
            case "$line" in
                "worktree "*) wt_path="${line#worktree }"; wt_branch="" ;;
                "branch "*)   wt_branch="${line#branch refs/heads/}" ;;
                detached)     wt_branch="(detached)" ;;
                "")
                    local resolved="${wt_path:A}"
                    if [[ -n "$wt_path" && "$resolved" != "$main_repo" && "$resolved" != "$current_wt" ]]; then
                        candidates+=("$wt_path"$'\t'"[${wt_branch:-?}]")
                    fi
                    wt_path="" wt_branch="" ;;
            esac
        done < <(git worktree list --porcelain)

        if (( ${#candidates[@]} == 0 )); then
            echo "No removable worktrees found."
            return 0
        fi

        # peco multi-select (Ctrl+Space) returns one path per line
        local selected
        selected=$(printf '%s\n' "${candidates[@]}" | peco --prompt "Remove worktree>")
        if [[ -z "$selected" ]]; then
            echo "Error: Worktree selection cancelled"
            return 1
        fi
        local entry
        for entry in "${(@f)selected}"; do
            to_remove+=("${entry%%$'\t'*}")
        done
    fi

    # Show the plan (branch, dirty state, Rex sessions) from gwt-remove --dry-run
    echo ""
    echo "Worktrees to remove:"
    local target plan_line
    for target in "${to_remove[@]}"; do
        local plan_branch="?" plan_dirty="" plan_own=""
        local -a plan_sessions=() plan_panes=()
        while IFS= read -r plan_line; do
            case "$plan_line" in
                branch=*)  plan_branch="${plan_line#branch=}" ;;
                dirty=yes) plan_dirty="  (uncommitted changes)" ;;
                session=*) plan_sessions+=("${plan_line#session=}") ;;
                own=*)     plan_own="${plan_line#own=}" ;;
                pane=*)    plan_panes+=("${plan_line#pane=}") ;;
            esac
        done < <("$gwt_remove" --dry-run "${remove_opts[@]}" "$target")
        echo "  $target  [$plan_branch]$plan_dirty"
        local s p
        for s in "${plan_sessions[@]}"; do
            if [[ "${s%%$'\t'*}" != "$plan_own" ]]; then
                echo "    Rex session to close: ${s#*$'\t'}"
            elif [[ "$self_mode" != true ]]; then
                echo "    Rex session kept (current session): ${s#*$'\t'}"
            fi
        done
        if [[ "$self_mode" == true && -n "$plan_own" ]]; then
            echo "    Rex session to close: the current session (at the end)"
        fi
        for p in "${plan_panes[@]}"; do
            echo "    Warning: a pane in Rex session '${p%%$'\t'*}' is in ${p#*$'\t'} (not closed)"
        done
    done
    echo ""
    if [[ "$auto_confirm" != true ]]; then
        echo -n "Proceed? [y/N] "
        local confirm
        read -r confirm
        if [[ ! "$confirm" =~ ^[Yy] ]]; then
            echo "Cancelled"
            return 0
        fi
    fi

    if [[ "$self_mode" == true ]]; then
        # Leave the worktree before it disappears (also kept if the session survives)
        cd "$main_repo" || return 1
        local -a self_opts=()
        [[ ${remove_opts[(Ie)--keep-session]} -eq 0 ]] && self_opts=(--close-own-session)
        "$gwt_remove" "${remove_opts[@]}" "${self_opts[@]}" "$current_wt"
        return
    fi

    local rc=0
    for target in "${to_remove[@]}"; do
        "$gwt_remove" "${remove_opts[@]}" "$target" || rc=1
    done
    return $rc
}

function _gwtr_usage() {
    cat <<'USAGE'
Usage: gwtr [options]

Remove git worktree(s) selected interactively via peco, and close the Rex
session(s) gwta created for them (labeled <repo>/<worktree>). The main
worktree and the worktree you're currently inside are excluded from the
candidates; use --self to remove the current one. Use Ctrl+Space in peco to
select multiple.

The removal itself is done by `gwt-remove` (bin/gwt-remove), which the Rex
action "Worktree: Remove and Close Session" also uses. If `git worktree
remove` fails (e.g. the worktree contains submodules), it falls back to
`rm -rf` + `git worktree prune`. Uncommitted changes are preserved (and the
Rex session kept) unless -f/--force is given.

Options:
  --self               Remove the worktree you're in, then close this Rex session
  -f, --force          Remove even with uncommitted changes
  -b, --delete-branch  Also delete the local branch backing each worktree
  --keep-session       Don't close Rex sessions
  -y, --yes            Skip confirmation prompt
  -h, --help           Show this help message

Examples:
  gwtr                 # pick a worktree to remove
  gwtr -b              # remove worktree(s) and their local branches
  gwtr --self -b       # done with this worktree: remove it, its branch, and this session
  gwtr -f -y           # force-remove without confirmation
USAGE
}

function _gwta_setup() {
    local main_repo="$1"
    local wt_path="$2"
    local setup_script="$main_repo/.worktree-setup"

    if [[ ! -f "$setup_script" ]]; then
        echo "No .worktree-setup found. Skipping setup."
        return 0
    fi

    echo ""
    echo "Running .worktree-setup..."
    (cd "$wt_path" && bash "$setup_script" "$main_repo" "$wt_path")
    local exit_code=$?
    if [[ $exit_code -ne 0 ]]; then
        echo "Warning: .worktree-setup exited with code $exit_code"
    fi
}
