# Tries Zinc on this PC's AMD (or Intel) graphics and writes down what came out. No model is needed or downloaded.
#   powershell -ExecutionPolicy Bypass -File amd-check.ps1 [path\to\zn.exe]
# Takes some minutes, ten at most, and up to 2 GB of the card's memory. The result is zinc-amd-check.txt in this folder: the card,
# its driver, the sizes of its memory, speeds. Your name, this PC's name and your folders are taken out; read it before you send it.
param([string]$Zn = 'zn')
$ErrorActionPreference = 'Continue'
$out = Join-Path (Get-Location) 'zinc-amd-check.txt'
$env:ZINC_GPU = 'vulkan'
$end = (Get-Date).AddMinutes(10)
$zn1 = (Get-Command $Zn -ErrorAction SilentlyContinue).Source
if (-not $zn1) { "no zn at $Zn"; exit 1 }
$v = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$script:lines = @("== zinc amd-check, Windows $($v.DisplayVersion) $($v.CurrentBuild).$($v.UBR)")
$script:lines += "cpu: $((Get-CimInstance Win32_Processor | Select-Object -First 1).Name.Trim())"
$script:lines += "RAM: $([math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)) GiB"
foreach ($g in Get-CimInstance Win32_VideoController) { $script:lines += "graphics: $($g.Name), driver $($g.DriverVersion)" }

# title, seconds at most, arguments; only = show lines with these words
function Step($title, $sec, $arguments, $only = '') {
    $script:lines += '', "== $title"
    $left = [int]($end - (Get-Date)).TotalSeconds
    if ($left -lt 5) { $script:lines += '(left out: ten minutes are over)'; return }
    Write-Host "$title ..."
    $o = [IO.Path]::GetTempFileName(); $e = [IO.Path]::GetTempFileName()
    $t = Get-Date
    $p = Start-Process -FilePath $zn1 -ArgumentList $arguments -NoNewWindow -PassThru -RedirectStandardOutput $o -RedirectStandardError $e
    $null = $p.Handle # (else ExitCode stays empty)
    $over = -not $p.WaitForExit(1000 * [math]::Min($sec, $left))
    if ($over) { $p.Kill(); $p.WaitForExit() }
    $text = @(Get-Content $o -Encoding UTF8) + @(Get-Content $e -Encoding UTF8)
    if ($only) { $text = $text | Select-String -Pattern $only -Context 0, 1 | ForEach-Object { $_.Line; $_.Context.PostContext } | Select-Object -Unique }
    $script:lines += $text
    # 0xC0000005 is a crash (often the driver's)
    $script:lines += "($(if ($over) { 'stopped: no end' } else { 'exit 0x{0:X}' -f $p.ExitCode }) after $([int]((Get-Date) - $t).TotalSeconds) s)"
    Remove-Item $o, $e -ErrorAction SilentlyContinue
}
Step 'zn version' 20 'version'
Step 'zn devices' 60 'devices'
Step 'zn doctor, the lines on graphics and memory' 60 'doctor --verbose' 'vulkan|gpu|ram |memory'
Step 'every kernel built, two products checked' 180 '__gpu-trial -1'
$env:ZINC_VK_NO_COOP = '1'
Step 'the same without cooperative matrices' 180 '__gpu-trial -1'
Remove-Item Env:ZINC_VK_NO_COOP
Step 'zn bench gpu' 120 'bench gpu'
Step 'zn plan' 60 'plan'
$text = ($script:lines -join "`r`n") -replace '\x1b\[[0-9;?]*[a-zA-Z]', ''
$text = $text.Replace($env:USERPROFILE, '~').Replace($env:USERNAME, 'USER').Replace($env:COMPUTERNAME, 'PC')
Set-Content -Path $out -Value $text -Encoding UTF8
$text
"`r`nWritten to $out. Read it, then send it."
