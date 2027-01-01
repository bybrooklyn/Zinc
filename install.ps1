#Requires -Version 5.1
# Zinc installer for Windows (x86_64): the release zn.exe for this CPU (checksum verified, chat
# UI built in), or a source build with a local Zig; then `zn doctor` and `zn setup`.
#   irm https://raw.githubusercontent.com/bybrooklyn/Zinc/main/install.ps1 | iex
#   $env:ZINC_FROM_SOURCE=1   always build from source: this directory if it is a Zinc checkout,
#                             else the release tag
#   $env:ZINC_RELEASE_URL     where the binaries and SHA256SUMS are (default: latest release)
#   $env:ZINC_BIN_DIR         where zn.exe goes (default: %LOCALAPPDATA%\zinc\bin, put on PATH)
#   $env:ZINC_SKIP_SETUP=1    install zn, run `zn doctor`, do not run `zn setup`
# The data directory is %LOCALAPPDATA%\zinc (models, config, conversations).
# No admin rights are used; only the user's own PATH is changed.
& { # a scope of its own: iex runs this in the user's own session, which must stay as it was
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue" # Invoke-WebRequest is slow with a progress bar
# GitHub needs TLS 1.2, which Windows PowerShell 5.1 does not always enable by itself
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072

$DataDir = Join-Path $env:LOCALAPPDATA "zinc"
$BinDir = if ($env:ZINC_BIN_DIR) { $env:ZINC_BIN_DIR } else { Join-Path $DataDir "bin" }
$ReleaseUrl = if ($env:ZINC_RELEASE_URL) { $env:ZINC_RELEASE_URL } else { "https://github.com/bybrooklyn/Zinc/releases/latest/download" }
$ZigVer = "0.17.1"
# what ziglang.org/download/index.json says for the x86_64-windows zip of $ZigVer (not read at install time)
$ZigSha = "b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e"
$Zn = Join-Path $BinDir "zn.exe"
# Who signs a release: SSH public keys, one a line (two while a key is being replaced), the
# same as in install.sh. The public half of Zinc's release key (the same key zn's packages
# trust, sign.zig): a release without its signature is not installed.
$ReleaseKeys = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPv222oR5J5ads9Jm1FsE6kJ9dbKcpm0P1h0SoXlU26/"

function Step($m) { Write-Host "`n==> $m" -ForegroundColor Cyan }

# build.zig.zon says .name = .zinc. Any project can say so and a build runs its code: the
# current directory is built only when the user asks too (ZINC_FROM_SOURCE=1).
function Test-ZincCheckout($dir) {
    $zon = Join-Path $dir "build.zig.zon"
    return (Test-Path (Join-Path $dir "build.zig")) -and (Test-Path $zon) -and
        ((Get-Content $zon -Raw) -match '(?m)^\s*\.name\s*=\s*\.zinc(\s|,|$)')
}

# The tag the source fallback clones: $env:ZINC_RELEASE_TAG, else a tagged
# $env:ZINC_RELEASE_URL, else the latest release's tag. Never floating main.
function Get-ReleaseTag {
    if ($env:ZINC_RELEASE_TAG) { return $env:ZINC_RELEASE_TAG }
    if ($ReleaseUrl -match '/releases/download/(v[^/]+)') { return $Matches[1] }
    try {
        $r = Invoke-RestMethod -UseBasicParsing -Uri "https://api.github.com/repos/bybrooklyn/Zinc/releases/latest"
        if ($r.tag_name) { return $r.tag_name }
    } catch {}
    return $null
}

# Back up an existing zn.exe to zn.exe.bak, once a run (the avx512 install after v3
# keeps the first backup). A .bak that is a regular file is an earlier run's backup (of
# any older zn.exe: every upgrade leaves one) and is replaced; a link or a folder of that
# name was never made here: stop, both left untouched.
$ZnRun = @{ BackedUp = $false }
function Backup-Zn {
    if ($ZnRun.BackedUp) { return }
    $ZnRun.BackedUp = $true
    if (-not (Test-Path $Zn)) { return }
    $bak = "$Zn.bak"
    if (Test-Path $bak) {
        $item = Get-Item -Force $bak
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "zn: zn.exe.bak is not a file this installer made (a link or a folder): leaving zn.exe and zn.exe.bak untouched; move it aside and re-run"
        }
    }
    Copy-Item $Zn $bak -Force
}

