Set shell = CreateObject("WScript.Shell")
Set files = CreateObject("Scripting.FileSystemObject")
root = files.GetParentFolderName(WScript.ScriptFullName)
shell.Run "powershell.exe -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File """ & root & "\AzureTrack.ps1""", 0, False
