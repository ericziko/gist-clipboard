Set-StrictMode -Version Latest

# Name of the environment variable that holds the gist ID (or the gist's URL).
$script:GistIdVariable = 'GIST_CLIPBOARD_ID'

$script:ClipboardHint = 'On Linux, Get-Clipboard and Set-Clipboard need xclip and a graphical session (DISPLAY must be set).'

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

function Invoke-GhApi {
    # Runs 'gh api' and returns its standard output as a string. The process is started
    # directly, with UTF-8 on every stream, because PowerShell's native-command pipeline
    # decodes output with the console code page on Windows and splits it into lines.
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

    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new($gh.Source)
    foreach ($argument in @('api', '--method', $Method, $Endpoint)) {
        $startInfo.ArgumentList.Add($argument)
    }
    $hasBody = $PSBoundParameters.ContainsKey('Body')
    if ($hasBody) {
        $startInfo.ArgumentList.Add('--input')
        $startInfo.ArgumentList.Add('-')
    }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardInputEncoding = $utf8
    $startInfo.StandardOutputEncoding = $utf8
    $startInfo.StandardErrorEncoding = $utf8

    Write-Verbose "gh api --method $Method $Endpoint"
    $process = [System.Diagnostics.Process]::Start($startInfo)
    try {
        # Read both streams while writing, so a full pipe buffer on either side cannot deadlock.
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        try {
            if ($hasBody) {
                $process.StandardInput.Write($Body)
            }
            $process.StandardInput.Close()
        }
        catch [System.IO.IOException] {
            # gh exited before reading its input (for example, when it is not logged in).
            # Its exit code and error output, checked below, explain why.
            Write-Verbose "gh closed its input early: $($_.Exception.Message)"
        }
        $process.WaitForExit()
        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        $exitCode = $process.ExitCode
    }
    finally {
        $process.Dispose()
    }

    if ($exitCode -ne 0) {
        $detail = $stderr.Trim()
        if (-not $detail) { $detail = $stdout.Trim() }
        $message = "gh api --method $Method $Endpoint failed with exit code ${exitCode}: $detail"
        if ($detail -match 'HTTP 404') {
            $message += " Check that $($script:GistIdVariable) names an existing gist and that 'gh auth status' shows the account that owns it."
        }
        throw $message
    }
    return $stdout
}

function Get-GistFile {
    # Fetches the gist and returns its one file: an object with filename, content,
    # truncated and raw_url properties, as the GitHub REST API describes it.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $GistId
    )

    $gist = Invoke-GhApi -Endpoint "gists/$GistId" | ConvertFrom-Json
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
            $text = Get-Clipboard -Raw
        }
        if ([string]::IsNullOrWhiteSpace($text)) {
            throw "There is no text to post: the clipboard is empty or blank, and GitHub does not accept a blank gist file. $($script:ClipboardHint)"
        }

        $file = Get-GistFile -GistId $gistId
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
    and puts its text on the system clipboard, then reads the clipboard back to make sure
    the text arrived.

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
    $file = Get-GistFile -GistId $gistId

    # The API returns at most 1 MB of a file's content and flags the rest as truncated;
    # the full text is at the file's raw URL.
    if ($file.truncated) {
        Write-Verbose "Gist file $($file.filename) is truncated in the API response; fetching $($file.raw_url)"
        $text = Invoke-GhApi -Endpoint $file.raw_url
    }
    else {
        $text = $file.content
    }

    Set-Clipboard -Value $text

    # Set-Clipboard reports no failure when there is no clipboard to write to, so compare
    # what is there now. Line endings and trailing whitespace may legitimately differ.
    $readBack = Get-Clipboard -Raw
    $expected = ($text -replace '\r\n', "`n").TrimEnd()
    $actual = ("$readBack" -replace '\r\n', "`n").TrimEnd()
    if ($actual -ne $expected) {
        $message = "Could not put the gist's text on the system clipboard. $($script:ClipboardHint)"
        if ($PassThru) {
            Write-Warning $message
        }
        else {
            Write-Error -Message "$message Use -PassThru to get the text as output instead." -Category WriteError
        }
    }
    else {
        Write-Verbose "Copied $($text.Length) characters from gist $gistId ($($file.filename)) to the clipboard."
    }

    if ($PassThru) {
        $text
    }
}

Export-ModuleMember -Function Set-GistClipboard, Get-GistClipboard