# The Zinc checkout in $dir at release tag $tag: a fresh tag clone, or the tag fetched
# into an existing clone and checked out. Never `git pull`: in an earlier run's tag
# clone it re-fetches that same tag (an upgrade rebuilt the old release), and in an
# older clone of main it floats on main.
function Sync-Src($dir, $tag, $url) {
    if (Test-Path (Join-Path $dir ".git")) {
        git -C $dir fetch --depth 1 $url "refs/tags/${tag}:refs/tags/$tag"
        if ($LASTEXITCODE -eq 0) { git -C $dir checkout -q --detach "refs/tags/$tag" }
    } else {
        git clone --branch $tag --depth 1 $url $dir
    }
    if ($LASTEXITCODE -ne 0) { throw "zn: cannot fetch Zinc $tag into $dir (git is required for a source build)" }
}

if ([Environment]::Is64BitOperatingSystem -eq $false -or $env:PROCESSOR_ARCHITECTURE -ne "AMD64") {
    throw "zn: Windows builds are x86_64 only"
}
New-Item -ItemType Directory -Force -Path $BinDir, (Join-Path $DataDir "toolchain"), (Join-Path $DataDir "models") | Out-Null

# Windows does not replace a program while it runs
$running = @(Get-Process zn, zinc -ErrorAction SilentlyContinue | Where-Object { $_.Path -and (Split-Path $_.Path) -eq $BinDir })
if ($running.Count -gt 0) { throw "zn: Zinc is running: close it (`"zn stop`" ends a server), then run this again" }

# Download $name of the release into $dir. $false: the release has no such file. A network
# that fails stops the install: it is no reason to compile for minutes.
function Get-Asset($name, $dir) {
    try {
        Invoke-WebRequest -UseBasicParsing -Uri "$ReleaseUrl/$name" -OutFile (Join-Path $dir $name)
        return $true
    } catch {
        if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) { return $false }
        throw "zn: cannot download $ReleaseUrl/${name}: $($_.Exception.Message) Check the network and run this again"
    }
}

# Whether $file.sig is a signature of $file by one of $ReleaseKeys; $null: this computer cannot tell.
function Test-Signature($file) {
    $ErrorActionPreference = "Continue" # PowerShell 5.1 turns redirected stderr into errors
    $ssh = Get-Command ssh-keygen -ErrorAction SilentlyContinue
    if (-not $ssh) { return $null }
    # OpenSSH before 8.1 has no -Y and complains about the option
    if ((& $ssh.Source -Y verify 2>&1 | Out-String) -match "option") { return $null }
    $lines = $ReleaseKeys -split "`r?`n" | Where-Object { $_ -match "^ssh-" } | ForEach-Object { 'zinc namespaces="zinc-release" ' + $_ + "`n" }
    [IO.File]::WriteAllText("$file.keys", (-join $lines))
    # as a file, not through a pipe: a PowerShell pipe changes line ends
    $p = Start-Process -FilePath $ssh.Source -NoNewWindow -Wait -PassThru -RedirectStandardInput $file -RedirectStandardOutput "$file.out" -RedirectStandardError "$file.err" -ArgumentList "-Y verify -f `"$file.keys`" -I zinc -n zinc-release -s `"$file.sig`""
    return ($p.ExitCode -eq 0)
}

