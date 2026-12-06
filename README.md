# gist-clipboard

A PowerShell 7 module that uses a GitHub gist as a clipboard shared between your
machines:

- `Set-GistClipboard` posts the system clipboard to the gist.
- `Get-GistClipboard` copies the gist back into the system clipboard.

It runs on macOS, Windows and Linux.

## Requirements

- PowerShell 7.
- The GitHub CLI, [`gh`](https://cli.github.com), logged in with `gh auth login`. The
  module makes every GitHub request through `gh`, so it stores no token of its own.
  The login needs the `gist` scope, which `gh auth login` grants by default: check with
  `gh auth status`, add it with `gh auth refresh -s gist`.
- On Linux, `xclip` and a graphical session. PowerShell's clipboard commands use
  `xclip` there; on macOS they use `pbcopy` and `pbpaste`, and Windows needs nothing
  extra.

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

## Development

Install the test and lint modules once:

```powershell
Install-PSResource -Name Pester, PSScriptAnalyzer -Scope CurrentUser
```

Then, from the repository root:

```powershell
Invoke-Pester -Path src/PowerShell/tests -Output Detailed
Invoke-ScriptAnalyzer -Path src/PowerShell -Recurse
```

The tests replace the clipboard and GitHub with mocks. The `Invoke-GhApi` tests run
the real process handling against a stand-in `gh` shell script, so they are skipped on
Windows.
