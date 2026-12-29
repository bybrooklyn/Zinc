# Zinc on a real Windows PC: tries everything that nobody can try without one, and writes it down.
# Unpack the kit that dev_tools/other_computers/win-check-kit.sh made, double-click START.cmd, and do what it says. About five
# minutes, two of them at the keyboard. Then send back the file zinc-check.txt.
#
# It changes nothing on this PC: all it writes goes into one folder under %TEMP%, which goes again
# at the end. It asks before it uses the clipboard or OneDrive. No administrator. Nothing is sent anywhere.
#   -NoQuestions   only what needs nobody at the keyboard
#   -Zn PATH       this zn.exe instead of the one beside the script
param([string]$Zn = '', [switch]$NoQuestions)
# (only plain ASCII in this file: PowerShell 5 reads it in the PC's old code page)
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$kit = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $Zn) { $Zn = Join-Path $kit 'zn.exe' }
if (-not (Test-Path -LiteralPath $Zn)) { Write-Host "There is no zn.exe beside this script. Unpack the whole kit first."; exit 1 }
$Zn = (Resolve-Path -LiteralPath $Zn).ProviderPath
$began = Get-Date
$utf8 = New-Object Text.UTF8Encoding $false
$report = New-Object Text.StringBuilder
$bad = New-Object Collections.ArrayList
$umlaut = [string][char]0xFC

# --- what is written down ---

function Note([string]$text) { [void]$report.AppendLine($text) }
function Head([string]$text) {
    Note ''
    Note "== $text"
    Write-Host ''
    Write-Host "== $text"
}
# One finding. $state: ok, FAIL, or -- for a fact.
function Say([string]$state, [string]$what, [string]$detail = '') {
    $l = "{0,-4}  {1}" -f $state, $what
    if ($detail -and $detail -notmatch "`n") { $l += ": $detail" }
    Note $l
    if ($detail -match "`n") { foreach ($x in ($detail.TrimEnd() -split "`r?`n")) { Note "      $x" } }
    if ($state -eq 'FAIL') { [void]$bad.Add($what); Write-Host $l -ForegroundColor Red } else { Write-Host $l }
}
function Last([string]$text, [int]$max) { if ($text.Length -gt $max) { '... ' + $text.Substring($text.Length - $max) } else { $text } }

# --- running a program ---