function Confirm-Signature($dir) {
    # fail closed: no key compiled in, no signature, or a computer that cannot tell
    # good from bad (no ssh-keygen from OpenSSH 8.1) all refuse the release
    if (-not $ReleaseKeys) { throw "zn: this installer has no release key compiled in: not installing an unsigned release. Build from source instead: `$env:ZINC_FROM_SOURCE=1" }
    if (-not (Get-Asset "SHA256SUMS.sig" $dir)) {
        throw "zn: this release has no signature: not installing it. Releases from before Zinc signed them can be built from source: `$env:ZINC_FROM_SOURCE=1 and `$env:ZINC_RELEASE_TAG=`"v...`""
    }
    $good = Test-Signature (Join-Path $dir "SHA256SUMS")
    if ($null -eq $good) { throw "zn: the signature of this release cannot be checked (that needs ssh-keygen from OpenSSH 8.1 or newer): not installing it. Nothing was installed. Please report it: https://github.com/bybrooklyn/Zinc/security" }
    elseif ($good) { Write-Host "Signature: made with Zinc's release key" }
    else { throw "zn: the signature of this release is wrong: somebody may have changed the files. Nothing was installed. Please report it: https://github.com/bybrooklyn/Zinc/security" }
}

# Download zn-x86_64-windows-$variant.exe, check it against SHA256SUMS and that file against its
# signature, install it as zn.exe. $false: no release to use (fall back to source); a wrong or
# missing checksum or signature stops the install.
function Install-Release($variant) {
    $name = "zn-x86_64-windows-$variant.exe"
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("zinc-" + [Guid]::NewGuid())
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        if (-not ((Get-Asset $name $tmp) -and (Get-Asset "SHA256SUMS" $tmp))) {
            Write-Host "no release binary at ${ReleaseUrl}: building from source"
            return $false
        }
        Confirm-Signature $tmp
        $line = Get-Content (Join-Path $tmp "SHA256SUMS") | Where-Object { $_ -match "^([0-9a-f]{64})  $([regex]::Escape($name))$" } | Select-Object -First 1
        if (-not $line) { throw "zn: no checksum for $name in SHA256SUMS: not installing it" }
        $want = $line.Substring(0, 64)
        $got = (Get-FileHash -Algorithm SHA256 (Join-Path $tmp $name)).Hash.ToLower()
        if ($got -ne $want) { throw "zn: checksum of $name is wrong: not installing it" }
        # back up an existing zn.exe before replacing it (idempotent re-runs keep zn.bak)
        Backup-Zn
        Copy-Item (Join-Path $tmp $name) $Zn -Force
        Write-Host "Installed: $Zn (release, $variant)"
        return $true
    } finally {
        Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    }
}

# The v3 build (AVX2) runs on any recent x86_64; its preflight says if the AVX-512 one would, and
# "any" says that v3 does not start here.
function Wants-Avx512 {
    $ErrorActionPreference = "Continue" # PowerShell 5.1 turns redirected stderr into errors
    $out = & $Zn preflight --no-bench 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        & $Zn --version 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { return "any" }
    }
    # (a zn from before the last two were asked for does not print them, and does not need them)
    return ($out -match "F:1 BW:1 VNNI:1 GFNI:1") -and ($out -notmatch "VBMI2?:0")
}

function Build-Source {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw "zn: git is required to build from source: install it and run this again" }
    Step "Checking Zig $ZigVer (bundles Zig, Clang and the linker)"
    $zig = Get-Command zig -ErrorAction SilentlyContinue
    if ($zig -and (& $zig.Source version) -eq $ZigVer) {
        $ZigBin = $zig.Source
    } else {
        $ZigDir = Join-Path $DataDir "toolchain\zig-x86_64-windows-$ZigVer"
        $ZigBin = Join-Path $ZigDir "zig.exe"
        if (-not (Test-Path $ZigBin)) {
            $zip = Join-Path $DataDir "toolchain\zig.zip"
            $file = "zig-x86_64-windows-$ZigVer.zip"
            Write-Host "Downloading Zig $ZigVer ..."
            Invoke-WebRequest -UseBasicParsing -Uri "https://ziglang.org/download/$ZigVer/$file" -OutFile $zip
            if ((Get-FileHash -Algorithm SHA256 $zip).Hash.ToLower() -ne $ZigSha) { throw "zn: the Zig download's checksum is wrong: not using it" }
            Expand-Archive -Path $zip -DestinationPath (Join-Path $DataDir "toolchain") -Force
            Remove-Item $zip -Force
        }
    }
    Write-Host "Using: $(& $ZigBin version) ($ZigBin)"

    Step "Building zn.exe with -Dcpu=native --release=fast"
    $src = Get-Location
    if (-not ($env:ZINC_FROM_SOURCE -and (Test-ZincCheckout $src))) {
        $src = Join-Path $DataDir "src"
        $tag = Get-ReleaseTag
        if (-not $tag) { throw "zn: no release tag to clone (set `$env:ZINC_RELEASE_TAG, such as v1.1.3)" }
        Write-Host "Fetching Zinc $tag (the release this install fell back from) ..."
        Sync-Src $src $tag "https://github.com/bybrooklyn/Zinc.git"
    }
    # the chat UI needs bun and bash (dev_tools/web_page/get-ui.sh); without them zn serves a small page
    if ((Get-Command bun -ErrorAction SilentlyContinue) -and (Get-Command bash -ErrorAction SilentlyContinue)) {
        Push-Location $src; bash dev_tools/web_page/get-ui.sh build/ui; Pop-Location
    } else { Write-Host "no bun or bash: zn will serve its small built-in page instead of the chat UI" }
    Push-Location $src
    & $ZigBin build -Dcpu=native --release=fast
    $rc = $LASTEXITCODE
    Pop-Location
    if ($rc -ne 0) { throw "zn: the build failed" }
    Backup-Zn
    Copy-Item (Join-Path $src "zig-out\bin\zn.exe") $Zn -Force
    Write-Host "Installed: $Zn (built for this CPU)"
}

