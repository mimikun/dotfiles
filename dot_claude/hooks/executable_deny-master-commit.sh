#!/usr/bin/env bash
# PreToolUse hook (matcher: Bash) — deny commits on master/main and pushes that
# target master/main.
#
# rules/general.md says to use a feature branch and open a PR. That is a rule an
# agent has to remember, and on 2026-08-26 one did not: the change landed as a
# commit on master in the chezmoi source repo. A commit is not a publish step,
# so the existing push guards never saw it. This hook removes the need to
# remember.
#
# Two layers, in this order:
#   1. parse  — find each git invocation and its subcommand, and read the
#               destination refspec of a push
#   2. repo   — which repository and which branch the command would act on
#
# The subcommand is parsed, not pattern-matched. `git log --grep commit` names
# commit but does not run it, and a regex loose enough to see `git -C <dir>
# commit` is also loose enough to see that.
#
# The repository is resolved from `git -C <dir>`, the `cd <dir>` in effect at
# that point in the command, or the hook's own cwd, in that order.
#
# Layer 2 runs once per git invocation, not once per command, and a `cd` updates
# the directory every git after it sees. Reading only the first `cd` and applying
# it to the whole command got both answers wrong when a command changed directory
# twice: `cd <feature> && git status; cd <master> && git commit` was allowed,
# because the commit was judged against the feature checkout it never ran in.
#
# Allowlist: mimikun.agent-system permits direct master commits by its own
# AGENTS.md. Nothing else does.
#
# Unknown state allows. A detached HEAD cannot be identified as master, and the
# dangerous half of that workflow is `git push origin HEAD:master`, which layer
# 1 catches without asking git anything.
#
# Contract: print the deny payload and exit 0 when the command matches, print
# nothing and exit 0 otherwise. Never exit non-zero — a failing hook aborts
# commands it was never meant to block.
#
# Cases: scripts/claude-hooks-cases/master-commit.txt (parse layer)
#        scripts/test-master-guard.sh (repo layer, needs git fixtures)

set -uo pipefail

deny() {
    printf '%s' "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"$1\"}}"
    exit 0
}

