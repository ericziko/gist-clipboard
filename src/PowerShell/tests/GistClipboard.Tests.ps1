[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares BeforeAll variables with the blocks that run after it.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Test helpers that only touch TestDrive and the test process environment.')]
param()

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../GistClipboard/GistClipboard.psd1') -Force
    $savedEnvironment = @{}
    foreach ($name in 'GIST_CLIPBOARD_ID', 'GIST_CLIPBOARD_API_URL', 'GH_TOKEN', 'GITHUB_TOKEN', 'PATH', 'DISPLAY', 'WAYLAND_DISPLAY') {
        $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    $env:GIST_CLIPBOARD_API_URL = $null
    $env:GH_TOKEN = $null
    $env:GITHUB_TOKEN = $null

    # Builds the JSON that GitHub returns for GET /gists/<id>, reduced to the fields the module reads.
    function ConvertTo-GistJson {
        param(
            [Parameter(Mandatory)]
            [System.Collections.IDictionary] $Files,
            [switch] $Truncated,
            [string] $RawUrlBase = 'https://gist.githubusercontent.com'
        )
        $fileObjects = [ordered]@{}
        foreach ($name in $Files.Keys) {
            $fileObjects[$name] = [ordered]@{
                filename  = $name
                content   = $Files[$name]
                truncated = [bool]$Truncated
                raw_url   = "$RawUrlBase/someone/abc123/raw/0123/$name"
            }
        }
        [ordered]@{ id = 'abc123'; files = $fileObjects } | ConvertTo-Json -Depth 5
    }

    # A local HTTP server that stands in for GitHub: each path answers with a canned response,
    # and every request is recorded. It serves from .NET thread-pool threads, so it also
    # answers PowerShell processes started by the tests.
    if (-not ('GistClipboardTests.FakeGitHub' -as [type])) {
        Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Net;
using System.Net.Sockets;
using System.Text;

namespace GistClipboardTests
{
    public sealed class FakeRequest
    {
        private readonly Dictionary<string, string> _headers;

        public FakeRequest(string path, Dictionary<string, string> headers)
        {
            Path = path;
            _headers = headers;
        }

        public string Path { get; private set; }

        public string GetHeader(string name)
        {
            string value;
            return _headers.TryGetValue(name, out value) ? value : null;
        }
    }

    public sealed class FakeGitHub : IDisposable
    {
        private sealed class Route
        {
            public int Status;
            public byte[] Body;
            public string ContentType;
            public IDictionary Headers;
        }

        private readonly HttpListener _listener = new HttpListener();
        private readonly ConcurrentDictionary<string, Route> _routes = new ConcurrentDictionary<string, Route>();
        private readonly ConcurrentQueue<FakeRequest> _requests = new ConcurrentQueue<FakeRequest>();

        public FakeGitHub()
        {
            BaseUrl = "http://127.0.0.1:" + FreePort();
            _listener.Prefixes.Add(BaseUrl + "/");
            _listener.Start();
            _listener.BeginGetContext(OnRequest, null);
        }

        public string BaseUrl { get; private set; }

        public FakeRequest[] Requests { get { return _requests.ToArray(); } }

        // A port nothing listens on at the moment.
        public static int FreePort()
        {
            var probe = new TcpListener(IPAddress.Loopback, 0);
            probe.Start();
            int port = ((IPEndPoint)probe.LocalEndpoint).Port;
            probe.Stop();
            return port;
        }

        public void SetRoute(string path, int status, string body, string contentType, IDictionary headers)
        {
            _routes[path] = new Route { Status = status, Body = new UTF8Encoding(false).GetBytes(body), ContentType = contentType, Headers = headers };
        }

        public void Reset()
        {
            _routes.Clear();
            FakeRequest ignored;
            while (_requests.TryDequeue(out ignored)) { }
        }

        private void OnRequest(IAsyncResult result)
        {
            HttpListenerContext context;
            try
            {
                context = _listener.EndGetContext(result);
                _listener.BeginGetContext(OnRequest, null);
            }
            catch (Exception)
            {
                return; // the server was disposed
            }

            var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (string name in context.Request.Headers.AllKeys)
            {
                headers[name] = context.Request.Headers[name];
            }
            string path = context.Request.Url.AbsolutePath;
            _requests.Enqueue(new FakeRequest(path, headers));

            Route route;
            if (!_routes.TryGetValue(path, out route))
            {
                route = new Route { Status = 404, Body = Encoding.UTF8.GetBytes("{\"message\":\"Not Found\"}"), ContentType = "application/json; charset=utf-8" };
            }
            HttpListenerResponse response = context.Response;
            response.StatusCode = route.Status;
            response.ContentType = route.ContentType;
            if (route.Headers != null)
            {
                foreach (DictionaryEntry entry in route.Headers)
                {
                    response.Headers[entry.Key.ToString()] = entry.Value.ToString();
                }
            }
            response.ContentLength64 = route.Body.Length;
            response.OutputStream.Write(route.Body, 0, route.Body.Length);
            response.Close();
        }

        public void Dispose()
        {
            _listener.Close();
        }
    }
}
'@
    }
    $jsonType = 'application/json; charset=utf-8'

    # Writes an executable bash script that stands in for a real program.
    function New-FakeProgram {
        param(
            [Parameter(Mandatory)] [string] $Path,
            [Parameter(Mandatory)] [string[]] $Lines
        )
        $null = New-Item -ItemType Directory -Path (Split-Path $Path) -Force
        Set-Content -Path $Path -Value (@('#!/bin/bash') + $Lines -join "`n") -NoNewline
        chmod +x $Path
    }

    # Stand-in for xclip, wl-copy and wl-paste that keeps the clipboard in a file. Like the
    # real ones, the copying programs leave a background process holding their output pipes.
    $fakeClipboard = @(
        'printf "%s\n" "${0##*/}" "$@" > "$FAKE_CLIP_ARGS_FILE"'
        'if [ "$FAKE_CLIP_MODE" = "fail" ]; then echo "Error: Can''t open display: (null)" >&2; exit 1; fi'
        'case "${0##*/} $*" in'
        '  wl-copy*|*-in*) /bin/cat > "$FAKE_CLIP_STORE"; /bin/sleep 10 & ;;'
        '  *) /bin/cat "$FAKE_CLIP_STORE" ;;'
        'esac'
    )

    # Accented, CJK and emoji characters (escaped to keep this file ASCII), CRLF, quotes, a tab and a backslash.
    $sampleText = "h`u{E9}llo `u{2013} `u{65E5}`u{672C}`u{8A9E} `u{1F389}`r`nline 2 with `"quotes`", a tab`tand a backslash \"
}

AfterAll {
    foreach ($name in $savedEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name])
    }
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
        Mock -ModuleName GistClipboard Read-SystemClipboard { $sampleText }
        Mock -ModuleName GistClipboard Invoke-GhApi { ConvertTo-GistJson -Files @{ 'notes.md' = 'old text' } } -ParameterFilter { $Method -ne 'PATCH' }
        Mock -ModuleName GistClipboard Invoke-GhApi { '{}' } -ParameterFilter { $Method -eq 'PATCH' }
    }

    It 'replaces the gist file with the clipboard text, unchanged' {
        Set-GistClipboard | Should -BeNullOrEmpty

        Should -Invoke Invoke-GhApi -ModuleName GistClipboard -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'PATCH' -and $Endpoint -eq 'gists/abc123' -and
            ($Body | ConvertFrom-Json).files.'notes.md'.content -ceq $sampleText
        }
        Should -Invoke Read-SystemClipboard -ModuleName GistClipboard -Times 1 -Exactly
    }

    It 'posts -Value instead of the clipboard' {
        Set-GistClipboard -Value 'given text'

        Should -Invoke Read-SystemClipboard -ModuleName GistClipboard -Times 0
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
        Mock -ModuleName GistClipboard Read-SystemClipboard { $Clipboard }

        { Set-GistClipboard } | Should -Throw '*There is no text to post*'
        Should -Invoke Invoke-GhApi -ModuleName GistClipboard -Times 0
    }

    It 'refuses an explicitly empty -Value' {
        { Set-GistClipboard -Value '' } | Should -Throw '*There is no text to post*'
        Should -Invoke Read-SystemClipboard -ModuleName GistClipboard -Times 0
    }

    It 'stops with the clipboard''s error when it cannot be read' {
        Mock -ModuleName GistClipboard Read-SystemClipboard { throw 'There is no graphical session' }

        { Set-GistClipboard } | Should -Throw '*There is no graphical session*'
        Should -Invoke Invoke-GhApi -ModuleName GistClipboard -Times 0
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
        Should -Invoke Read-SystemClipboard -ModuleName GistClipboard -Times 0
        Should -Invoke Invoke-GhApi -ModuleName GistClipboard -Times 0
    }
}

