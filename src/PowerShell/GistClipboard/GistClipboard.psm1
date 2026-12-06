Set-StrictMode -Version Latest

# Name of the environment variable that holds the gist ID (or the gist's URL).
$script:GistIdVariable = 'GIST_CLIPBOARD_ID'

$script:NoClipboardHint = 'Set-GistClipboard -Value and Get-GistClipboard -PassThru work without a clipboard.'

function Get-GistClipboardId {
    # Reads the gist ID from the environment. Accepts a bare ID or any gist URL whose last
    # path segment is the ID, such as https://gist.github.com/<user>/<id>.
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $value = [Environment]::GetEnvironmentVariable($script:GistIdVariable)
    if ([string]::IsNullOrWhiteSpace($value)) {
        throw "The $($script:GistIdVariable) environment variable is not set. Set it to the ID or URL of the gist to use as the clipboard, for example: `$env:$($script:GistIdVariable) = '<gist id>'"
    }

    $id = ($value.Trim() -replace '[?#].*$', '' -replace '\.git$', '').TrimEnd('/')
    $id = ($id -split '/')[-1]
    if ($id -notmatch '^[0-9a-fA-F]+$') {
        throw "$($script:GistIdVariable) is '$value', which is neither a gist ID nor a gist URL ending in one."
    }
    return $id
}

function Invoke-NativeCommand {
    # Runs a program with UTF-8 on every stream and returns its exit code and output.
    # PowerShell's own native-command pipeline is avoided because it decodes output with
    # the console code page on Windows and splits it into lines.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $FilePath,

        [string[]] $ArgumentList = @(),

        # Text sent on standard input. Without it, standard input is closed at once.
        [string] $InputText,

        # Extra environment variables for the program.
        [hashtable] $Environment = @{},

        # The program leaves a background process that keeps its output pipes open, as
        # xclip and wl-copy do to serve the clipboard. Its standard output is then not
        # read, and its error output is read only after a failure.
        [switch] $LeavesBackgroundProcess
    )

    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new($FilePath)
    foreach ($argument in $ArgumentList) {
        $startInfo.ArgumentList.Add($argument)
    }
    foreach ($name in $Environment.Keys) {
        $startInfo.Environment[$name] = $Environment[$name]
    }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardInputEncoding = $utf8
    $startInfo.StandardOutputEncoding = $utf8
    $startInfo.StandardErrorEncoding = $utf8

    Write-Verbose "Running $FilePath $($ArgumentList -join ' ')"
    $process = [System.Diagnostics.Process]::Start($startInfo)
    try {
        # Read the output streams while writing, so a full pipe buffer cannot deadlock.
        $stdoutTask = $null
        $stderrTask = $null
        if (-not $LeavesBackgroundProcess) {
            $stdoutTask = $process.StandardOutput.ReadToEndAsync()
            $stderrTask = $process.StandardError.ReadToEndAsync()
        }
        try {
            if ($PSBoundParameters.ContainsKey('InputText')) {
                $process.StandardInput.Write($InputText)
            }
            $process.StandardInput.Close()
        }
        catch [System.IO.IOException] {
            # The program exited before reading its input. Its exit code and error output,
            # returned below, explain why.
            Write-Verbose "$FilePath closed its input early: $($_.Exception.Message)"
        }
        $process.WaitForExit()
        $exitCode = $process.ExitCode

        $stdout = ''
        $stderr = ''
        if ($LeavesBackgroundProcess) {
            if ($exitCode -ne 0) {
                # A failed program usually exits before starting its background process,
                # so its error output ends with it; don't wait long if it does not.
                $stderrTask = $process.StandardError.ReadToEndAsync()
                if ($stderrTask.Wait(2000)) { $stderr = $stderrTask.Result }
            }
        }
        else {
            $stdout = $stdoutTask.GetAwaiter().GetResult()
            $stderr = $stderrTask.GetAwaiter().GetResult()
        }
    }
    finally {
        $process.Dispose()
    }

    [pscustomobject]@{
        ExitCode = $exitCode
        StdOut   = $stdout
        StdErr   = $stderr
    }
}