Step "1/3 Installing zn"
if (-not $env:ZINC_FROM_SOURCE -and (Install-Release "v3")) {
    $want = Wants-Avx512
    if ("any" -eq $want) { if (-not (Install-Release "any")) { Build-Source } }
    elseif ($want) { $null = Install-Release "avx512" }
} else {
    Build-Source
}

# one program, two names: `zinc` opens the coding agent, `zn` is the rest
$Zinc = Join-Path $BinDir "zinc.exe"
try {
    Remove-Item $Zinc -Force -ErrorAction SilentlyContinue
    New-Item -ItemType HardLink -Path $Zinc -Target $Zn -ErrorAction Stop | Out-Null
} catch { Copy-Item $Zn $Zinc -Force }

# zn on the user's PATH
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if (($userPath -split ";") -notcontains $BinDir) {
    [Environment]::SetEnvironmentVariable("Path", ($(if ($userPath) { "$userPath;" } else { "" }) + $BinDir), "User")
    $env:Path = "$env:Path;$BinDir"
    Write-Host "Added $BinDir to your PATH (new terminals see it)"
}

Step "2/3 Checking this machine (zn doctor)"
& $Zn doctor

if ($env:ZINC_SKIP_SETUP) {
    Write-Host "`nZinc install complete. (setup skipped: ZINC_SKIP_SETUP=1; run `zn setup` when ready)" -ForegroundColor Green
    return
}

$done = "Zinc install complete."
Step "3/3 Setup: model, experts, MTP head, devices, context (zn setup)"
if ([Environment]::UserInteractive -and -not [Console]::IsInputRedirected) {
    & $Zn setup
    if ($LASTEXITCODE -ne 0) { $done = "zn is installed, but its setup did not finish. To go on:  zn setup" }
} else {
    Write-Host @"

No console to ask questions on; run the setup later with:  zn setup   (or zn setup --yes)
It downloads the model (42 GB; `zn pull --help` has a smaller one), picks the devices and the
context, and tries it once. Then:  zinc   for the coding agent, or   zn serve   for the web page
"@
}
Write-Host "`n$done" -ForegroundColor Green
}