Describe 'Get-GistClipboard' {
    BeforeEach {
        $env:GIST_CLIPBOARD_ID = 'abc123'
        $env:GIST_CLIPBOARD_API_URL = $null
        $clipboard = @{ Text = 'stale clipboard text' }
        Mock -ModuleName GistClipboard Write-SystemClipboard { $clipboard.Text = $Text }
        Mock -ModuleName GistClipboard Invoke-GitHubRead { ConvertTo-GistJson -Files @{ 'clipboard.txt' = $sampleText } }
        Mock -ModuleName GistClipboard Invoke-GhApi { throw 'Get-GistClipboard must not use gh' }
    }

    It 'puts the gist text on the clipboard, unchanged, and outputs nothing' {
        Get-GistClipboard | Should -BeNullOrEmpty

        $clipboard.Text | Should -BeExactly $sampleText
    }

    It 'reads the gist from the GitHub API directly, without gh' {
        Get-GistClipboard

        Should -Invoke Invoke-GitHubRead -ModuleName GistClipboard -Times 1 -Exactly -ParameterFilter {
            $Api -and "$Uri" -eq 'https://api.github.com/gists/abc123'
        }
        Should -Invoke Invoke-GhApi -ModuleName GistClipboard -Times 0
    }

    It 'reads from GIST_CLIPBOARD_API_URL when it is set' {
        $env:GIST_CLIPBOARD_API_URL = 'http://127.0.0.1:9/'

        Get-GistClipboard

        Should -Invoke Invoke-GitHubRead -ModuleName GistClipboard -Times 1 -Exactly -ParameterFilter {
            "$Uri" -eq 'http://127.0.0.1:9/gists/abc123'
        }
    }

    It 'also outputs the text with -PassThru' {
        Get-GistClipboard -PassThru | Should -BeExactly $sampleText
        $clipboard.Text | Should -BeExactly $sampleText
    }

    It 'fetches the raw URL when the API truncated the file' {
        Mock -ModuleName GistClipboard Invoke-GitHubRead {
            ConvertTo-GistJson -Files @{ 'big.txt' = 'first megabyte only' } -Truncated
        } -ParameterFilter { "$Uri" -eq 'https://api.github.com/gists/abc123' }
        Mock -ModuleName GistClipboard Invoke-GitHubRead { 'the whole file' } -ParameterFilter {
            -not $Api -and "$Uri" -eq 'https://gist.githubusercontent.com/someone/abc123/raw/0123/big.txt'
        }

        Get-GistClipboard

        $clipboard.Text | Should -BeExactly 'the whole file'
    }

    It 'reports an error, with the reason, when the clipboard cannot be written' {
        Mock -ModuleName GistClipboard Write-SystemClipboard { throw 'There is no graphical session' }

        { Get-GistClipboard -ErrorAction Stop } |
            Should -Throw '*Could not put the gist''s text on the system clipboard. There is no graphical session*-PassThru*'
    }

    It 'warns instead, and still outputs the text, with -PassThru' {
        Mock -ModuleName GistClipboard Write-SystemClipboard { throw 'There is no graphical session' }

        $output = Get-GistClipboard -PassThru -ErrorAction Stop -WarningVariable warnings -WarningAction SilentlyContinue

        $output | Should -BeExactly $sampleText
        $warnings | Should -HaveCount 1
        "$($warnings[0])" | Should -BeLike '*Could not put the gist''s text on the system clipboard. There is no graphical session*'
    }

    It 'refuses a gist with more than one file and leaves the clipboard alone' {
        Mock -ModuleName GistClipboard Invoke-GitHubRead { ConvertTo-GistJson -Files ([ordered]@{ 'a.txt' = 'a'; 'b.txt' = 'b' }) }

        { Get-GistClipboard } | Should -Throw '*exactly one file*'
        Should -Invoke Write-SystemClipboard -ModuleName GistClipboard -Times 0
    }
}

