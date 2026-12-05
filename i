#!/usr/bin/env bash
set -euo pipefail

# Короткая точка входа: ставит rns / remna-ssh на Mac / Linux (и запускает мастер),
# либо устанавливает Remna Node Setup напрямую на VPS с Ubuntu или Debian (под root).
# Для Windows PowerShell используйте i.ps1.
REPO_URL='https://github.com/AiGenik/remna-node-setup/raw/HEAD/install.sh'

_i_ensure_path() {
    local bin_dir=$1 rc='' line="export PATH=\"\$HOME/.local/bin:\$PATH\""
    case ":${PATH-}:" in
        *":$bin_dir:"*) return 0 ;;
    esac
    if [[ -n ${ZSH_VERSION:-} || ${SHELL:-} == *zsh || $(uname -s) == Darwin ]]; then
        rc="$HOME/.zshrc"
    elif [[ -f $HOME/.bashrc ]]; then
        rc="$HOME/.bashrc"
    else
        rc="$HOME/.profile"
    fi
    if [[ ! -f $rc ]] || ! grep -Fxq "$line" "$rc" 2>/dev/null; then
        printf '\n# Remna Node Setup (remna-ssh / rns)\n%s\n' "$line" >> "$rc" || return 1
    fi
    export PATH="$bin_dir:$PATH"
}

main() (
    local tmp arg mode=auto
    local -a launch=()
    for arg in "$@"; do
        case "$arg" in
            --client|--panel|-p|--port|--bootstrap) mode=client ;;
        esac
    done
    if [[ $mode == auto ]]; then
        if [[ $(uname -s) != Linux || ${EUID:-$(id -u)} -ne 0 ]]; then
            mode=client
        else
            mode=server
        fi
    fi

    tmp=$(mktemp)
    trap 'rm -f -- "$tmp"' EXIT
    curl -fsSL --proto '=https' --connect-timeout 10 --max-time 60 "$REPO_URL" -o "$tmp"

    if [[ $mode == client ]]; then
        bash "$tmp" --client
        _i_ensure_path "$HOME/.local/bin"
        launch=("$HOME/.local/bin/remna-ssh" "$@")
    else
        launch=(bash "$tmp" "$@")
    fi
    if [[ ! -t 0 ]] && ( : </dev/tty ) 2>/dev/null; then
        "${launch[@]}" </dev/tty
    else
        "${launch[@]}"
    fi
)

main "$@"
