@{
    RootModule           = 'GistClipboard.psm1'
    ModuleVersion        = '0.1.0'
    GUID                 = '9266ced1-bdfd-496d-a585-91538990fabe'
    Author               = 'Eric Ziko'
    Copyright            = '(c) Eric Ziko. All rights reserved.'
    Description          = 'Uses a GitHub gist as a clipboard shared between machines. Set-GistClipboard posts the system clipboard to the gist; Get-GistClipboard copies the gist back into the system clipboard. Requires the GitHub CLI (gh), logged in.'
    PowerShellVersion    = '7.0'
    CompatiblePSEditions = @('Core')
    FunctionsToExport    = @('Set-GistClipboard', 'Get-GistClipboard')
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @()
    PrivateData          = @{
        PSData = @{
            Tags       = @('gist', 'github', 'clipboard', 'Windows', 'macOS', 'Linux')
            ProjectUri = 'https://github.com/ericziko/gist-clipboard'
        }
    }
}
