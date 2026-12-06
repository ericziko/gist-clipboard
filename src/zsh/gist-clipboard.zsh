# gist-clipboard.zsh: zsh commands for the GistClipboard PowerShell module.
#
# Source it from ~/.zshrc. It finds the module relative to its own location, so it works
# from a clone of the repository, or through a symlink to this file:
#
#   export GIST_CLIPBOARD_ID='https://gist.github.com/<you>/<gist id>'
#   source <path to the gist-clipboard repo>/src/zsh/gist-clipboard.zsh
#
# The commands follow the macOS pbcopy and pbpaste conventions:
#
#   gcopy              post the system clipboard to the gist
#   cmd | gcopy        post piped text, exactly as piped
#   gcopy some text    post the arguments, joined by spaces
#   gpaste             copy the gist's text to the system clipboard
#   gpaste | cmd       also print the text, for the next command
#   gpaste -p          also print the text to the terminal
#
# Where there is no clipboard (Linux without DISPLAY or WAYLAND_DISPLAY, as over SSH),
# gpaste prints the text instead, and gcopy needs the text piped in or as arguments.
#
# Needs PowerShell 7 (pwsh). gcopy also needs the GitHub CLI (gh), logged in; gpaste
# reads the gist straight from GitHub and needs neither. To use the module from another
# folder, set GIST_CLIPBOARD_MODULE to it.

typeset -g _GIST_CLIPBOARD_DEFAULT_MODULE=${${(%):-%x}:A:h:h}/PowerShell/GistClipboard

# Runs one GistClipboard action in PowerShell. Values travel in environment variables and
# piped text on standard input, so nothing is ever quoted into PowerShell code.
typeset -g _GIST_CLIPBOARD_POWERSHELL='
$ErrorActionPreference = "Stop"
try {
    Import-Module $env:GIST_CLIPBOARD_MODULE_PATH
    switch ($env:GIST_CLIPBOARD_ACTION) {
        "copy-clipboard" { Set-GistClipboard }
        "copy-stdin"     { Set-GistClipboard -Value ([Console]::In.ReadToEnd()) }
        "paste"          { Get-GistClipboard }
        "paste-print"    { [Console]::Out.Write((Get-GistClipboard -PassThru)) }
        "print"          { [Console]::Out.Write((Get-GistClipboard -PassThru -WarningAction SilentlyContinue)) }
    }
}
catch {
    [Console]::Error.WriteLine("gist-clipboard: " + $_.Exception.Message)
    exit 1
}'

_gist_clipboard_run() {
    emulate -L zsh
    local module=${GIST_CLIPBOARD_MODULE:-$_GIST_CLIPBOARD_DEFAULT_MODULE}

    if [[ -z $GIST_CLIPBOARD_ID ]]; then
        print -u2 -r -- "gist-clipboard: GIST_CLIPBOARD_ID is not set. Add this line to ~/.zshrc: export GIST_CLIPBOARD_ID='https://gist.github.com/<you>/<gist id>'"
        return 2
    fi
    if (( ! $+commands[pwsh] )); then
        print -u2 -r -- "gist-clipboard: PowerShell 7 (pwsh) was not found on PATH. Install it: https://learn.microsoft.com/powershell/scripting/install/installing-powershell"
        return 127
    fi
    if [[ ! -f $module/GistClipboard.psd1 ]]; then
        print -u2 -r -- "gist-clipboard: the GistClipboard module is not in $module. Set GIST_CLIPBOARD_MODULE to its folder."
        return 2
    fi

    # GIST_CLIPBOARD_ID is passed explicitly, so it works even if ~/.zshrc does not export it.
    GIST_CLIPBOARD_ID=$GIST_CLIPBOARD_ID GIST_CLIPBOARD_MODULE_PATH=$module GIST_CLIPBOARD_ACTION=$1 \
        pwsh -NoProfile -NoLogo -NonInteractive -Command $_GIST_CLIPBOARD_POWERSHELL
}

# True where there is a system clipboard to use.
_gist_clipboard_has_clipboard() {
    [[ $OSTYPE == darwin* || -n $DISPLAY || -n $WAYLAND_DISPLAY ]]
}

_gist_clipboard_usage() {
    print -r -- 'Share a clipboard between machines through a GitHub gist (GIST_CLIPBOARD_ID).

  gcopy              post the system clipboard to the gist
  cmd | gcopy        post piped text, exactly as piped
  gcopy some text    post the arguments, joined by spaces (use -- before text starting with -)
  gpaste             copy the gist'\''s text to the system clipboard
  gpaste | cmd       also print the text, for the next command
  gpaste -p          also print the text to the terminal

Without a clipboard (Linux without DISPLAY or WAYLAND_DISPLAY), gpaste prints the
text, and gcopy needs it piped in or as arguments.'
}

gcopy() {
    emulate -L zsh
    case $1 in
        (-h|--help) _gist_clipboard_usage; return 0 ;;
        (--) shift ;;
    esac

    if (( $# )); then
        print -rn -- "$*" | _gist_clipboard_run copy-stdin
    elif [[ ! -t 0 ]]; then
        _gist_clipboard_run copy-stdin
    elif _gist_clipboard_has_clipboard; then
        _gist_clipboard_run copy-clipboard
    else
        print -u2 -r -- 'gcopy: there is no clipboard here (neither DISPLAY nor WAYLAND_DISPLAY is set). Pipe the text in, or pass it as arguments.'
        return 2
    fi
}

gpaste() {
    emulate -L zsh
    local print_text=0
    while (( $# )); do
        case $1 in
            (-h|--help) _gist_clipboard_usage; return 0 ;;
            (-p|--print) print_text=1 ;;
            (*) print -u2 -r -- "gpaste: unknown argument '$1' (see gpaste --help)"; return 2 ;;
        esac
        shift
    done

    if ! _gist_clipboard_has_clipboard; then
        _gist_clipboard_run print
    elif (( print_text )) || [[ ! -t 1 ]]; then
        _gist_clipboard_run paste-print
    else
        _gist_clipboard_run paste
    fi
}
