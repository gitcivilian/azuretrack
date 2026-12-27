$ErrorActionPreference = 'Stop'
$shell = New-Object -ComObject WScript.Shell
$desktop = [Environment]::GetFolderPath('Desktop')
$startMenu = [Environment]::GetFolderPath('StartMenu')
foreach ($folder in @($desktop, (Join-Path $startMenu 'Programs'))) {
    if (-not (Test-Path -LiteralPath $folder)) { throw "Shortcut directory does not exist: $folder" }
    $shortcut = $shell.CreateShortcut((Join-Path $folder 'AzureTrack.lnk'))
    $shortcut.TargetPath = Join-Path $env:WINDIR 'System32\wscript.exe'
    $shortcut.Arguments = '"' + (Join-Path $PSScriptRoot 'Launch AzureTrack.vbs') + '"'
    $shortcut.WorkingDirectory = $PSScriptRoot
    $shortcut.Description = 'Local Azure resource, cost and billing dashboard'
    $shortcut.IconLocation = "$env:WINDIR\System32\shell32.dll,17"
    $shortcut.Save()
}
'AzureTrack shortcuts installed on the Desktop and in the Start menu.'
