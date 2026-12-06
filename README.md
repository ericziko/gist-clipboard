# gist-clipboard

A PowerShell 7 module that uses a GitHub gist as a clipboard shared between your
machines:

- `Set-GistClipboard` posts the system clipboard to the gist.
- `Get-GistClipboard` copies the gist back into the system clipboard.

It runs on macOS, Windows and Linux.

## Requirements

- PowerShell 7.
- To post (`Set-GistClipboard`, `gcopy`): the GitHub CLI, [`gh`](https://cli.github.com),
  logged in with `gh auth login`. Posting goes through `gh`, so the module stores no
  token of its own. The login needs the `gist` scope, which `gh auth login` grants by
  default: check with `gh auth status`, add it with `gh auth refresh -s gist`.
- To read (`Get-GistClipboard`, `gpaste`): neither `gh` nor a login, only HTTPS access
  to `api.github.com`, plus `gist.githubusercontent.com` for files over 1 MB. Anyone
  with a secret gist's ID can read it. GitHub allows 60 such reads an hour from one
  address; to raise that, set `GH_TOKEN` (or `GITHUB_TOKEN`) to a GitHub token.
- On Linux, a graphical session with `xclip` (X11) or `wl-clipboard` (Wayland). On
  macOS the module uses the built-in `pbcopy` and `pbpaste`, and on Windows the Windows
  clipboard, so they need nothing extra.

## Setup

1. Create a gist with a single file. This creates a secret gist and prints its URL:

   ```powershell
   'placeholder' | gh gist create --filename clipboard.txt -
   ```

2. On every machine, set the `GIST_CLIPBOARD_ID` environment variable to the gist's ID
   or URL, and import the module. Adding both lines to your PowerShell profile
   (`code $PROFILE`, or any editor) makes them permanent:

   ```powershell
   $env:GIST_CLIPBOARD_ID = 'https://gist.github.com/<you>/<gist id>'
   Import-Module <path to this repo>/src/PowerShell/GistClipboard
   ```

   To import it by name instead, copy the `src/PowerShell/GistClipboard` folder into
   one of the folders listed in `$env:PSModulePath`.

> **A secret gist is not private.** Anyone who has its URL can read it, and every
> `Set-GistClipboard` adds a revision to the gist's history. Don't send passwords or
> other secrets through it.

## Usage

Copy something on one machine, then:

```powershell
Set-GistClipboard
```

On the other machine:

```powershell
Get-GistClipboard
```

Both commands work only with a gist that has exactly one file, so they know which file
to read and replace. `Set-GistClipboard` refuses an empty or blank clipboard, because
GitHub does not accept blank files.

Where there is no usable clipboard, such as in an SSH session:

| Command | What it does |
| --- | --- |
| `Set-GistClipboard -Value 'some text'` | Posts the given text instead of the clipboard. |
| `Get-Content notes.txt \| Set-GistClipboard` | Posts piped text, one line per pipeline item. |
| `Get-GistClipboard -PassThru` | Also outputs the gist's text; a failed clipboard write becomes a warning. |

`Set-GistClipboard -WhatIf` shows what would change without posting anything. Run
`Get-Help Set-GistClipboard -Full` (or `Get-GistClipboard`) for the details.

## zsh commands

On macOS and Linux, `src/zsh/gist-clipboard.zsh` adds two zsh commands that work like
`pbcopy` and `pbpaste`, so you never have to open PowerShell. Add these lines to
`~/.zshrc` (no PowerShell profile needed):

```zsh
export GIST_CLIPBOARD_ID='https://gist.github.com/<you>/<gist id>'
source <path to this repo>/src/zsh/gist-clipboard.zsh
```

| Command | What it does |
| --- | --- |
| `gcopy` | Posts the system clipboard to the gist. |
| `some-command \| gcopy` | Posts piped text, exactly as piped. |
| `gcopy some text` | Posts the arguments, joined by spaces. Put `--` before text that starts with `-`. |
| `gpaste` | Copies the gist's text to the system clipboard. |
| `gpaste \| some-command` | Also prints the text, for the next command. |
| `gpaste -p` | Also prints the text to the terminal. |

Where there is no clipboard, as over SSH to a Linux machine, `gpaste` prints the text,
and `gcopy` needs the text piped in or as arguments. Each command starts PowerShell, so
it takes about a second. `gcopy --help` shows the list above.

## Development

Install the test and lint modules once:

```powershell
Install-PSResource -Name Pester, PSScriptAnalyzer -Scope CurrentUser
```

Then, from the repository root:

```powershell
Invoke-Pester -Path src/PowerShell/tests -Output Detailed
Invoke-ScriptAnalyzer -Path src/PowerShell -Recurse
zsh -n src/zsh/gist-clipboard.zsh
```

Most tests replace the clipboard and GitHub with mocks. The rest run real processes
against stand-in shell scripts, or real HTTP requests against a local stand-in for
GitHub, which the `GIST_CLIPBOARD_API_URL` environment variable points
`Get-GistClipboard` at. Those are skipped on Windows, and the clipboard and zsh ones run
only on Linux.
