
# ---------------------------------------------------------------------------
# Pigeon: terminal-native agent.
#
# Appended to Ghostty's zsh shell integration at app build time. A command
# line whose first word is not a command is natural language: the whole
# line goes to the built-in agent, whose answer streams straight into the
# terminal. Real commands are untouched.
#
# The line is claimed when the user presses Enter — before zsh parses it —
# by wrapping the accept-line widget. Parsing a sentence as shell syntax
# goes wrong in ways the user never sees coming: "这条报错什么意思?" is a
# glob with no matches (zsh errors out, the agent never hears it),
# "列出文件 > 结果" writes the answer into a file named 结果, "what's this"
# opens a quote> continuation, ";" and "|" split the sentence, $(…) runs.
# command_not_found_handler stays as the fallback for when the Enter hook
# isn't in place (another plugin replaced accept-line, accept-and-hold, …):
# it only sees what survived parsing, as before.
# ---------------------------------------------------------------------------
if [[ -n "$PIGEON_AGENT_PORT" ]]; then
    # --- which lines are for the agent -------------------------------------
    # One predicate decides, for the Enter hook and for the highlighting
    # below. Only lines zsh would have handed to command_not_found_handler
    # qualify, and when in doubt the line runs as a command, exactly as
    # before: a command wrongly sent to the model is worse than a sentence
    # wrongly run.

    # A single short ASCII token ("gti", "sl") is a mistyped command, not a
    # question: zsh reports it as usual. Anything with a space or with
    # non-ASCII text is a sentence — Chinese needs no spaces to be one
    # ("3000端口是啥" must reach the agent, "gti" must not).
    _pigeon_is_typo() {
        [[ "$1" != *[[:space:]]* && ${#1} -le 12 && "$1" =~ '^[a-zA-Z0-9._-]+$' ]]
    }

    # On success $REPLY is the line without surrounding whitespace.
    _pigeon_line_is_prose() {
        # The user's options, read before emulate resets them locally.
        local autocd=0
        [[ -o auto_cd ]] && autocd=1
        builtin emulate -L zsh -o extended_glob
        # A fresh command line only: not a quote>/for> continuation (the
        # earlier lines are already parsed), not vared.
        [[ $CONTEXT == start && -z $PREBUFFER ]] || return 1
        local line=${${BUFFER##[[:space:]]#}%%[[:space:]]#}
        [[ -n $line ]] || return 1
        # Shell syntax or an expansion first: ( subshell, { group, [[ test,
        # ! negation, redirections, $VAR, `cmd`, ~user, a quoted or escaped
        # command name ('ls', \rm), ./script, ../x, -…, %job (fg), ^old^new
        # (quick history substitution).
        [[ $line == [\(\{\[\!\<\>\|\&\;\#\$\`\~\'\"\\=./%^-]* ]] && return 1
        # (z) splits like the parser. Into an array: a one-word line
        # nested as ${${(z)line}[1]} collapses to a scalar and [1] would
        # be its first character ("docker-compose" → "d").
        local -a words=(${(z)line})
        local first=$words[1]
        [[ -n $first ]] || return 1
        # A path (zsh runs it or reports it itself) or a FOO=1 prefix.
        [[ $first == */* || $first == *=* ]] && return 1
        # A function definition: name() { … }, also pasted over lines.
        [[ $words[2] == '()' || ( $words[2] == '(' && $words[3] == ')' ) ]] && return 1
        # Commands, aliases, functions, builtins, reserved words.
        whence -w -- "$first" >/dev/null 2>&1 && return 1
        # Suffix aliases: with `alias -s md=vim`, "notes.md" opens it.
        [[ $first == ?*.?* ]] && (( ${+saliases[${first##*.}]} )) && return 1
        # auto_cd: a directory name is a cd.
        (( autocd )) && [[ -d ${(Q)first} ]] && return 1
        _pigeon_is_typo "$line" && return 1
        REPLY=$line
        return 0
    }

    # --- prose-aware syntax highlighting -----------------------------------
    # zsh-syntax-highlighting paints any line whose first word isn't a
    # command as an error — but in Pigeon such lines are valid input (they
    # go to the agent). Mute its main highlighter exactly when the line
    # would go to the agent: real commands keep full highlighting, a short
    # ASCII token (likely a typo'd command) keeps its red, prose gets no
    # paint at all.
    _pigeon_install_prose_highlighting() {
        (( $+functions[_zsh_highlight] )) || return 0
        (( $+functions[_pigeon_orig_main_predicate] )) && return 0
        if (( $+functions[_zsh_highlight_highlighter_main_predicate] )); then
            functions -c _zsh_highlight_highlighter_main_predicate _pigeon_orig_main_predicate
        fi
        _zsh_highlight_highlighter_main_predicate() {
            local REPLY  # the predicate's result; the user's $REPLY stays
            _pigeon_line_is_prose && return 1
            if (( $+functions[_pigeon_orig_main_predicate] )); then
                _pigeon_orig_main_predicate
            else
                return 0
            fi
        }
    }

    # --- Enter: claim the line before zsh parses it ------------------------
    # The line is accepted as an *empty* command line, so zsh parses and
    # runs nothing; what the user typed stays on screen as PREDISPLAY (a
    # rewritten BUFFER would be redrawn over it). History gets the line as
    # typed. The agent runs from the first precmd hook, where the terminal
    # is back in normal mode (Ctrl+C, the y/N read from /dev/tty) — inside
    # the widget it would still be in zle's raw mode.
    _pigeon_accept_line() {
        local REPLY  # the predicate's result; the user's $REPLY stays
        if _pigeon_line_is_prose; then
            # A leading space keeps the line out of history, as
            # hist_ignore_space does for commands.
            if [[ ! ( -o hist_ignore_space && $BUFFER == [[:space:]]* ) ]]; then
                print -sr -- "$BUFFER"
            fi
            typeset -g _pigeon_pending_prompt="$REPLY"
            PREDISPLAY="$PREDISPLAY$BUFFER"
            POSTDISPLAY=''
            BUFFER=''
            region_highlight=()
        fi
        builtin zle _pigeon_orig_accept_line -N$_pigeon_orig_accept_line_flag -- "$@"
    }

    # Wrap whatever accept-line is by now (zsh-syntax-highlighting and
    # zsh-autosuggestions wrap it too), the way Ghostty's integration
    # wraps zle-line-init: a user widget is called without -w so its own
    # $WIDGET survives, a builtin with it.
    _pigeon_install_accept_line() {
        [[ $widgets[accept-line] == user:_pigeon_accept_line ]] && return 0
        typeset -g _pigeon_orig_accept_line_flag=w
        [[ $widgets[accept-line] == user:* ]] && _pigeon_orig_accept_line_flag=
        builtin zle -A accept-line _pigeon_orig_accept_line
        builtin zle -N accept-line _pigeon_accept_line
    }

    # Runs first among the precmd hooks, so the agent's answer comes
    # before everything that belongs to the next prompt (Ghostty's
    # end-of-command and prompt marks among them).
    _pigeon_run_pending_prompt() {
        [[ -n "${_pigeon_pending_prompt-}" ]] || return 0
        local prompt="$_pigeon_pending_prompt"
        _pigeon_pending_prompt=''
        # The line never ran as a command, so zsh called no preexec hooks;
        # call them as it would have. Ghostty's marks the start of command
        # output (OSC 133;C: the shell counts as running something, so
        # closing the tab asks first) and titles the tab with the line.
        local hook
        if (( $+functions[preexec] )); then
            preexec "$prompt" "$prompt" "$prompt"
        fi
        for hook in $preexec_functions; do
            (( $+functions[$hook] )) && "$hook" "$prompt" "$prompt" "$prompt"
        done
        # In a subshell: a foreground job killed by Ctrl+C makes zsh abort
        # the rest of the precmd hooks, Ghostty's end-of-command and
        # prompt marks among them (the shell would look busy until the
        # next command). The subshell takes the interrupt and exits.
        ( _pigeon_ask "$prompt" )
    }

    # Installed from the first precmd, after the user's plugins loaded,
    # whatever the sourcing order.
    _pigeon_install() {
        add-zsh-hook -d precmd _pigeon_install
        _pigeon_install_prose_highlighting
        _pigeon_install_accept_line
        precmd_functions=(_pigeon_run_pending_prompt ${precmd_functions:#_pigeon_run_pending_prompt})
    }
    autoload -Uz add-zsh-hook
    add-zsh-hook precmd _pigeon_install

    # --- loading spinner ---------------------------------------------------
    # Model latency means 1-3 s of dead air after enter (and again after
    # each tool round). Animate a dim spinner on /dev/tty whenever we're
    # waiting on the stream; it never touches the stream itself, so
    # nothing pollutes the captured output. The 0.15 s initial delay
    # keeps it invisible during rapid line bursts.
    _pigeon_spin_loop() {
        local -a frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
        local i=1
        command sleep 0.15
        while :; do
            print -n -- $'\r\e[2m'"${frames[i]}"$'\e[0m' > /dev/tty
            (( i = i % $#frames + 1 ))
            command sleep 0.08
        done
    }
    # The spinner replaces the cursor: hide it while streaming (the
    # blinking block next to the animation reads as noise), restore it
    # whenever the user needs to type or the stream ends.
    _pigeon_spinner_start() {
        print -n -- $'\e[?25l' > /dev/tty
        _pigeon_spin_loop &!
        typeset -g _pigeon_spinner_pid=$!
    }
    _pigeon_spinner_stop() {
        [[ -n "${_pigeon_spinner_pid:-}" ]] || return 0
        kill "$_pigeon_spinner_pid" 2>/dev/null
        _pigeon_spinner_pid=""
        print -n -- $'\r\e[2K' > /dev/tty
    }
    _pigeon_stream_cleanup() {
        _pigeon_spinner_stop
        print -n -- $'\e[?25h' > /dev/tty
    }

    # --- the agent call ----------------------------------------------------
    _pigeon_ask() {
        local prompt="$1"

        # Read the stream line by line: mutating tool calls arrive as a
        # sentinel line (SOH-framed) that pauses the agent until we POST
        # the user's y/N back to /confirm. Everything else prints as-is.
        # (Output is line-buffered anyway — the app renders markdown per
        # line — so line-wise reading costs nothing.)
        local confirm_prefix=$'\1PIGEON_CONFIRM\1'
        local line payload confirm_id display answer
        setopt localoptions no_notify no_monitor localtraps
        trap '_pigeon_stream_cleanup' EXIT INT TERM
        # Ctrl+Z does nothing while the answer streams; Ctrl+C cancels.
        # The agent runs from a precmd hook, not as a job, so there is
        # nothing to suspend: a stopped curl would leave the shell waiting
        # on it forever. An ignored signal stays ignored in the children.
        trap '' TSTP
        _pigeon_spinner_start
        # The prompt goes in on stdin: as an argument, curl would read a
        # line starting with @ ("@config.json 是干嘛的") as a file to upload.
        print -rn -- "$prompt" \
        | command curl -sN --max-time 600 \
            -X POST "http://127.0.0.1:${PIGEON_AGENT_PORT}/ask" \
            -H "Content-Type: text/plain; charset=utf-8" \
            -H "Authorization: Bearer ${PIGEON_AGENT_TOKEN}" \
            -H "X-Pigeon-Cwd: $PWD" \
            -H "X-Pigeon-Surface: ${PIGEON_SURFACE_ID:-}" \
            --data-binary @- \
        | while IFS= read -r line || [[ -n "$line" ]]; do
            _pigeon_spinner_stop
            if [[ "$line" == "${confirm_prefix}"* ]]; then
                payload="${line#${confirm_prefix}}"
                confirm_id="${payload%%$'\1'*}"
                display="${payload#*$'\1'}"
                answer=n
                # -r: the message is the model's text; print would turn a
                # literal \r or \e in it into real control characters.
                print -rn -- $'\e[?25h\e[33m'"⚠ ${display} — allow? [y/N] "$'\e[0m' > /dev/tty
                read -q answer < /dev/tty || answer=n
                print -n -- $'\n\e[?25l' > /dev/tty
                command curl -s -o /dev/null --max-time 10 \
                    -X POST "http://127.0.0.1:${PIGEON_AGENT_PORT}/confirm" \
                    -H "Content-Type: application/json" \
                    -H "Authorization: Bearer ${PIGEON_AGENT_TOKEN}" \
                    --data-binary "{\"id\":\"${confirm_id}\",\"allow\":$([[ "$answer" == [yY] ]] && print -n true || print -n false)}"
            else
                print -r -- "$line"
            fi
            # Waiting again: next tokens may be a model round away.
            _pigeon_spinner_start
        done
        _pigeon_stream_cleanup
        return 0
    }

    # Fallback: lines the Enter hook didn't claim but whose first word
    # turned out not to be a command, reconstructed from the parsed words.
    command_not_found_handler() {
        if _pigeon_is_typo "$*"; then
            print -ru2 -- "zsh: command not found: $1"
            return 127
        fi
        _pigeon_ask "$*"
    }
fi

# ---------------------------------------------------------------------------
# Codex without its shared background server (setting "Run Codex without
# its background server", on by default; SurfaceView sets the variable).
#
# Codex (0.177, `daemon_auto_start`) runs interactive sessions in one
# app-server daemon that the first Codex TUI starts and that outlives it.
# The daemon runs hooks with its own environment: the PIGEON_* variables of
# whatever tab happened to start it, maybe days ago, in a Pigeon that has
# since quit. Every Codex session's activity then goes to that tab, or to
# a dead port — never to the tab Codex runs in. Without the daemon, Codex
# runs in the tab's own process tree and its hooks report here.
#
# Only invocations that would attach to the daemon get --no-daemon: the TUI
# (with or without a prompt) and resume/fork/agents. Everything else —
# exec, review, queue (which needs the daemon), --remote, login, … — runs
# exactly as typed. `command codex` bypasses this; a codex function of the
# user's own (.zshrc runs after this) replaces it.
# ---------------------------------------------------------------------------
if [[ $PIGEON_CODEX_NO_DAEMON == 1 ]]; then
    # Status 0: this invocation starts an interactive session.
    _pigeon_codex_attaches() {
        builtin emulate -L zsh
        local arg
        local -i value=0
        for arg in "$@"; do
            if (( value )); then
                value=0
                continue
            fi
            case $arg in
                # Already decided by the user, or not the local daemon.
                --no-daemon|--remote|--remote=*) return 1 ;;
                # Everything after -- is the prompt.
                --) return 0 ;;
                # Images take any number of values, then the prompt: the TUI.
                -i|--image|--image=*) return 0 ;;
                # Options whose value is the next word.
                -c|--config|--enable|--disable|--remote-auth-token-env|--env|\
                -m|--model|--local-provider|-p|--profile|-s|--sandbox|\
                -C|--cd|--add-dir|-a|--ask-for-approval)
                    value=1 ;;
                # Flags, and options with their value attached (-mo3, --model=o3).
                -*) ;;
                resume|fork|agents) return 0 ;;
                exec|e|review|login|logout|mcp|mcp-server|plugin|app-server|\
                remote-control|app|completion|update|doctor|sandbox|debug|\
                queue|archive|delete|unarchive|migrate-rollouts|migrate-nfs-db|\
                exec-server|features|help|apply|cloud)
                    return 1 ;;
                # The first other word is the prompt.
                *) return 0 ;;
            esac
        done
        return 0
    }

    # `function name` form: an alias of the same name (alias codex='codex
    # --yolo') must not expand inside the definition.
    function codex {
        if _pigeon_codex_attaches "$@"; then
            command codex --no-daemon "$@"
        else
            command codex "$@"
        fi
    }
fi