unquote() {
    local value=$1
    value=${value%\"}
    value=${value#\"}
    value=${value%\'}
    value=${value#\'}
    printf '%s' "$value"
}

input=$(cat 2>/dev/null) || input=""
command=$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null) || command=""
hook_cwd=$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null) || hook_cwd=""

[ -n "$command" ] || exit 0

# ---- layer 2: repository and branch ---------------------------------------

# Denies (and exits) when <kind> would act on a protected branch of the
# repository containing <dir>. Called per git invocation, so a command that
# changes directory partway is judged where each git actually runs.
#   $1 kind             commit | push
#   $2 dir              directory that git would run in
#   $3 targets_protected  push only: 1 when the refspec names master/main
check_git() {
    local kind=$1 target_dir=$2 targets_protected=${3:-0}
    local toplevel common repo branch on_protected=0

    target_dir=${target_dir/#\~/$HOME}
    [ -n "$target_dir" ] || target_dir=$PWD

    toplevel=$(git -C "$target_dir" rev-parse --show-toplevel 2>/dev/null) || toplevel=""
    # Not a repository, or a path this hook cannot resolve: nothing to protect.
    [ -n "$toplevel" ] || return 0

    # The one repository whose own AGENTS.md grants direct master commits.
    # Named by its main checkout: a linked worktree's toplevel is the worktree's
    # own directory (agents work in ../agent-system-<desc>), so the toplevel name
    # would treat every worktree of it as some other repository.
    common=$(git -C "$target_dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common=""
    case $common in
        */.git) repo=${common%/.git} ;;
        *) repo=$toplevel ;;
    esac
    case ${repo##*/} in
        mimikun.agent-system) return 0 ;;
    esac

    branch=$(git -C "$target_dir" symbolic-ref --quiet --short HEAD 2>/dev/null) || branch=""
    case $branch in
        master | main) on_protected=1 ;;
    esac

    if [ "$kind" = commit ] && [ "$on_protected" -eq 1 ]; then
        deny "Committing on $branch is blocked in this repository. rules/general.md: branch, commit, push, open a PR. Start with: git switch -c <name>"
    fi

    if [ "$kind" = push ] && { [ "$targets_protected" -eq 1 ] || [ "$on_protected" -eq 1 ]; }; then
        deny "Pushing to master/main is blocked in this repository. rules/general.md: push a feature branch and open a PR instead."
    fi
}

# ---- layer 1: parse --------------------------------------------------------

cd_dir=""

# Split into words, and turn every command separator into a `&` token. A
# newline ends a command just as `;` does: splitting with `read` stopped at the
# first one, so a push on the second line went through (2026-12-16).
# Separators inside quotes are text, not separators: a commit message that
# mentions `git push origin master` on its own line is still a commit. Quotes
# stay on the word for `unquote`.
# awk, not a bash loop: bash took 3 s to walk a 60 KB heredoc one character at
# a time, and every Bash call waits on this hook. Words come back separated by
# \037, which a command does not contain.
#
# The reader keeps a stack of contexts, because each one changes what a
# character means: '', $'', "", ${...}, $(...), backticks. Commands inside
# $(...) and backticks run, even inside "", so they are read as commands and
# bounded by `&`. A # starts a comment only where a word starts in command
# context. A quoted heredoc ('EOF', "EOF", \EOF) has a literal body and is
# skipped; an unquoted one expands $(...), so its body is read as commands.
# Each of these was a way past the guard (CodeRabbit, PR #3815).
#
# Fail closed. When the reader ends inside a context or a heredoc, it has
# misread the command. Then, or if awk fails, split the old way, where every
# separator counts even inside quotes. That split also breaks quoted words
# apart, so a `cd` or a `-C "a b"` path read from it cannot be trusted to say
# where a commit lands: any commit or push in such a command is denied outright.
# A false deny, never a false allow.
split_quoted() {
    printf '%s' "$command" | awk '
    { text = text (NR > 1 ? "\n" : "") $0 }
    function flush() { if (have) printf "%s\037", word; word = ""; have = 0 }
    function sep() { flush(); printf "&\037" }
    # $(...), backticks and ( ) run in a subshell: a cd inside does not
    # outlive them. &( and &) mark the scope; they also end a command.
    function enter(c) { flush(); printf "&(\037"; st[++d] = c }
    function leave() { flush(); printf "&)\037"; d-- }
    function add(c) { word = word c; have = 1 }
    # Command context: top level, $(...) and backticks.
    function cmd(t) { return t == "" || t == "(" || t == "`" }
    # Read a heredoc operator at k (the first <). Only a quoted delimiter is
    # remembered: an unquoted body expands $(...) and must be read as commands.
    function heredoc(   c, e, quoted) {
        flush(); k += 2; strip = 0
        if (substr(text, k, 1) == "-") { strip = 1; k++ }
        while (substr(text, k, 1) ~ /[ \t]/) k++
        delim = ""; quoted = 0
        while (k <= n) {
            c = substr(text, k, 1)
            if (c == "\047" || c == "\"") {
                e = index(substr(text, k + 1), c)
                if (!e) exit 1
                delim = delim substr(text, k + 1, e - 1); quoted = 1; k += e + 1
            }
            else if (c == "\\") { delim = delim substr(text, k + 1, 1); quoted = 1; k += 2 }
            else if (c ~ /[ \t\n;&|()<>]/) break
            else { delim = delim c; k++ }
        }
        k--
        if (quoted) {
            if (pending != "") exit 1
            pending = delim; pstrip = strip
        }
    }
    # At the newline after a quoted heredoc operator: jump past its body.
    function skip_body(   p, e, line, l) {
        p = k + 1
        while (p <= n) {
            e = index(substr(text, p), "\n")
            line = e ? substr(text, p, e - 1) : substr(text, p)
            l = line
            if (pstrip) sub(/^\t+/, "", l)
            if (l == pending) { k = p + length(line) - 1; pending = ""; return }
            if (!e) break
            p += e
        }
        exit 1
    }
    END {
        n = length(text); d = 0
        for (k = 1; k <= n; k++) {
            ch = substr(text, k, 1); nx = substr(text, k + 1, 1); t = d ? st[d] : ""
            if (escaped) { add(ch); escaped = 0; continue }
            if (t == "\047") { add(ch); if (ch == "\047") d--; continue }
            if (ch == "\\") { add(ch); escaped = 1; continue }
            # "A" marks $\047\047: only an apostrophe closes it.
            if (t == "A") { add(ch); if (ch == "\047") d--; continue }
            # Substitutions open everywhere but single quotes.
            if (ch == "$" && nx == "(") { enter("("); k++; continue }
            if (ch == "`") { if (t == "`") leave(); else enter("`"); continue }
            if (ch == "$" && nx == "{") { add("${"); st[++d] = "B"; k++; continue }
            if (t == "\"") { add(ch); if (ch == "\"") d--; continue }
            if (t == "B") {
                add(ch)
                if (ch == "}") d--
                else if (ch == "\047" || ch == "\"") st[++d] = ch
                continue
            }
            # Command context from here on.
            if (ch == "$" && nx == "\047") { add("$\047"); st[++d] = "A"; k++; continue }
            if (ch == "\047" || ch == "\"") { add(ch); st[++d] = ch; continue }
            # "P" is a ( ) subshell: its ) must not close an enclosing $(.
            if (ch == ")" && (t == "(" || t == "P")) { leave(); continue }
            if (ch == "(") { enter("P"); continue }
            if (ch == " " || ch == "\t") { flush(); continue }
            if (ch == "#" && !have) { while (k < n && substr(text, k + 1, 1) != "\n") k++; continue }
            if (ch == "<" && nx == "<" && substr(text, k + 2, 1) != "<" && substr(text, k - 1, 1) != "<") { heredoc(); continue }
            if (ch == "\n") { sep(); if (pending != "") skip_body(); continue }
            if (index(";&|)", ch)) { sep(); continue }
            add(ch)
        }
        flush()
        if (d || escaped || pending != "") exit 1
    }'
}

tokens=()
if split=$(split_quoted); then
    # `read -d`, not `mapfile -d`: mapfile -d needs bash 4.4.
    while IFS= read -r -d $'\037' token; do
        tokens+=("$token")
    done <<<"$split"
else
    flat=${command//$'\n'/ ; }
    read -r -a tokens <<<"${flat//[;&|]/ & }"
    saw_git=0
    for token in "${tokens[@]}"; do
        case $token in
            git) saw_git=1 ;;
            commit | push)
                [ "$saw_git" -eq 1 ] && deny "This command's quotes could not be read, so where its git $token runs is unknown. Run the git $token as a separate command with plain quoting."
                ;;
        esac
    done