# Real HTTP requests to the local stand-in for GitHub.
Describe 'Invoke-GitHubRead' -Skip:$IsWindows {
    BeforeAll {
        $server = [GistClipboardTests.FakeGitHub]::new()

        function Invoke-Read {
            param([string] $Path, [switch] $Api)
            InModuleScope GistClipboard -Parameters @{ Uri = "$($server.BaseUrl)$Path"; Api = [bool]$Api } {
                Invoke-GitHubRead -Uri $Uri -Api:$Api
            }
        }
    }

    AfterAll {
        $server.Dispose()
    }

    BeforeEach {
        $server.Reset()
        $env:GH_TOKEN = $null
        $env:GITHUB_TOKEN = $null
    }

    It 'returns the body as UTF-8, unchanged, even without a charset' {
        $server.SetRoute('/raw/clipboard.txt', 200, $sampleText, 'text/plain', $null)

        Invoke-Read '/raw/clipboard.txt' | Should -BeExactly $sampleText
    }

    It 'sends the API headers, and asks caches to check with GitHub' {
        $server.SetRoute('/gists/abc123', 200, '{}', $jsonType, $null)

        $null = Invoke-Read '/gists/abc123' -Api

        $request = $server.Requests[0]
        $request.GetHeader('Accept') | Should -Be 'application/vnd.github+json'
        $request.GetHeader('X-GitHub-Api-Version') | Should -Be '2022-11-28'
        $request.GetHeader('Cache-Control') | Should -Be 'no-cache'
        $request.GetHeader('Authorization') | Should -BeNullOrEmpty
    }

    It 'sends the token in <Variable> with API requests, but not with raw downloads' -TestCases @(
        @{ Variable = 'GH_TOKEN' }
        @{ Variable = 'GITHUB_TOKEN' }
    ) {
        [Environment]::SetEnvironmentVariable($Variable, 'test-token')
        $server.SetRoute('/gists/abc123', 200, '{}', $jsonType, $null)
        $server.SetRoute('/raw/clipboard.txt', 200, 'text', 'text/plain', $null)

        $null = Invoke-Read '/gists/abc123' -Api
        $null = Invoke-Read '/raw/clipboard.txt'

        $server.Requests[0].GetHeader('Authorization') | Should -Be 'Bearer test-token'
        $server.Requests[1].GetHeader('Authorization') | Should -BeNullOrEmpty
        $server.Requests[1].GetHeader('Cache-Control') | Should -Be 'no-cache'
    }

    It 'prefers GH_TOKEN to GITHUB_TOKEN, as gh does' {
        $env:GH_TOKEN = 'gh-token'
        $env:GITHUB_TOKEN = 'github-token'
        $server.SetRoute('/gists/abc123', 200, '{}', $jsonType, $null)

        $null = Invoke-Read '/gists/abc123' -Api

        $server.Requests[0].GetHeader('Authorization') | Should -Be 'Bearer gh-token'
    }

    It 'says the gist does not exist on HTTP 404' {
        { Invoke-Read '/gists/abc123' -Api } |
            Should -Throw '*GitHub has nothing at http://127.0.0.1:*/gists/abc123 (HTTP 404). Check that GIST_CLIPBOARD_ID*'
    }

    It 'says when the hourly limit is used up, and how to raise it' {
        $reset = [DateTimeOffset]::UtcNow.AddMinutes(20).ToUnixTimeSeconds()
        $server.SetRoute('/gists/abc123', 403, '{"message":"API rate limit exceeded"}', $jsonType, @{
                'X-RateLimit-Limit'     = '60'
                'X-RateLimit-Remaining' = '0'
                'X-RateLimit-Reset'     = "$reset"
            })

        { Invoke-Read '/gists/abc123' -Api } |
            Should -Throw "*limit of 60 requests an hour from this address is used up until*set GH_TOKEN*"
    }

    It 'passes on GitHub''s message for other errors' {
        $server.SetRoute('/gists/abc123', 401, '{"message":"Bad credentials"}', $jsonType, $null)

        { Invoke-Read '/gists/abc123' -Api } | Should -Throw '*answered http://127.0.0.1:*/gists/abc123 with HTTP 401: Bad credentials'
    }

    It 'says when GitHub cannot be reached' {
        $closedPort = [GistClipboardTests.FakeGitHub]::FreePort()

        { InModuleScope GistClipboard -Parameters @{ Uri = "http://127.0.0.1:$closedPort/gists/abc123" } { Invoke-GitHubRead -Uri $Uri -Api } } |
            Should -Throw '*Could not reach GitHub at http://127.0.0.1:*'
    }

    Context 'Get-GistClipboard on a machine without gh' {
        BeforeEach {
            $env:GIST_CLIPBOARD_ID = 'abc123'
            $env:GIST_CLIPBOARD_API_URL = $server.BaseUrl
            $env:PATH = Join-Path $TestDrive 'no-gh'
            $clipboard = @{ Text = 'stale clipboard text' }
            Mock -ModuleName GistClipboard Write-SystemClipboard { $clipboard.Text = $Text }
        }

        AfterEach {
            $env:PATH = $savedEnvironment['PATH']
            $env:GIST_CLIPBOARD_API_URL = $null
        }

        It 'copies the gist' {
            $server.SetRoute('/gists/abc123', 200, (ConvertTo-GistJson -Files @{ 'clipboard.txt' = $sampleText }), $jsonType, $null)

            Get-GistClipboard -PassThru | Should -BeExactly $sampleText
            $clipboard.Text | Should -BeExactly $sampleText
        }

        It 'copies all of a file the API truncated, from its raw URL' {
            $full = ("line of text `u{1F389}`n" * 50000)
            $server.SetRoute('/gists/abc123', 200, (ConvertTo-GistJson -Files @{ 'clipboard.txt' = 'first megabyte only' } -Truncated -RawUrlBase $server.BaseUrl), $jsonType, $null)
            $server.SetRoute('/someone/abc123/raw/0123/clipboard.txt', 200, $full, 'text/plain; charset=utf-8', $null)

            Get-GistClipboard -PassThru | Should -BeExactly $full
            $clipboard.Text | Should -BeExactly $full
            $server.Requests.Path | Should -Be @('/gists/abc123', '/someone/abc123/raw/0123/clipboard.txt')
        }
    }
}