function Invoke-GhApi {
    # Runs 'gh api' and returns its standard output as a string.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string] $Endpoint,

        [ValidateSet('GET', 'PATCH')]
        [string] $Method = 'GET',

        # JSON request body, sent on standard input.
        [string] $Body
    )

    $gh = Get-Command -Name 'gh' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $gh) {
        throw "The GitHub CLI (gh) was not found on PATH. Install it from https://cli.github.com, then run 'gh auth login'."
    }

    $arguments = @('api', '--method', $Method, $Endpoint)
    $native = @{ FilePath = $gh.Source }
    if ($PSBoundParameters.ContainsKey('Body')) {
        $arguments += @('--input', '-')
        $native.InputText = $Body
    }
    $result = Invoke-NativeCommand @native -ArgumentList $arguments

    if ($result.ExitCode -ne 0) {
        $detail = $result.StdErr.Trim()
        if (-not $detail) { $detail = $result.StdOut.Trim() }
        $message = "gh api --method $Method $Endpoint failed with exit code $($result.ExitCode): $detail"
        if ($detail -match 'HTTP 404') {
            $message += " Check that $($script:GistIdVariable) names an existing gist and that 'gh auth status' shows the account that owns it."
        }
        throw $message
    }
    return $result.StdOut
}

function Invoke-GitHubRead {
    # Fetches a URL from GitHub without gh and returns the body as UTF-8 text. No login is
    # needed to read a gist: anyone with a secret gist's ID can read it. GitHub then allows 60
    # requests an hour from one address; a token in GH_TOKEN or GITHUB_TOKEN, sent only with
    # -Api requests, raises that.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [uri] $Uri,

        # A request to the REST API, as opposed to a raw file download.
        [switch] $Api
    )

    # Shared caches, such as a company proxy, may otherwise answer from a copy up to a
    # minute old (GitHub sends Cache-Control: public, max-age=60).
    $headers = @{ 'Cache-Control' = 'no-cache' }
    if ($Api) {
        $headers['Accept'] = 'application/vnd.github+json'
        $headers['X-GitHub-Api-Version'] = '2022-11-28'
        $token = @($env:GH_TOKEN, $env:GITHUB_TOKEN) | Where-Object { $_ } | Select-Object -First 1
        if ($token) {
            $headers['Authorization'] = "Bearer $token"
        }
    }

    Write-Verbose "GET $Uri"
    $ProgressPreference = 'SilentlyContinue'
    try {
        $response = Invoke-WebRequest -Uri $Uri -Headers $headers -SkipHttpErrorCheck -ErrorAction Stop
    }
    catch {
        throw "Could not reach GitHub at ${Uri}: $($_.Exception.Message)"
    }

    $body = [System.Text.UTF8Encoding]::new($false).GetString($response.RawContentStream.ToArray())
    $status = [int]$response.StatusCode
    if ($status -eq 200) {
        return $body
    }

    $responseHeaders = @{}
    foreach ($name in 'X-RateLimit-Limit', 'X-RateLimit-Remaining', 'X-RateLimit-Reset') {
        $values = $null
        if ($response.Headers.TryGetValue($name, [ref] $values)) {
            $responseHeaders[$name] = @($values)[0]
        }
    }
    if (($status -in @(403, 429)) -and ($responseHeaders['X-RateLimit-Remaining'] -eq '0')) {
        $resetAt = [DateTimeOffset]::FromUnixTimeSeconds([long]$responseHeaders['X-RateLimit-Reset']).LocalDateTime
        throw "GitHub's limit of $($responseHeaders['X-RateLimit-Limit']) requests an hour from this address is used up until $($resetAt.ToString('t')). Wait until then, or set GH_TOKEN to a GitHub token to raise the limit."
    }
    if ($status -eq 404) {
        throw "GitHub has nothing at $Uri (HTTP 404). Check that $($script:GistIdVariable) names an existing gist."
    }
    $detail = try { ($body | ConvertFrom-Json).message } catch { $body.Trim() }
    throw "GitHub answered $Uri with HTTP ${status}: $detail"
}

function Find-Program {
    # Returns the full path of a program on PATH, or $null.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    $command = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Source }
    return $null
}

