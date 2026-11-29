Set WshShell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
WshShell.CurrentDirectory = fso.BuildPath(scriptDir, "appletv_souvenirs")
WshShell.Run "pythonw.exe -u server.py", 0, False