# The tests below run real processes against stand-in bash scripts.

Describe 'Invoke-GhApi' -Skip:$IsWindows {
    BeforeAll {
        $binDir = Join-Path $TestDrive 'gh-bin'
        $argsFile = Join-Path $TestDrive 'gh-args.txt'
        New-FakeProgram -Path (Join-Path $binDir 'gh') -Lines @(
            'printf "%s\n" "$@" > "$FAKE_GH_ARGS_FILE"'
            'case "$FAKE_GH_MODE" in'
            '  echo) /bin/cat ;;'
            '  fail) /bin/cat > /dev/null; echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;'
            '  early) echo "To get started with GitHub CLI, please run:  gh auth login" >&2; exit 4 ;;'
            '  flood) head -c 300000 /dev/zero | tr "\0" "e" >&2; head -c 3000000 /dev/zero | tr "\0" "o" ;;'
            'esac'
        )
        $env:FAKE_GH_ARGS_FILE = $argsFile
        $env:PATH = $binDir + [IO.Path]::PathSeparator + $savedEnvironment['PATH']
    }

    AfterAll {
        $env:PATH = $savedEnvironment['PATH']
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
            $env:PATH = $binDir + [IO.Path]::PathSeparator + $savedEnvironment['PATH']
        }
    }
}