function Resolve-ClipboardTool {
    # Picks the programs that read and write the clipboard on macOS and Linux. PowerShell's
    # Get-Clipboard and Set-Clipboard are not used there: once one of these programs fails
    # (no display, or xclip reading an empty clipboard), they switch for the rest of the
    # session to a clipboard private to the PowerShell process, without reporting it.
    [CmdletBinding()]
    param()

    if ($IsMacOS) {
        # pbcopy and pbpaste choose their encoding from the locale.
        return [pscustomobject]@{
            Name           = 'pbcopy/pbpaste'
            CopyPath       = Find-Program 'pbcopy'
            CopyArguments  = @()
            PastePath      = Find-Program 'pbpaste'
            PasteArguments = @()
            Environment    = @{ LC_ALL = 'en_US.UTF-8' }
        }
    }

    $wayland = -not [string]::IsNullOrEmpty($env:WAYLAND_DISPLAY)
    $x11 = -not [string]::IsNullOrEmpty($env:DISPLAY)
    if (-not $wayland -and -not $x11) {
        throw "There is no graphical session (neither DISPLAY nor WAYLAND_DISPLAY is set), so there is no clipboard to use. $($script:NoClipboardHint)"
    }

    if ($wayland) {
        $wlCopy = Find-Program 'wl-copy'
        $wlPaste = Find-Program 'wl-paste'
        if ($wlCopy -and $wlPaste) {
            return [pscustomobject]@{
                Name           = 'wl-clipboard'
                CopyPath       = $wlCopy
                CopyArguments  = @()
                PastePath      = $wlPaste
                PasteArguments = @('--no-newline')
                Environment    = @{}
            }
        }
    }

    if ($x11) {
        $xclip = Find-Program 'xclip'
        if ($xclip) {
            return [pscustomobject]@{
                Name           = 'xclip'
                CopyPath       = $xclip
                CopyArguments  = @('-selection', 'clipboard', '-in')
                PastePath      = $xclip
                PasteArguments = @('-selection', 'clipboard', '-out')
                Environment    = @{}
            }
        }
    }

    $wanted = @(
        if ($wayland) { 'wl-clipboard (for Wayland)' }
        if ($x11) { 'xclip (for X11)' }
    ) -join ' or '
    throw "No clipboard program was found. Install $wanted. $($script:NoClipboardHint)"
}

function Read-SystemClipboard {
    # Returns the text on the system clipboard, exactly as it is there.
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($IsWindows) {
        # Uses the Windows clipboard API directly.
        return Get-Clipboard -Raw
    }

    $tool = Resolve-ClipboardTool
    $result = Invoke-NativeCommand -FilePath $tool.PastePath -ArgumentList $tool.PasteArguments -Environment $tool.Environment
    if ($result.ExitCode -ne 0) {
        throw "Could not read the clipboard with $($tool.Name) (exit code $($result.ExitCode)). If the clipboard is empty or holds no text, copy some text first. $($tool.Name) said: $($result.StdErr.Trim())"
    }
    return $result.StdOut
}

function Write-SystemClipboard {
    # Puts text on the system clipboard, or throws an error that says why it could not.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Text
    )

    if ($IsWindows) {
        Set-Clipboard -Value $Text
        return
    }

    $tool = Resolve-ClipboardTool
    $result = Invoke-NativeCommand -FilePath $tool.CopyPath -ArgumentList $tool.CopyArguments -Environment $tool.Environment -InputText $Text -LeavesBackgroundProcess
    if ($result.ExitCode -ne 0) {
        throw "Could not write the clipboard with $($tool.Name) (exit code $($result.ExitCode)). $($tool.Name) said: $($result.StdErr.Trim())"
    }
}

function Select-GistFile {
    # Takes a gist as the GitHub REST API returns it and returns its one file: an object
    # with filename, content, truncated and raw_url properties.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Json,

        [Parameter(Mandatory)]
        [string] $GistId
    )

    $gist = $Json | ConvertFrom-Json
    # Plain loops rather than 'ForEach-Object <member>', which honours -WhatIf from
    # Set-GistClipboard and would then return nothing.
    $files = @(foreach ($property in $gist.files.PSObject.Properties) { $property.Value })
    if ($files.Count -ne 1) {
        $names = @(foreach ($file in $files) { $file.filename }) -join ', '
        throw "Gist $GistId has $($files.Count) files ($names). GistClipboard needs a gist with exactly one file, so it knows which file to read and replace."
    }
    return $files[0]
}

