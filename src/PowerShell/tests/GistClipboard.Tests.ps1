[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares BeforeAll variables with the blocks that run after it.')]
param()

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../GistClipboard/GistClipboard.psd1') -Force
    $savedGistId = $env:GIST_CLIPBOARD_ID

    # Builds the JSON that 'gh api gists/<id>' returns, reduced to the fields the module reads.
    function ConvertTo-GistJson {
        param(
            [Parameter(Mandatory)]
            [System.Collections.IDictionary] $Files,
            [switch] $Truncated
        )
        $fileObjects = [ordered]@{}
        foreach ($name in $Files.Keys) {
            $fileObjects[$name] = [ordered]@{
                filename  = $name
                content   = $Files[$name]
                truncated = [bool]$Truncated
                raw_url   = "https://gist.githubusercontent.com/someone/abc123/raw/0123/$name"
            }
        }
        [ordered]@{ id = 'abc123'; files = $fileObjects } | ConvertTo-Json -Depth 5
    }

    # Accented, CJK and emoji characters (escaped to keep this file ASCII), CRLF, quotes, a tab and a backslash.
    $sampleText = "h`u{E9}llo `u{2013} `u{65E5}`u{672C}`u{8A9E} `u{1F389}`r`nline 2 with `"quotes`", a tab`tand a backslash \"
}

AfterAll {
    $env:GIST_CLIPBOARD_ID = $savedGistId
    Remove-Module GistClipboard -ErrorAction SilentlyContinue
}

Describe 'Get-GistClipboardId' {
    It 'reads <Value> as gist ID abc123def' -TestCases @(
        @{ Value = 'abc123def' }
        @{ Value = '  abc123def  ' }
        @{ Value = 'https://gist.github.com/someone/abc123def' }
        @{ Value = 'https://gist.github.com/abc123def/' }
        @{ Value = 'https://gist.github.com/abc123def.git' }
        @{ Value = 'https://gist.github.com/someone/abc123def#file-clipboard-txt' }
        @{ Value = 'https://gist.github.com/someone/abc123def?tab=readme' }
    ) {
        $env:GIST_CLIPBOARD_ID = $Value
        InModuleScope GistClipboard { Get-GistClipboardId } | Should -Be 'abc123def'
    }

    It 'explains how to set the variable when it is missing' {
        $env:GIST_CLIPBOARD_ID = $null
        { InModuleScope GistClipboard { Get-GistClipboardId } } | Should -Throw '*GIST_CLIPBOARD_ID environment variable is not set*'
    }

    It 'rejects <Value>, which names no gist' -TestCases @(
        @{ Value = 'not-a-gist' }
        @{ Value = 'https://gist.githubusercontent.com/someone/abc123def/raw/0123/clipboard.txt' }
    ) {
        $env:GIST_CLIPBOARD_ID = $Value
        { InModuleScope GistClipboard { Get-GistClipboardId } } | Should -Throw '*neither a gist ID nor a gist URL*'
    }
}