Describe 'Linux clipboard' -Skip:(-not $IsLinux) {
    BeforeAll {
        $x11Bin = Join-Path $TestDrive 'x11-bin'
        $waylandBin = Join-Path $TestDrive 'wayland-bin'
        $emptyBin = Join-Path $TestDrive 'empty-bin'
        $null = New-Item -ItemType Directory -Path $emptyBin
        New-FakeProgram -Path (Join-Path $x11Bin 'xclip') -Lines $fakeClipboard
        New-FakeProgram -Path (Join-Path $waylandBin 'wl-copy') -Lines $fakeClipboard
        New-FakeProgram -Path (Join-Path $waylandBin 'wl-paste') -Lines $fakeClipboard
        $clipArgsFile = Join-Path $TestDrive 'clip-args.txt'
        $env:FAKE_CLIP_ARGS_FILE = $clipArgsFile
        $env:FAKE_CLIP_STORE = Join-Path $TestDrive 'clipboard.txt'

        function Set-Session {
            param([string] $Display, [string] $WaylandDisplay, [string[]] $Path)
            $env:DISPLAY = $Display
            $env:WAYLAND_DISPLAY = $WaylandDisplay
            $env:PATH = $Path -join [IO.Path]::PathSeparator
        }
    }

    AfterAll {
        foreach ($name in 'PATH', 'DISPLAY', 'WAYLAND_DISPLAY') {
            [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name])
        }
        $env:FAKE_CLIP_ARGS_FILE = $null
        $env:FAKE_CLIP_STORE = $null
        $env:FAKE_CLIP_MODE = $null
    }

    BeforeEach {
        $env:FAKE_CLIP_MODE = $null
        Set-Content -Path $env:FAKE_CLIP_STORE -Value 'previous clipboard' -NoNewline
    }

    Context 'choosing the program' {
        It 'uses xclip in an X11 session' {
            Set-Session -Display ':0' -Path $x11Bin

            $tool = InModuleScope GistClipboard { Resolve-ClipboardTool }

            $tool.Name | Should -Be 'xclip'
            $tool.CopyArguments | Should -Be @('-selection', 'clipboard', '-in')
            $tool.PasteArguments | Should -Be @('-selection', 'clipboard', '-out')
        }

        It 'prefers wl-clipboard in a Wayland session' {
            Set-Session -Display ':0' -WaylandDisplay 'wayland-0' -Path $waylandBin, $x11Bin

            (InModuleScope GistClipboard { Resolve-ClipboardTool }).Name | Should -Be 'wl-clipboard'
        }

        It 'falls back to xclip under Wayland without wl-clipboard' {
            Set-Session -Display ':0' -WaylandDisplay 'wayland-0' -Path $x11Bin

            (InModuleScope GistClipboard { Resolve-ClipboardTool }).Name | Should -Be 'xclip'
        }

        It 'asks for <Wanted> when no clipboard program is installed' -TestCases @(
            @{ Display = ':0'; WaylandDisplay = $null; Wanted = 'xclip (for X11)' }
            @{ Display = $null; WaylandDisplay = 'wayland-0'; Wanted = 'wl-clipboard (for Wayland)' }
            @{ Display = ':0'; WaylandDisplay = 'wayland-0'; Wanted = 'wl-clipboard (for Wayland) or xclip (for X11)' }
        ) {
            Set-Session -Display $Display -WaylandDisplay $WaylandDisplay -Path $emptyBin

            { InModuleScope GistClipboard { Resolve-ClipboardTool } } |
                Should -Throw "*No clipboard program was found. Install $Wanted.*"
        }

        It 'reports that there is no graphical session' {
            Set-Session -Path $x11Bin, $waylandBin

            { InModuleScope GistClipboard { Resolve-ClipboardTool } } |
                Should -Throw '*no graphical session*Set-GistClipboard -Value and Get-GistClipboard -PassThru*'
        }
    }

    Context 'reading and writing' {
        It 'round-trips text through xclip unchanged, as UTF-8' {
            Set-Session -Display ':0' -Path $x11Bin

            InModuleScope GistClipboard -Parameters @{ Text = $sampleText } { Write-SystemClipboard -Text $Text }
            $result = InModuleScope GistClipboard { Read-SystemClipboard }

            $result | Should -BeExactly $sampleText
            Get-Content $clipArgsFile | Should -Be @('xclip', '-selection', 'clipboard', '-out')
        }

        It 'round-trips text through wl-copy and wl-paste --no-newline' {
            Set-Session -WaylandDisplay 'wayland-0' -Path $waylandBin

            InModuleScope GistClipboard -Parameters @{ Text = $sampleText } { Write-SystemClipboard -Text $Text }
            $result = InModuleScope GistClipboard { Read-SystemClipboard }

            $result | Should -BeExactly $sampleText
            Get-Content $clipArgsFile | Should -Be @('wl-paste', '--no-newline')
        }

        It 'does not wait for the background process that serves the clipboard' {
            Set-Session -Display ':0' -Path $x11Bin

            $elapsed = Measure-Command {
                InModuleScope GistClipboard { Write-SystemClipboard -Text 'quick' }
            }

            $elapsed.TotalSeconds | Should -BeLessThan 5
            Get-Content -Raw $env:FAKE_CLIP_STORE | Should -BeExactly 'quick'
        }

        It 'reports the program''s error when writing fails' {
            Set-Session -Display ':0' -Path $x11Bin
            $env:FAKE_CLIP_MODE = 'fail'

            { InModuleScope GistClipboard { Write-SystemClipboard -Text 'text' } } |
                Should -Throw "*Could not write the clipboard with xclip (exit code 1). xclip said: Error: Can't open display*"
        }

        It 'reports the program''s error when reading fails' {
            Set-Session -Display ':0' -Path $x11Bin
            $env:FAKE_CLIP_MODE = 'fail'

            { InModuleScope GistClipboard { Read-SystemClipboard } } |
                Should -Throw "*Could not read the clipboard with xclip (exit code 1). If the clipboard is empty*copy some text first. xclip said: Error: Can't open display*"
        }
    }
}