function Set-GistClipboard {
    <#
    .SYNOPSIS
    Posts the contents of the system clipboard to the clipboard gist.

    .DESCRIPTION
    Replaces the contents of the only file in the gist named by the GIST_CLIPBOARD_ID
    environment variable with the text on the system clipboard. Run Get-GistClipboard on
    another machine to copy the text there.

    The gist must already exist, belong to the account gh is logged in as, and contain
    exactly one file. GitHub does not accept empty files, so blank text is refused.

    .PARAMETER Value
    Text to post instead of the clipboard contents. Accepts pipeline input; several lines
    from the pipeline are joined with the platform's newline.

    .EXAMPLE
    Set-GistClipboard

    Posts the current clipboard contents to the gist.

    .EXAMPLE
    Get-Content ./notes.txt | Set-GistClipboard

    Posts the contents of a file, for example on a machine without a usable clipboard.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(ValueFromPipeline)]
        [AllowEmptyString()]
        [string[]] $Value
    )

    begin {
        $lines = [System.Collections.Generic.List[string]]::new()
        $fromArguments = $PSBoundParameters.ContainsKey('Value')
    }

    process {
        if ($null -ne $Value) {
            $lines.AddRange($Value)
        }
    }

    end {
        $gistId = Get-GistClipboardId

        if ($fromArguments -or $lines.Count -gt 0) {
            $text = $lines -join [Environment]::NewLine
        }
        else {
            $text = Read-SystemClipboard
        }
        if ([string]::IsNullOrWhiteSpace($text)) {
            throw 'There is no text to post: it is empty or blank, and GitHub does not accept a blank gist file.'
        }

        $file = Select-GistFile -GistId $gistId -Json (Invoke-GhApi -Endpoint "gists/$gistId")
        if (-not $PSCmdlet.ShouldProcess("gist $gistId, file $($file.filename)", "Replace contents with $($text.Length) characters")) {
            return
        }

        $body = @{ files = @{ $file.filename = @{ content = $text } } } | ConvertTo-Json -Depth 4 -Compress
        $null = Invoke-GhApi -Method PATCH -Endpoint "gists/$gistId" -Body $body
        Write-Verbose "Posted $($text.Length) characters to gist $gistId ($($file.filename))."
    }
}

function Get-GistClipboard {
    <#
    .SYNOPSIS
    Copies the contents of the clipboard gist to the system clipboard.

    .DESCRIPTION
    Reads the only file in the gist named by the GIST_CLIPBOARD_ID environment variable
    and puts its text on the system clipboard.

    It reads straight from GitHub over HTTPS, so it needs neither the GitHub CLI (gh) nor a
    login: anyone with a secret gist's ID can read it. GitHub allows 60 such requests an
    hour from one address; set GH_TOKEN or GITHUB_TOKEN to a GitHub token to raise that.

    On Linux this needs a graphical session and xclip (X11) or wl-clipboard (Wayland); on
    macOS it uses pbcopy, and on Windows the Windows clipboard.

    .PARAMETER PassThru
    Also writes the text to the pipeline. Use it where there is no usable clipboard, such
    as an SSH session: the text is still returned, and a failed clipboard write becomes a
    warning instead of an error.

    .EXAMPLE
    Get-GistClipboard

    Copies the gist's text to the clipboard.

    .EXAMPLE
    Get-GistClipboard -PassThru | Set-Content ./notes.txt

    Saves the gist's text to a file as well.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [switch] $PassThru
    )

    $gistId = Get-GistClipboardId
    # GIST_CLIPBOARD_API_URL points the tests at a local server.
    $apiUrl = if ($env:GIST_CLIPBOARD_API_URL) { $env:GIST_CLIPBOARD_API_URL.TrimEnd('/') } else { 'https://api.github.com' }
    $file = Select-GistFile -GistId $gistId -Json (Invoke-GitHubRead -Api -Uri "$apiUrl/gists/$gistId")

    # The API returns at most 1 MB of a file's content and flags the rest as truncated;
    # the full text is at the file's raw URL.
    if ($file.truncated) {
        Write-Verbose "Gist file $($file.filename) is truncated in the API response; fetching $($file.raw_url)"
        $text = Invoke-GitHubRead -Uri $file.raw_url
    }
    else {
        $text = $file.content
    }

    try {
        Write-SystemClipboard -Text $text
        Write-Verbose "Copied $($text.Length) characters from gist $gistId ($($file.filename)) to the clipboard."
    }
    catch {
        $message = "Could not put the gist's text on the system clipboard. $($_.Exception.Message)"
        if ($PassThru) {
            Write-Warning $message
        }
        else {
            Write-Error -Message "$message Use -PassThru to get the text as output instead." -Category WriteError
        }
    }

    if ($PassThru) {
        $text
    }
}

Export-ModuleMember -Function Set-GistClipboard, Get-GistClipboard