Describe 'Set-GistClipboard' {
    BeforeEach {
        $env:GIST_CLIPBOARD_ID = 'abc123'
        Mock -ModuleName GistClipboard Get-Clipboard { $sampleText }
        Mock -ModuleName GistClipboard Invoke-GhApi { ConvertTo-GistJson -Files @{ 'notes.md' = 'old text' } } -ParameterFilter { $Method -ne 'PATCH' }
        Mock -ModuleName GistClipboard Invoke-GhApi { '{}' } -ParameterFilter { $Method -eq 'PATCH' }
    }

    It 'replaces the gist file with the clipboard text, unchanged' {
        Set-GistClipboard | Should -BeNullOrEmpty

        Should -Invoke Invoke-GhApi -ModuleName GistClipboard -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'PATCH' -and $Endpoint -eq 'gists/abc123' -and
            ($Body | ConvertFrom-Json).files.'notes.md'.content -ceq $sampleText
        }
        Should -Invoke Get-Clipboard -ModuleName GistClipboard -Times 1 -Exactly -ParameterFilter { $Raw }
    }

    It 'posts -Value instead of the clipboard' {
        Set-GistClipboard -Value 'given text'

        Should -Invoke Get-Clipboard -ModuleName GistClipboard -Times 0
        Should -Invoke Invoke-GhApi -ModuleName GistClipboard -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'PATCH' -and ($Body | ConvertFrom-Json).files.'notes.md'.content -ceq 'given text'
        }
    }

    It 'joins pipeline lines with the platform newline' {
        'first', 'second' | Set-GistClipboard

        $expected = "first$([Environment]::NewLine)second"
        Should -Invoke Invoke-GhApi -ModuleName GistClipboard -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'PATCH' -and ($Body | ConvertFrom-Json).files.'notes.md'.content -ceq $expected
        }
    }

    It 'refuses a clipboard holding <Description> without calling GitHub' -TestCases @(
        @{ Description = 'nothing'; Clipboard = $null }
        @{ Description = 'only whitespace'; Clipboard = " `r`n`t " }
    ) {
        Mock -ModuleName GistClipboard Get-Clipboard { $Clipboard }

        { Set-GistClipboard } | Should -Throw '*There is no text to post*'
        Should -Invoke Invoke-GhApi -ModuleName GistClipboard -Times 0
    }

    It 'refuses an explicitly empty -Value' {
        { Set-GistClipboard -Value '' } | Should -Throw '*There is no text to post*'
        Should -Invoke Get-Clipboard -ModuleName GistClipboard -Times 0
    }

    It 'refuses a gist with more than one file' {
        Mock -ModuleName GistClipboard Invoke-GhApi {
            ConvertTo-GistJson -Files ([ordered]@{ 'a.txt' = 'a'; 'b.txt' = 'b' })
        } -ParameterFilter { $Method -ne 'PATCH' }

        { Set-GistClipboard } | Should -Throw '*has 2 files (a.txt, b.txt)*exactly one file*'
        Should -Invoke Invoke-GhApi -ModuleName GistClipboard -Times 0 -ParameterFilter { $Method -eq 'PATCH' }
    }

    It 'changes nothing with -WhatIf' {
        Set-GistClipboard -WhatIf

        Should -Invoke Invoke-GhApi -ModuleName GistClipboard -Times 0 -ParameterFilter { $Method -eq 'PATCH' }
    }

    It 'stops before reading the clipboard when GIST_CLIPBOARD_ID is missing' {
        $env:GIST_CLIPBOARD_ID = $null

        { Set-GistClipboard } | Should -Throw '*GIST_CLIPBOARD_ID*'
        Should -Invoke Get-Clipboard -ModuleName GistClipboard -Times 0
        Should -Invoke Invoke-GhApi -ModuleName GistClipboard -Times 0
    }
}

Describe 'Get-GistClipboard' {
    BeforeEach {
        $env:GIST_CLIPBOARD_ID = 'abc123'
        $clipboard = @{ Text = 'stale clipboard text' }
        Mock -ModuleName GistClipboard Set-Clipboard { $clipboard.Text = $Value -join '' }
        Mock -ModuleName GistClipboard Get-Clipboard { $clipboard.Text }
        Mock -ModuleName GistClipboard Invoke-GhApi { ConvertTo-GistJson -Files @{ 'clipboard.txt' = $sampleText } }
    }

    It 'puts the gist text on the clipboard, unchanged, and outputs nothing' {
        Get-GistClipboard | Should -BeNullOrEmpty

        $clipboard.Text | Should -BeExactly $sampleText
        Should -Invoke Invoke-GhApi -ModuleName GistClipboard -Times 1 -Exactly -ParameterFilter { $Endpoint -eq 'gists/abc123' }
    }

    It 'also outputs the text with -PassThru' {
        Get-GistClipboard -PassThru | Should -BeExactly $sampleText
        $clipboard.Text | Should -BeExactly $sampleText
    }

    It 'fetches the raw URL when the API truncated the file' {
        Mock -ModuleName GistClipboard Invoke-GhApi {
            ConvertTo-GistJson -Files @{ 'big.txt' = 'first megabyte only' } -Truncated
        } -ParameterFilter { $Endpoint -eq 'gists/abc123' }
        Mock -ModuleName GistClipboard Invoke-GhApi { 'the whole file' } -ParameterFilter {
            $Endpoint -eq 'https://gist.githubusercontent.com/someone/abc123/raw/0123/big.txt'
        }

        Get-GistClipboard

        $clipboard.Text | Should -BeExactly 'the whole file'
    }

    It 'accepts a clipboard that changed the line endings' {
        Mock -ModuleName GistClipboard Set-Clipboard { $clipboard.Text = ($Value -join '') -replace '\r?\n', "`r`n" }
        Mock -ModuleName GistClipboard Invoke-GhApi { ConvertTo-GistJson -Files @{ 'clipboard.txt' = "one`ntwo`n" } }

        { Get-GistClipboard -ErrorAction Stop } | Should -Not -Throw
    }

    It 'reports an error when the text did not reach the clipboard' {
        Mock -ModuleName GistClipboard Set-Clipboard { }

        { Get-GistClipboard -ErrorAction Stop } | Should -Throw '*Could not put the gist''s text on the system clipboard*-PassThru*'
    }

    It 'warns instead, and still outputs the text, with -PassThru' {
        Mock -ModuleName GistClipboard Set-Clipboard { }

        $output = Get-GistClipboard -PassThru -ErrorAction Stop -WarningVariable warnings -WarningAction SilentlyContinue

        $output | Should -BeExactly $sampleText
        $warnings | Should -HaveCount 1
        "$($warnings[0])" | Should -BeLike '*Could not put the gist''s text on the system clipboard*'
    }

    It 'refuses a gist with more than one file and leaves the clipboard alone' {
        Mock -ModuleName GistClipboard Invoke-GhApi { ConvertTo-GistJson -Files ([ordered]@{ 'a.txt' = 'a'; 'b.txt' = 'b' }) }

        { Get-GistClipboard } | Should -Throw '*exactly one file*'
        Should -Invoke Set-Clipboard -ModuleName GistClipboard -Times 0
    }
}