# gcopy and gpaste run for real: zsh, then pwsh with the module, then stand-ins for gh and xclip.
Describe 'zsh commands' -Skip:(-not $IsLinux -or -not (Get-Command zsh -ErrorAction SilentlyContinue)) {
    BeforeAll {
        $wrapper = (Resolve-Path (Join-Path $PSScriptRoot '../../zsh/gist-clipboard.zsh')).Path
        $zshBin = Join-Path $TestDrive 'zsh-bin'
        New-FakeProgram -Path (Join-Path $zshBin 'gh') -Lines @(
            'echo "$*" >> "$FAKE_GH_LOG"'
            'case "$*" in'
            '  *PATCH*) /bin/cat > "$FAKE_GIST_PATCH" ;;'
            '  *) /bin/cat "$FAKE_GIST_JSON" ;;'
            'esac'
        )
        New-FakeProgram -Path (Join-Path $zshBin 'xclip') -Lines $fakeClipboard
        $env:FAKE_GIST_JSON = Join-Path $TestDrive 'gist.json'
        $env:FAKE_GIST_PATCH = Join-Path $TestDrive 'patch.json'
        $env:FAKE_GH_LOG = Join-Path $TestDrive 'gh-calls.txt'
        $env:FAKE_CLIP_ARGS_FILE = Join-Path $TestDrive 'zsh-clip-args.txt'
        $env:FAKE_CLIP_STORE = Join-Path $TestDrive 'zsh-clipboard.txt'
        $env:PATH = $zshBin + [IO.Path]::PathSeparator + $savedEnvironment['PATH']
        $env:GIST_CLIPBOARD_ID = 'abc123'
        $env:DISPLAY = ':0'
        $env:WAYLAND_DISPLAY = $null
        # gcopy posts through the stand-in gh; gpaste reads from the local stand-in for GitHub.
        $zshServer = [GistClipboardTests.FakeGitHub]::new()
        $env:GIST_CLIPBOARD_API_URL = $zshServer.BaseUrl

        # Runs a zsh command line after sourcing the wrapper. -Terminal runs it inside a
        # pseudo-terminal (util-linux script), where standard output and error are merged.
        function Invoke-Zsh {
            param(
                [Parameter(Mandatory)] [string] $Command,
                [string] $InputText,
                [switch] $Terminal
            )
            $zshCommand = "source '$wrapper'; $Command"
            $native = if ($Terminal) {
                @{ FilePath = 'script'; ArgumentList = @('-qec', "zsh -fc `"$zshCommand`"", '/dev/null') }
            }
            else {
                @{ FilePath = 'zsh'; ArgumentList = @('-fc', $zshCommand) }
            }
            if ($PSBoundParameters.ContainsKey('InputText')) { $native.InputText = $InputText }
            InModuleScope GistClipboard -Parameters @{ Native = $native } { Invoke-NativeCommand @Native }
        }

        function Get-PostedText {
            (Get-Content -Raw $env:FAKE_GIST_PATCH | ConvertFrom-Json).files.'clipboard.txt'.content
        }
    }

    AfterAll {
        $zshServer.Dispose()
        foreach ($name in 'FAKE_GIST_JSON', 'FAKE_GIST_PATCH', 'FAKE_GH_LOG', 'FAKE_CLIP_ARGS_FILE', 'FAKE_CLIP_STORE') {
            [Environment]::SetEnvironmentVariable($name, $null)
        }
        foreach ($name in 'GIST_CLIPBOARD_ID', 'GIST_CLIPBOARD_API_URL', 'PATH', 'DISPLAY', 'WAYLAND_DISPLAY') {
            [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name])
        }
    }

    BeforeEach {
        $gistJson = ConvertTo-GistJson -Files @{ 'clipboard.txt' = $sampleText }
        Set-Content -Path $env:FAKE_GIST_JSON -Value $gistJson
        $zshServer.Reset()
        $zshServer.SetRoute('/gists/abc123', 200, $gistJson, $jsonType, $null)
        Remove-Item -Path $env:FAKE_GIST_PATCH, $env:FAKE_GH_LOG -ErrorAction SilentlyContinue
        Set-Content -Path $env:FAKE_CLIP_STORE -Value 'from the clipboard' -NoNewline
    }

    It 'gcopy posts piped text exactly, trailing newline included' {
        $result = Invoke-Zsh -Command 'gcopy' -InputText "$sampleText`n"

        $result.ExitCode | Should -Be 0
        $result.StdErr | Should -BeNullOrEmpty
        Get-PostedText | Should -BeExactly "$sampleText`n"
    }

    It 'gcopy posts <Arguments> as <Expected>' -TestCases @(
        @{ Arguments = 'two  words'; Expected = 'two words' }
        @{ Arguments = '-- -n text'; Expected = '-n text' }
    ) {
        $result = Invoke-Zsh -Command "gcopy $Arguments"

        $result.ExitCode | Should -Be 0
        Get-PostedText | Should -BeExactly $Expected
    }

    It 'gcopy in a terminal posts the system clipboard' {
        $result = Invoke-Zsh -Command 'gcopy' -Terminal

        $result.ExitCode | Should -Be 0
        Get-PostedText | Should -BeExactly 'from the clipboard'
    }

    It 'gcopy in a terminal without a clipboard says what to do instead' {
        $result = Invoke-Zsh -Command 'unset DISPLAY WAYLAND_DISPLAY; gcopy' -Terminal

        $result.ExitCode | Should -Be 2
        $result.StdOut | Should -BeLike '*no clipboard here*Pipe the text in, or pass it as arguments*'
        $env:FAKE_GIST_PATCH | Should -Not -Exist
    }

    It 'gpaste copies the gist to the clipboard and, when piped, prints it exactly, without gh' {
        $result = Invoke-Zsh -Command 'gpaste'

        $result.ExitCode | Should -Be 0
        $result.StdOut | Should -BeExactly $sampleText
        $result.StdErr | Should -BeNullOrEmpty
        Get-Content -Raw $env:FAKE_CLIP_STORE | Should -BeExactly $sampleText
        $env:FAKE_GH_LOG | Should -Not -Exist
    }

    It 'gpaste in a terminal copies the gist without printing it' {
        $result = Invoke-Zsh -Command 'gpaste' -Terminal

        $result.ExitCode | Should -Be 0
        $result.StdOut | Should -Not -BeLike '*quotes*'
        Get-Content -Raw $env:FAKE_CLIP_STORE | Should -BeExactly $sampleText
    }

    It 'gpaste without a clipboard prints the text, with no warning' {
        $result = Invoke-Zsh -Command 'unset DISPLAY WAYLAND_DISPLAY; gpaste'

        $result.ExitCode | Should -Be 0
        $result.StdOut | Should -BeExactly $sampleText
        $result.StdErr | Should -BeNullOrEmpty
        Get-Content -Raw $env:FAKE_CLIP_STORE | Should -BeExactly 'from the clipboard'
    }

    It 'works when GIST_CLIPBOARD_ID is set but not exported' {
        $result = Invoke-Zsh -Command 'unset GIST_CLIPBOARD_ID; GIST_CLIPBOARD_ID=abc123; gpaste'

        $result.ExitCode | Should -Be 0
        $result.StdOut | Should -BeExactly $sampleText
    }

    It 'reports a GitHub failure on one line and exits 1' {
        $zshServer.Reset()

        $result = Invoke-Zsh -Command 'gpaste'

        $result.ExitCode | Should -Be 1
        $result.StdErr.Trim() | Should -BeLike 'gist-clipboard: GitHub has nothing at http://127.0.0.1:*/gists/abc123 (HTTP 404).*'
        @($result.StdErr.Trim() -split "`n") | Should -HaveCount 1
    }

    It 'stops before starting PowerShell when <Problem>' -TestCases @(
        @{ Problem = 'GIST_CLIPBOARD_ID is not set'; Command = 'unset GIST_CLIPBOARD_ID; gpaste'; ExitCode = 2; Message = '*Add this line to ~/.zshrc: export GIST_CLIPBOARD_ID=*' }
        @{ Problem = 'pwsh is missing'; Command = 'PATH=/nonexistent gpaste'; ExitCode = 127; Message = '*PowerShell 7 (pwsh) was not found on PATH*' }
        @{ Problem = 'the module is missing'; Command = 'GIST_CLIPBOARD_MODULE=/nonexistent gpaste'; ExitCode = 2; Message = '*module is not in /nonexistent*' }
        @{ Problem = 'gpaste gets an unknown argument'; Command = 'gpaste --bogus'; ExitCode = 2; Message = "*unknown argument '--bogus'*" }
    ) {
        $result = Invoke-Zsh -Command $Command

        $result.ExitCode | Should -Be $ExitCode
        $result.StdErr | Should -BeLike $Message
    }

    It '<Command> prints the usage' -TestCases @(
        @{ Command = 'gcopy --help' }
        @{ Command = 'gpaste -h' }
    ) {
        $result = Invoke-Zsh -Command $Command

        $result.ExitCode | Should -Be 0
        $result.StdOut | Should -BeLike '*gcopy*post the system clipboard*gpaste -p*'
    }
}
