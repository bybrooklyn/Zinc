# Tries zinc's sandbox for commands on this PC and writes down what held.
#   powershell -ExecutionPolicy Bypass -File win-sandbox-check.ps1 path\to\zn.exe
# It works in a folder of its own under %TEMP%, which goes again, and turns commands on for this run only.
param([Parameter(Mandatory = $true)][string]$Zn)
$ErrorActionPreference = 'Continue'
$out = Join-Path (Get-Location) 'zinc-sandbox-check.txt'
$v = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$lines = @("Windows $($v.DisplayVersion) $($v.CurrentBuild).$($v.UBR) $env:PROCESSOR_ARCHITECTURE")
$dll = Join-Path $env:SystemRoot 'System32\processmodel.dll'
$lines += "processmodel.dll: $(if (Test-Path $dll) { (Get-Item $dll).VersionInfo.FileVersion } else { 'not there' })"
$lines += "administrator: $(([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))"
$env:ZINC_WIN_COMMANDS = '1'
$t = Get-Date
$lines += (& $Zn version 2>&1 | Out-String).Trim()
$lines += (& $Zn sandbox-check 2>&1 | Out-String).TrimEnd()
$lines += "exit $LASTEXITCODE after $([int]((Get-Date) - $t).TotalSeconds) s"
# names of this PC and its user stay out
$text = ($lines -join "`r`n").Replace($env:USERNAME, 'USER').Replace($env:COMPUTERNAME, 'PC')
Set-Content -Path $out -Value $text -Encoding UTF8
$text
"`r`nWritten to $out"