fi

i=0
count=${#tokens[@]}
saved_dirs=()
while [ "$i" -lt "$count" ]; do
    token=${tokens[i]}
    i=$((i + 1))

    # A cd inside $(...), backticks or ( ) ends with them.
    case $token in
        '&(')
            saved_dirs+=("$cd_dir")
            continue
            ;;
        '&)')
            if [ "${#saved_dirs[@]}" -gt 0 ]; then
                cd_dir=${saved_dirs[${#saved_dirs[@]} - 1]}
                unset 'saved_dirs[${#saved_dirs[@]}-1]'
            fi
            continue
            ;;
    esac

    # `cd <dir>` moves where every later git in the command runs. The most recent
    # one wins: a shell does not forget the second `cd` because a first one ran.
    # Only where a command starts: `echo note cd /x` moves nothing, but
    # `{ cd /x;` and `then cd /x` do.
    is_command_start=0
    if [ "$i" -eq 1 ]; then
        is_command_start=1
    else
        case ${tokens[i - 2]} in
            '&'* | '{' | '!' | then | do | else | elif | if | while | until | time) is_command_start=1 ;;
        esac
    fi
    if [ "$token" = "cd" ] && [ "$i" -lt "$count" ] && [ "$is_command_start" -eq 1 ]; then
        new_dir=$(unquote "${tokens[i]}")
        case $new_dir in
            # `&` is a segment break, so `cd` had no argument at all. `cd -`
            # returns somewhere this hook cannot name; leave the last known
            # directory in place rather than invent one.
            '&'* | -*) ;;
            /* | '~'*) cd_dir=$new_dir ;;
            # A relative hop composes onto wherever the command already is.
            *) cd_dir=${cd_dir:+$cd_dir/}$new_dir ;;
        esac
        continue
    fi

    [ "$token" = "git" ] || continue

    # Per invocation: `git -C a commit; git commit` must not reuse a.
    dir_flag=""

    # Skip git's own options. These four take a separate argument.
    while [ "$i" -lt "$count" ]; do
        case ${tokens[i]} in
            -C | -c | --git-dir | --work-tree | --namespace)
                if [ "${tokens[i]}" = "-C" ] && [ $((i + 1)) -lt "$count" ]; then
                    dir_flag=$(unquote "${tokens[i + 1]}")
                fi
                i=$((i + 2))
                ;;
            --git-dir=* | --work-tree=*)
                i=$((i + 1))
                ;;
            -*)
                i=$((i + 1))
                ;;
            *)
                break
                ;;
        esac
    done

    [ "$i" -lt "$count" ] || break
    subcommand=${tokens[i]}
    i=$((i + 1))

    case $subcommand in
        commit)
            check_git commit "${dir_flag:-${cd_dir:-$hook_cwd}}"
            ;;
        push)
            # A push names its destination, so a protected target is visible
            # without asking git. Whole tokens only: feature-master-test is not
            # master.
            push_targets_protected=0
            while [ "$i" -lt "$count" ]; do
                case ${tokens[i]} in
                    '&'*) break ;;
                esac
                target=$(unquote "${tokens[i]}")
                case ${target##*:} in
                    master | main | refs/heads/master | refs/heads/main)
                        push_targets_protected=1
                        ;;
                esac
                i=$((i + 1))
            done
            check_git push "${dir_flag:-${cd_dir:-$hook_cwd}}" "$push_targets_protected"
            ;;
    esac
done

exit 0