# These run the real process plumbing against a stand-in 'gh' shell script.
Describe 'Invoke-GhApi' -Skip:$IsWindows {
    BeforeAll {
        $savedPath = $env:PATH
        $binDir = Join-Path $TestDrive 'bin'
        $null = New-Item -ItemType Directory -Path $binDir
        $fakeGh = Join-Path $binDir 'gh'
        $argsFile = Join-Path $TestDrive 'gh-args.txt'
        $fakeGhSource = @(
            '#!/bin/bash'
            'printf "%s\n" "$@" > "$FAKE_GH_ARGS_FILE"'
            'case "$FAKE_GH_MODE" in'
            '  echo) cat ;;'
            '  fail) cat > /dev/null; echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;'
            '  early) echo "To get started with GitHub CLI, please run:  gh auth login" >&2; exit 4 ;;'
            '  flood) head -c 300000 /dev/zero | tr "\0" "e" >&2; head -c 3000000 /dev/zero | tr "\0" "o" ;;'
            'esac'
        ) -join "`n"
        Set-Content -Path $fakeGh -Value $fakeGhSource -NoNewline
        chmod +x $fakeGh
        $env:FAKE_GH_ARGS_FILE = $argsFile
        $env:PATH = $binDir + [IO.Path]::PathSeparator + $savedPath
    }

    AfterAll {
        $env:PATH = $savedPath
        $env:FAKE_GH_ARGS_FILE = $null
        $env:FAKE_GH_MODE = $null
    }

    It 'sends the body on standard input and returns standard output, both as UTF-8' {
        $env:FAKE_GH_MODE = 'echo'

        $result = InModuleScope GistClipboard -Parameters @{ Text = $sampleText } {
            Invoke-GhApi -Method PATCH -Endpoint 'gists/abc123' -Body $Text
        }

        $result | Should -BeExactly $sampleText
        Get-Content $argsFile | Should -Be @('api', '--method', 'PATCH', 'gists/abc123', '--input', '-')
    }

    It 'passes no --input without a body' {
        $env:FAKE_GH_MODE = 'echo'

        InModuleScope GistClipboard { Invoke-GhApi -Endpoint 'gists/abc123' } | Should -BeNullOrEmpty
        Get-Content $argsFile | Should -Be @('api', '--method', 'GET', 'gists/abc123')
    }

    It 'throws with gh''s error output and a hint on HTTP 404' {
        $env:FAKE_GH_MODE = 'fail'

        { InModuleScope GistClipboard { Invoke-GhApi -Endpoint 'gists/abc123' } } |
            Should -Throw '*failed with exit code 1: gh: Not Found (HTTP 404)*names an existing gist*'
    }

    It 'reports gh''s error when gh exits without reading a large body' {
        $env:FAKE_GH_MODE = 'early'

        { InModuleScope GistClipboard { Invoke-GhApi -Method PATCH -Endpoint 'gists/abc123' -Body ('x' * 4MB) } } |
            Should -Throw '*failed with exit code 4: To get started with GitHub CLI*gh auth login*'
    }

    It 'reads large output on both streams without hanging' {
        $env:FAKE_GH_MODE = 'flood'

        $result = InModuleScope GistClipboard { Invoke-GhApi -Endpoint 'gists/abc123' }

        $result.Length | Should -Be 3000000
    }

    It 'explains how to install gh when it is not on PATH' {
        $env:PATH = Join-Path $TestDrive 'empty'
        try {
            { InModuleScope GistClipboard { Invoke-GhApi -Endpoint 'gists/abc123' } } |
                Should -Throw '*GitHub CLI (gh) was not found on PATH*'
        }
        finally {
            $env:PATH = $binDir + [IO.Path]::PathSeparator + $savedPath
        }
    }
}
