<#
  Builds the portable release:  dist\Game Format Converter\  (Game Format Converter.exe + chdman.exe + gameInfo.db + licenses)
  a zip of it:                  dist\Game-Format-Converter-<version>-win64.zip
  and the source zip:           dist\Game-Format-Converter-<version>-source.zip   (CHD_Manager.pyw + chd-manager.sh + licenses + README)

  Needs:  Python 3 with tkinter (tested with 3.12; the python.org install has it) and
          7-Zip (only to unpack MAME's download).  Nothing else is installed except the pip
          packages PyInstaller and zstandard (zstandard is needed for RVZ and ZSO).

  Run from this folder:
      powershell -ExecutionPolicy Bypass -File build.ps1

  Options:
      -ChdmanPath C:\path\to\chdman.exe    use this chdman instead of downloading the latest one from MAME
#>
param([string]$ChdmanPath = "")

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$root = $PSScriptRoot

function Fail($msg) { Write-Host "`nERROR: $msg" -ForegroundColor Red; exit 1 }

# ---- 1. Python
try { $pyver = & python --version 2>&1 } catch { Fail "Python was not found. Install Python 3 from python.org (tick 'Add python.exe to PATH')." }
Write-Host "Using $pyver"
& python -c "import tkinter" 2>$null
if ($LASTEXITCODE -ne 0) { Fail "This Python has no tkinter. Reinstall Python from python.org with the 'tcl/tk' option ticked." }

# ---- 2. PyInstaller and zstandard
Write-Host "Installing/updating PyInstaller and zstandard (pip)..."
& python -m pip install --quiet --upgrade pyinstaller zstandard
if ($LASTEXITCODE -ne 0) { Fail "Could not install PyInstaller and zstandard." }

# ---- 3. chdman
New-Item -ItemType Directory -Force "$root\build" | Out-Null
$chdman = "$root\build\chdman.exe"
if ($ChdmanPath) {
    if (-not (Test-Path $ChdmanPath)) { Fail "chdman not found at $ChdmanPath" }
    Copy-Item $ChdmanPath $chdman -Force
    Write-Host "Using chdman from $ChdmanPath"
} else {
    Write-Host "Looking up the latest MAME release on GitHub..."
    $rel = Invoke-RestMethod "https://api.github.com/repos/mamedev/mame/releases/latest" -Headers @{ 'User-Agent' = 'Game-Format-Converter-build' }
    $asset = $rel.assets | Where-Object { $_.name -match '^mame\d+b_(x64|64bit)\.exe$' } | Select-Object -First 1
    $sumsAsset = $rel.assets | Where-Object { $_.name -eq 'SHA256SUMS' } | Select-Object -First 1
    if (-not $asset -or -not $sumsAsset) { Fail "Could not find the Windows download or SHA256SUMS in release $($rel.tag_name). MAME may have renamed it; download chdman by hand and use -ChdmanPath." }
    foreach ($u in @($asset.browser_download_url, $sumsAsset.browser_download_url)) {
        if ($u -notlike 'https://github.com/mamedev/mame/*') { Fail "Unexpected download address: $u" }
    }
    $sevenZip = @("$env:ProgramFiles\7-Zip\7z.exe", "${env:ProgramFiles(x86)}\7-Zip\7z.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $sevenZip) { $c = Get-Command 7z -ErrorAction SilentlyContinue; if ($c) { $sevenZip = $c.Source } }
    if (-not $sevenZip) { Fail "7-Zip is needed to unpack MAME's download (it is opened, never run). Install it from 7-zip.org, or pass -ChdmanPath." }

    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("chdman_build_" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory $tmp | Out-Null
    try {
        Write-Host ("Downloading {0} ({1} MB) from github.com/mamedev/mame..." -f $asset.name, [math]::Round($asset.size / 1MB))
        $dl = Join-Path $tmp $asset.name
        Invoke-WebRequest $asset.browser_download_url -OutFile $dl -UseBasicParsing
        $sums = (Invoke-WebRequest $sumsAsset.browser_download_url -UseBasicParsing).Content
        if ($sums -is [byte[]]) { $sums = [Text.Encoding]::UTF8.GetString($sums) }   # GitHub serves it as raw bytes
        $want = ($sums -split "`n" | Where-Object { $_ -match [regex]::Escape($asset.name) } | Select-Object -First 1) -replace '^\s*([0-9a-fA-F]{64}).*$', '$1'
        $got = (Get-FileHash $dl -Algorithm SHA256).Hash
        if (-not $want -or $want.ToLower() -ne $got.ToLower()) { Fail "Checksum mismatch - download discarded." }
        Write-Host "SHA-256 verified."
        & $sevenZip e $dl "-o$tmp\x" chdman.exe -y | Out-Null
        if (-not (Test-Path "$tmp\x\chdman.exe")) { Fail "Could not extract chdman.exe." }
        Copy-Item "$tmp\x\chdman.exe" $chdman -Force
        Write-Host "Got chdman from MAME $($rel.tag_name)."
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---- 3b. gameInfo.db: the PlayStation game list used to name files (MIT, from the PSXPackager project;
#          pinned commit, fixed checksum). It goes in the zip, never in git.
$gameDb = "$root\build\gameInfo.db"
$dbUrl  = "https://raw.githubusercontent.com/RupertAvery/PSXPackager/453c0e7b11fa46d78fa1939473923699894fde03/Popstation.Database/Resources/gameInfo.db"
$dbSha  = "fdea8792f8f173e434fd094038e81c14b77db71c00d1c64a11f6ce5b49c4cce9"
if (-not ((Test-Path $gameDb) -and ((Get-FileHash $gameDb -Algorithm SHA256).Hash.ToLower() -eq $dbSha))) {
    Write-Host "Downloading gameInfo.db from github.com/RupertAvery/PSXPackager (pinned commit)..."
    Invoke-WebRequest $dbUrl -OutFile $gameDb -UseBasicParsing
    if ((Get-FileHash $gameDb -Algorithm SHA256).Hash.ToLower() -ne $dbSha) { Remove-Item $gameDb -Force; Fail "gameInfo.db checksum mismatch - download discarded." }
    Write-Host "SHA-256 verified."
}

# ---- 4. exe
# PyInstaller runs with only Python's and Windows' own folders on PATH. Otherwise it packs whatever DLLs the build machine
# has lying around: on GitHub's Windows runners an OpenSSL install (found for the program's find_library("libcrypto-3-x64"),
# which only Linux and macOS use) and, with it, ~45 copies of Windows' own C runtime (ucrtbase.dll, api-ms-win-*.dll):
# 3 MB the exe never needs.
Write-Host "Building the exe..."
$pyexe = (& python -c "import sys; print(sys.executable)").Trim()
$pydirs = (& python -c "import sys, os; print(';'.join(dict.fromkeys(os.path.join(p, s) for p in (sys.prefix, sys.base_prefix) for s in ('', 'Scripts', 'DLLs'))))").Trim()
$savedPath = $env:PATH
$env:PATH = "$pydirs;$env:SystemRoot\System32;$env:SystemRoot;$env:SystemRoot\System32\Wbem"
try {
    & $pyexe -m PyInstaller --noconfirm --clean --onefile --windowed --name "Game Format Converter" `
        --icon "$root\assets\icon.ico" --add-data "${chdman};." --hidden-import zstandard --hidden-import zstandard.backend_c `
        --distpath "$root\build\exe" --workpath "$root\build\work" --specpath "$root\build" "$root\CHD_Manager.pyw"
    $piRc = $LASTEXITCODE
} finally {
    $env:PATH = $savedPath
}
if ($piRc -ne 0 -or -not (Test-Path "$root\build\exe\Game Format Converter.exe")) { Fail "PyInstaller failed." }
# Check what went in: none of the build machine's stray DLLs.
$stray = & python -c @'
import re, sys
from PyInstaller.archive.readers import CArchiveReader
names = list(CArchiveReader(sys.argv[1]).toc)
print(' '.join(n for n in names if re.fullmatch(r'(?i)(api-ms-win-.*|ucrtbase|libcrypto-3-x64|libssl-3-x64)[.]dll', n)))
'@ "$root\build\exe\Game Format Converter.exe"
if ($LASTEXITCODE -ne 0) { Fail "Could not list what is inside the exe." }
if ($stray) { Fail "The exe picked up DLLs from the build machine that it must not carry: $($stray -join ', ')" }

# ---- 5. portable folder + zip
$ver = (Select-String -Path "$root\CHD_Manager.pyw" -Pattern '^APP_VER\s*=\s*"([^"]+)"').Matches[0].Groups[1].Value
$out = "$root\dist\Game Format Converter"
Remove-Item "$root\dist" -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force $out | Out-Null
Copy-Item "$root\build\exe\Game Format Converter.exe" $out
Copy-Item $chdman "$out\chdman.exe"
Copy-Item $gameDb "$out\gameInfo.db"
Copy-Item "$root\LICENSE", "$root\THIRD_PARTY_NOTICES.txt", "$root\README.md", "$root\chdm.cmd" $out
$zip = "$root\dist\Game-Format-Converter-$ver-win64.zip"
Compress-Archive -Path $out -DestinationPath $zip -Force

# ---- 6. source zip (Linux/macOS, and anyone who would rather not run the exe). Python's zipfile is used because
#         Compress-Archive can't mark chd-manager.sh as executable. The in-app updater on those systems reads this zip.
$srcZip = "$root\dist\Game-Format-Converter-$ver-source.zip"
$srcPy = @'
import sys, zipfile, os
root, dest = sys.argv[1], sys.argv[2]
files = ["CHD_Manager.pyw", "chd-manager.sh", "LICENSE", "THIRD_PARTY_NOTICES.txt", "README.md"]
with zipfile.ZipFile(dest, "w", zipfile.ZIP_DEFLATED) as z:
    for name in files:
        data = open(os.path.join(root, name), "rb").read()
        if name.endswith(".sh"):
            data = data.replace(b"\r\n", b"\n")
        zi = zipfile.ZipInfo("Game-Format-Converter/" + name, date_time=(2026, 1, 1, 0, 0, 0))
        zi.compress_type = zipfile.ZIP_DEFLATED
        zi.external_attr = ((0o755 if name.endswith(".sh") else 0o644) | 0o100000) << 16
        z.writestr(zi, data)
'@
$srcPy | & python - $root $srcZip
if ($LASTEXITCODE -ne 0 -or -not (Test-Path $srcZip)) { Fail "Could not make the source zip." }

Write-Host "`nDone." -ForegroundColor Green
Write-Host "  Folder: $out"
Write-Host "  Zip:    $zip  (SHA-256 $((Get-FileHash $zip -Algorithm SHA256).Hash))"
Write-Host "  Source: $srcZip  (SHA-256 $((Get-FileHash $srcZip -Algorithm SHA256).Hash))"