function Quoted([string]$s) {
    if ($s -and $s -notmatch '[\s"]') { return $s }
    '"' + ($s -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}
# Its output as UTF-8, its exit code, how long it took. After $seconds it ends, with all it started.
$script:n = 0
function Run([string]$exe, [string[]]$words, [int]$seconds, [string]$dir = $work) {
    $script:n++
    $o = Join-Path $root "out-$($script:n).txt"
    $e = Join-Path $root "err-$($script:n).txt"
    $line = ($words | ForEach-Object { Quoted $_ }) -join ' '
    $t = [Diagnostics.Stopwatch]::StartNew()
    $r = @{ code = -1; out = ''; err = ''; ms = 0; late = $false }
    try {
        $p = @{ FilePath = $exe; WorkingDirectory = $dir; RedirectStandardOutput = $o; RedirectStandardError = $e; PassThru = $true; NoNewWindow = $true }
        if ($line) { $p.ArgumentList = $line }
        $x = Start-Process @p
        $null = $x.Handle # (without this there is no exit code)
        if (-not $x.WaitForExit($seconds * 1000)) {
            $r.late = $true
            & taskkill.exe /t /f /pid $x.Id 2>&1 | Out-Null
            [void]$x.WaitForExit(5000)
        } else { $x.WaitForExit() }
        $r.code = $x.ExitCode
    } catch { $r.err = "$_" }
    $r.ms = [int]$t.ElapsedMilliseconds
    foreach ($k in @(@('out', $o), @('err', $e))) {
        if (Test-Path -LiteralPath $k[1]) {
            for ($i = 0; $i -lt 10; $i++) { try { $r[$k[0]] += [IO.File]::ReadAllText($k[1], $utf8); break } catch { Start-Sleep -Milliseconds 100 } }
        }
    }
    $r
}
function Ask([string]$q) {
    if ($NoQuestions) { return 'skipped' }
    while ($true) {
        $a = (Read-Host "$q  (y, n, or - to skip)").Trim().ToLower()
        if ($a -eq 'y') { return 'yes' }
        if ($a -eq 'n') { return 'no' }
        if ($a -eq '-' -or $a -eq '') { return 'skipped' }
    }
}

# --- a place of its own ---

$names = @{ USERPROFILE = $env:USERPROFILE; OneDrive = $env:OneDrive; USERNAME = $env:USERNAME; COMPUTERNAME = $env:COMPUTERNAME }
$was = @{}
foreach ($v in 'LOCALAPPDATA', 'APPDATA', 'USERPROFILE', 'TEMP', 'TMP', 'ZINC_WIN_COMMANDS', 'ZINC_TEST_TIER', 'ZINC_TEST_REPORT', 'ZINC_TEST_HANG_S', 'ZINC_TEST_FROM', 'ZINC_TEST_VERBOSE', 'TMPDIR') { $was[$v] = [Environment]::GetEnvironmentVariable($v) }
$id = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$root = Join-Path ([IO.Path]::GetTempPath()) "zinc-check-$id"
$work = Join-Path $root 'work'
$home_ = Join-Path $root "J${umlaut}rgen M" # a user's folder with a space and a letter that English has not
foreach ($d in $work, (Join-Path $home_ 'AppData\Local'), (Join-Path $home_ 'AppData\Roaming'), (Join-Path $root 'tmp')) { [void][IO.Directory]::CreateDirectory($d) }
$env:LOCALAPPDATA = Join-Path $home_ 'AppData\Local'
$env:APPDATA = Join-Path $home_ 'AppData\Roaming'
$env:USERPROFILE = $home_
$env:TEMP = $env:TMP = Join-Path $root 'tmp'
$cloud = $null
$servers = @()

try {
    Write-Host "This takes about five minutes. Leave this window in front, and other programs alone."
    $may_clip = 'skipped'; $may_cloud = 'skipped'
    if (-not $NoQuestions) {
        $may_clip = Ask "May it use the clipboard for a moment? A text in it is put back after"
        if ($names.OneDrive -and (Test-Path -LiteralPath $names.OneDrive)) { $may_cloud = Ask "May it make one small folder in your OneDrive, and delete it again" }
    }

    # ---------------------------------------------------------------------------------------------
    Head 'this PC'
    $v = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    Say '--' 'Windows' "$($v.ProductName) $($v.DisplayVersion) $($v.CurrentBuild).$($v.UBR) $env:PROCESSOR_ARCHITECTURE"
    $dll = Join-Path $env:SystemRoot 'System32\processmodel.dll'
    Say '--' 'processmodel.dll' $(if (Test-Path $dll) { (Get-Item $dll).VersionInfo.FileVersion } else { 'not there' })
    Say '--' 'administrator' "$(([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))"
    Say '--' 'terminal' $(if ($env:WT_SESSION) { 'Windows Terminal' } elseif ($env:TERM_PROGRAM) { $env:TERM_PROGRAM } else { 'the console window' })
    Say '--' 'window' "$([Console]::WindowWidth)x$([Console]::WindowHeight), code page $([Console]::OutputEncoding.CodePage), system's $([Text.Encoding]::Default.CodePage)"
    $seven = Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'
    Say '--' 'PowerShell' "this one $($PSVersionTable.PSVersion); 7 for all users: $(Test-Path $seven); language mode $($ExecutionContext.SessionState.LanguageMode)"
    Say '--' 'scripts allowed' ((Get-ExecutionPolicy -List | ForEach-Object { "$($_.Scope) $($_.ExecutionPolicy)" }) -join ', ')
    Say '--' 'user' "letters beyond English in the name: $($names.USERPROFILE -match '[^\x00-\x7f]'), a space: $($names.USERPROFILE -match ' ')"
    $docs = [Environment]::GetFolderPath('MyDocuments')
    Say '--' 'OneDrive' "installed: $([bool]$names.OneDrive); holds Documents: $([bool]($names.OneDrive -and $docs.StartsWith($names.OneDrive)))"
    Say '--' 'long paths' "$((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -ErrorAction SilentlyContinue).LongPathsEnabled)"
    try { $m = Get-MpComputerStatus -ErrorAction Stop; Say '--' 'Defender' "real time: $($m.RealTimeProtectionEnabled), against changes by strangers (controlled folders): $((Get-MpPreference -ErrorAction Stop).EnableControlledFolderAccess)" } catch { Say '--' 'Defender' 'did not say' }
    try { $c = Get-CimInstance Win32_ComputerSystem; $g = (Get-CimInstance Win32_VideoController | ForEach-Object { "$($_.Name) $($_.DriverVersion)" }) -join ', '; Say '--' 'hardware' "$((Get-CimInstance Win32_Processor | Select-Object -First 1).Name.Trim()), $([int]($c.TotalPhysicalMemory / 1GB)) GB, $g" } catch { Say '--' 'hardware' 'did not say' }
    $tools = @()
    foreach ($t in 'git', 'node', 'npm', 'python', 'py', 'cargo', 'dotnet', 'go', 'bun', 'zig') {
        $c = Get-Command $t -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($c -and $c.Source -notlike '*\WindowsApps\*') { $tools += $t } # (there lies a python.exe that only opens the Store)
    }
    Say '--' 'on PATH' ($tools -join ' ')

    # ---------------------------------------------------------------------------------------------
    Head 'zn starts'
    $r = Run $Zn @('version') 30
    Say $(if ($r.code -eq 0 -and $r.out) { 'ok' } else { 'FAIL' }) 'zn version' (($r.out + $r.err).Trim() + " ($($r.ms) ms the first time)")
    $r = Run $Zn @('version') 30
    Say '--' 'the second time' "$($r.ms) ms"
    $r = Run $Zn @('preflight', '--no-bench') 60
    Say $(if ($r.code -eq 0) { 'ok' } else { 'FAIL' }) 'zn preflight' ($r.out + $r.err)
    $r = Run $Zn @('doctor') 60
    Say $(if (-not $r.late -and $r.out) { 'ok' } else { 'FAIL' }) "zn doctor (exit $($r.code); there is no model here, so it has something to say)" ($r.out + $r.err)

    # ---------------------------------------------------------------------------------------------
    Head "commands: Windows' sandbox"
    $r = Run $Zn @('sandbox-check') 180
    Say $(if ($r.code -eq 0) { 'ok' } else { 'FAIL' }) "every rule holds ($([int]($r.ms / 1000)) s)" ($r.out + $r.err)
    # which programs start in it, and what comes out of them
    $tries = @(
        @('text comes as it is', "'a' + [char]0xE4 + [char]0x20AC + ' b'; Write-Error 'an error'; cmd /c 'echo from cmd& exit 3'", 'from cmd'),
        @('how wide a table may be', 'Write-Output ("w" * 300); try { $Host.UI.RawUI.BufferSize.Width } catch { "none" }; Get-ChildItem $env:SystemRoot\explorer.exe', 'explorer'),
        @('its folders', 'foreach ($d in $env:TEMP, $env:HOME, $env:APPDATA, $env:LOCALAPPDATA) { try { Set-Content $d\zinctry x -ErrorAction Stop; "written in $d" } catch { "not writable: $d" } }', 'written'),
        @('a big output', '1..20000 | ForEach-Object { "line $_ of a long output" }', '20000'),
        @('git', 'git --version; git init -q .; Set-Content a.txt x; git add a.txt; git -c user.name=a -c user.email=a@b commit -q -m one; git log --oneline; git status --short', 'one'),
        @('node', 'Set-Content n.js "console.log(6*7)"; node n.js', '42'),
        @('npm', 'npm --version', '\d+\.\d+'),
        @('python', 'python -c "print(6*7)"', '42'),
        @('py', 'py -c "print(6*7)"', '42'),
        @('cargo', 'cargo init -q --name a .; cargo run -q', 'Hello'),
        @('dotnet', 'dotnet --version', '\d+\.\d+'),
        @('go', 'Set-Content a.go "package main; func main() { println(42) }"; go run a.go', '42'),
        @('bun', 'bun -e "console.log(6*7)"', '42')
    )
    foreach ($t in $tries) {
        if ($t[0] -match '^(git|node|npm|python|py|cargo|dotnet|go|bun)$' -and $tools -notcontains $t[0]) { continue }
        $r = Run $Zn @('__pc-check', 'run', $t[1]) 60
        $text = $r.out + $r.err
        $state = if ($r.late -or $text -match 'did not start') { 'FAIL' } elseif ($text -match $t[2]) { 'ok' } else { 'FAIL' }
        Say $state "$($t[0]) in the sandbox ($($r.ms) ms)" $(if ($state -eq 'ok' -and $t[0] -match '^(node|npm|python|py|go|bun|dotnet)$') { '' } else { Last $text 1500 })
    }

    # ---------------------------------------------------------------------------------------------
    Head 'files'
    function Prepare([string]$dir) {
        [void][IO.Directory]::CreateDirectory($dir)
        [IO.File]::WriteAllText((Join-Path $dir "a file, $umlaut.txt"), "zincfirst ${umlaut}ber`r`ntwo`r`n", (New-Object Text.UTF8Encoding $true))
        [IO.File]::WriteAllText((Join-Path $dir 'plain.txt'), "zincsecond two`nthree`n", $utf8)
    }
    function Files([string]$what, [string]$dir) {
        $r = Run $Zn @('__pc-check', 'files', $dir) 60
        Say $(if ($r.code -eq 0) { 'ok' } else { 'FAIL' }) "$what ($($r.ms) ms)" $(if ($r.code -eq 0) { '' } else { $r.out + $r.err })
    }
    $d = Join-Path $root "my project $umlaut"
    Prepare $d
    Files 'in a folder with a space and an umlaut' $d
    # longer than the 260 letters that old programs can name
    $long = $root
    for ($i = 0; $i -lt 6; $i++) { $long += '\' + ('long' * 12) + $i }
    & robocopy.exe $d $long /e 2>&1 | Out-Null # (PowerShell 5 cannot make such a path, robocopy can)
    if ($LASTEXITCODE -lt 8) { Files "in a path of $($long.Length) letters" $long } else { Say '--' 'a long path' 'could not be made here' }
    # another program (a virus scanner, a sync) has the file open for a second and a half
    $d = Join-Path $root 'held'
    Prepare $d
    $f = Join-Path $d 'plain.txt'
    $job = [PowerShell]::Create().AddScript('param($f) $s = [IO.File]::Open($f, "Open", "Read", "None"); Start-Sleep -Milliseconds 1500; $s.Close()').AddArgument($f)
    $h = $job.BeginInvoke()
    Start-Sleep -Milliseconds 300
    Files 'while another program holds a file for 1.5 s' $d
    [void]$job.EndInvoke($h); $job.Dispose()
    # a link in the project that leads out of it is not followed
    $d = Join-Path $root 'linked'
    Prepare $d
    [void][IO.Directory]::CreateDirectory((Join-Path $root 'outside'))
    try { [void](New-Item -ItemType Junction -Path (Join-Path $d 'junction') -Target (Join-Path $root 'outside') -ErrorAction Stop); $r = Run $Zn @('__pc-check', 'files', $d) 60; Say '--' 'with a junction in it' ($r.out + $r.err) } catch { Say '--' 'a junction' "$_" }
    if ($may_cloud -eq 'yes') {
        $cloud = Join-Path $names.OneDrive "zinc-check-$id"
        Prepare $cloud
        Write-Host '      (OneDrive takes the files over, up to 40 seconds)'
        $f = Join-Path $cloud 'plain.txt'
        $mine = $false
        for ($i = 0; $i -lt 40 -and -not $mine; $i++) { Start-Sleep 1; $mine = [bool]((Get-Item -LiteralPath $f -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) }
        Say '--' 'OneDrive took the files over' "$mine, after $i s; attributes $((Get-Item -LiteralPath $f -Force).Attributes)"
        Files 'in OneDrive' $cloud
        & attrib.exe +U -P $f 2>&1 | Out-Null # only in the cloud: the next one who reads it brings it back
        Start-Sleep 5
        Say '--' 'only in the cloud' "$((Get-Item -LiteralPath $f -Force).Attributes)"
        Files 'in OneDrive, with a file that is only in the cloud' $cloud
    } else { Say '--' 'OneDrive' $may_cloud }

    # ---------------------------------------------------------------------------------------------
    Head "Zinc's own tests"
    $tests = Join-Path $kit 'zn-tests.exe'
    if (Test-Path -LiteralPath $tests) {
        Write-Host '      (up to three minutes)'
        Copy-Item -Recurse -LiteralPath (Join-Path $kit 'src') -Destination $work
        $tsv = Join-Path $root 'tests.tsv'
        $env:ZINC_TEST_TIER = 'unit'; $env:ZINC_TEST_REPORT = $tsv; $env:ZINC_TEST_HANG_S = '60'; $env:ZINC_TEST_VERBOSE = '1'; $env:TMPDIR = $env:TEMP
        $until = (Get-Date).AddSeconds(180)
        $err = ''; $crashed = @(); $env:ZINC_TEST_FROM = ''
        for ($go = 0; $go -lt 30; $go++) { # one that takes the program down is named, and the others go on behind it
            $left = [int]($until - (Get-Date)).TotalSeconds
            if ($left -lt 5) { break }
            $r = Run $tests @() $left
            $err += $r.err
            if ($r.late -or $r.code -eq 0 -or $r.code -eq 1) { break }
            $at = [regex]::Matches($r.err, '(?m)^start (.+?)\r?$')
            if ($at.Count -eq 0) { break }
            $name = $at[$at.Count - 1].Groups[1].Value
            $crashed += "$name (exit $($r.code))"
            $env:ZINC_TEST_FROM = ">$name"
        }
        $env:ZINC_TEST_FROM = ''
        $rows = @(if (Test-Path $tsv) { [IO.File]::ReadAllLines($tsv, $utf8) })
        $fail = @($rows | Where-Object { $_ -like "fail`t*" } | ForEach-Object { ($_ -split "`t")[3] })
        $pass = @($rows | Where-Object { $_ -like "pass`t*" }).Count
        $skip = @($rows | Where-Object { $_ -like "skip`t*" }).Count
        Say $(if ($fail.Count -eq 0 -and $crashed.Count -eq 0 -and $pass -gt 0) { 'ok' } else { 'FAIL' }) "$pass passed, $skip skipped, $($fail.Count) failed, $($crashed.Count) crashed$(if ($r.late) { ', and the time ran out' })" ((@($crashed | ForEach-Object { "crashed: $_" }) + @($fail | ForEach-Object { "failed: $_" })) -join "`n")
        # what each of them said: from its "start" to the next
        foreach ($f in ($fail + ($crashed -replace ' \(exit.*', '')) | Select-Object -Unique -First 40) {
            $i = $err.IndexOf("start $f")
            if ($i -lt 0) { continue }
            $j = $err.IndexOf("`nstart ", $i + 6)
            if ($j -lt 0) { $j = $err.Length }
            $said = ($err.Substring($i, $j - $i) -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 25) -join "`n"
            Note ''
            Note $said
        }
        if ($r.late) { Note 'slowest:'; $rows | ForEach-Object { , ($_ -split "`t") } | Sort-Object { [int]$_[1] } -Descending | Select-Object -First 5 | ForEach-Object { Note "      $($_[1]) ms  $($_[3])" } }
    } else { Say '--' 'the tests' 'zn-tests.exe is not in the kit' }
    foreach ($v in 'ZINC_TEST_TIER', 'ZINC_TEST_REPORT', 'ZINC_TEST_HANG_S', 'ZINC_TEST_VERBOSE', 'TMPDIR') { [Environment]::SetEnvironmentVariable($v, $was[$v]) }

    # ---------------------------------------------------------------------------------------------
    Head 'the clipboard'
    $kept = $null
    if ($may_clip -eq 'yes') {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $c = [Windows.Forms.Clipboard]
        try {
            if ($c::ContainsText()) { $kept = $c::GetText() }
            elseif ($c::GetDataObject() -and $c::GetDataObject().GetFormats().Count -gt 0) { throw 'it holds something else than text, which could not be put back' }
            $c::SetText("one`r`n${umlaut}ber")
            $r = Run $Zn @('__pc-check', 'clip') 20
            Say $(if ($r.out -match "text, 9 bytes: one") { 'ok' } else { 'FAIL' }) 'text out of it' $r.out
            $b = New-Object Drawing.Bitmap 40, 30
            [Drawing.Graphics]::FromImage($b).Clear([Drawing.Color]::Red)
            $c::SetImage($b)
            $r = Run $Zn @('__pc-check', 'clip') 20
            Say $(if ($r.out -match 'picture, 40x30') { 'ok' } else { 'FAIL' }) 'a picture out of it' $r.out
            $c::SetText('zinc check')
        } catch { Say '--' 'the clipboard' "$_" }
    } else { Say '--' 'the clipboard' $may_clip }

    # ---------------------------------------------------------------------------------------------
    if (-not $NoQuestions) {
        Head 'the keyboard'
        Write-Host '      Now you: press each key that is named. It goes on by itself.'
        $o = Join-Path $root 'keys.txt'
        # (straight on this window: nothing may stand between it and the keys)
        & $Zn __pc-check keys | Out-File -LiteralPath $o -Encoding UTF8
        $t = [IO.File]::ReadAllText($o)
        Say $(if ($t -match '(?m)^Enter: <0d>') { 'ok' } else { 'FAIL' }) 'Enter arrives by itself' $t

        Head 'zinc itself'
        $model = Join-Path $kit 'src\testdata\qwen4_tiny'
        if (Test-Path -LiteralPath $model) {
            $port = 18000 + (Get-Random -Maximum 900)
            $log = Join-Path $root 'serve.txt'
            $server = Start-Process -FilePath $Zn -ArgumentList (@('serve', '--model', $model, '--port', "$port", '--gpu', 'off') | ForEach-Object { Quoted $_ }) -WorkingDirectory $work -RedirectStandardOutput $log -RedirectStandardError "$log.err" -PassThru -NoNewWindow
            $servers += $server
            $up = $false
            for ($i = 0; $i -lt 40 -and -not $up; $i++) { Start-Sleep -Milliseconds 500; try { $up = (Invoke-WebRequest -UseBasicParsing "http://127.0.0.1:$port/health" -TimeoutSec 2).StatusCode -eq 200 } catch {} }
            Say $(if ($up) { 'ok' } else { 'FAIL' }) 'zn serve answers' $(if ($up) { "after $($i / 2) s" } else { Last ([IO.File]::ReadAllText("$log.err") + [IO.File]::ReadAllText($log)) 1500 })
            if ($up) {
                Write-Host ''
                Write-Host '      Now zinc opens in this window, with a toy model that answers nonsense. Please:'
                Write-Host '        1. type  hello  with some letters of your language, then Enter'
                Write-Host '        2. while it answers, press Esc'
                Write-Host '        3. type  /  and look at the list, then Esc'
                Write-Host '        4. make the window smaller and bigger'
                Write-Host '        5. type  /exit  and Enter'
                [void](Read-Host '      Enter opens it')
                $p = Join-Path $root "my project $umlaut"
                Push-Location -LiteralPath $p
                $env:ZINC_PORT = "$port"
                & $Zn chat
                $code = $LASTEXITCODE
                $env:ZINC_PORT = $null
                Pop-Location
                Say '--' 'zinc ended' "exit $code"
                foreach ($q in 'Did it open and could you type', 'Did every letter you typed show at once and as it is', 'Did an answer (nonsense is right) appear', 'Did Esc stop it', 'Did it look right after the window changed its size', 'Did anything flicker, jump or stay behind on the screen', 'Is this window as it was before, now') { Say '--' $q (Ask "      $q") }
                Say '--' 'in your words' (Read-Host '      Anything that looked wrong? One line, or just Enter')
                $data = Join-Path $env:LOCALAPPDATA 'zinc'
                Say $(if (Test-Path -LiteralPath $data) { 'ok' } else { 'FAIL' }) 'it kept its things in the folder of a user with an umlaut' $(if (Test-Path -LiteralPath $data) { (Get-ChildItem -LiteralPath $data | ForEach-Object Name) -join ' ' } else { (Get-ChildItem -LiteralPath $env:LOCALAPPDATA | ForEach-Object Name) -join ' ' })
            }
        }
    }
    if ($may_clip -eq 'yes' -and $c) { try { if ($kept) { $c::SetText($kept) } elseif ($c::ContainsText() -and $c::GetText() -eq 'zinc check') { $c::Clear() } } catch {} }
} catch {
    Say 'FAIL' 'the check itself' "$_ $($_.InvocationInfo.PositionMessage)"
} finally {
    foreach ($s in $servers) { if (-not $s.HasExited) { & taskkill.exe /t /f /pid $s.Id 2>&1 | Out-Null } }
    foreach ($v in $was.Keys) { [Environment]::SetEnvironmentVariable($v, $was[$v]) }
    if ($cloud -and (Test-Path -LiteralPath $cloud)) { Remove-Item -LiteralPath $cloud -Recurse -Force -ErrorAction SilentlyContinue }
    for ($i = 0; $i -lt 5 -and (Test-Path -LiteralPath $root); $i++) {
        & cmd.exe /d /c "rd /s /q `"\\?\$root`"" 2>&1 | Out-Null
        if (Test-Path -LiteralPath $root) { Start-Sleep 1 }
    }
    $left = @($root, $cloud) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
}

# ---------------------------------------------------------------------------------------------
$secs = [int]((Get-Date) - $began).TotalSeconds
$sum = "Zinc check, $secs s: " + $(if ($bad.Count) { "$($bad.Count) things failed:`r`n  " + ($bad -join "`r`n  ") } else { 'nothing failed' })
if ($left) { $sum += "`r`nCould not delete: $($left -join ', ')" }
$text = $sum + "`r`n" + $report.ToString()
# names of this PC and its user stay out, the longest first
foreach ($x in @(@($names.OneDrive, '<OneDrive>'), @($root, '<check>'), @($kit, '<kit>'), @($names.USERPROFILE, '<home>'), @($names.COMPUTERNAME, 'PC'), @($names.USERNAME, 'USER'))) {
    if ($x[0] -and $x[0].Length -gt 2) { $text = $text -replace [regex]::Escape($x[0]), $x[1].Replace('$', '$$'); $text = $text -replace [regex]::Escape($x[0].Replace('\', '/')), $x[1].Replace('$', '$$') }
}
$file = Join-Path $kit 'zinc-check.txt'
try { [IO.File]::WriteAllText($file, $text, (New-Object Text.UTF8Encoding $true)) } catch { $file = Join-Path ([Environment]::GetFolderPath('Desktop')) 'zinc-check.txt'; [IO.File]::WriteAllText($file, $text, (New-Object Text.UTF8Encoding $true)) }
Write-Host ''
Write-Host $sum -ForegroundColor $(if ($bad.Count) { 'Yellow' } else { 'Green' })
Write-Host ''
Write-Host "All of it is in $file"
Write-Host 'Send that one file back: drop it into the chat. It holds no names, no paths of yours and no keys; look into it first if you like.'
if (-not $NoQuestions) { & explorer.exe "/select,$file" }
exit $(if ($bad.Count) { 1 } else { 0 })
