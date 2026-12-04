#Requires -Version 5.1
<#
.SYNOPSIS
    Build a Windows FFmpeg2Discord.exe with PyInstaller.

.DESCRIPTION
    Produces a windowless (no console) FFmpeg2Discord application bundle
    (--onedir: an FFmpeg2Discord.exe plus a _internal/ folder).

    The script runs in two environments:

      * Natively on Windows  -> uses the local Python interpreter.
      * On Linux via Wine     -> uses a Windows Python installed in the Wine
                                 prefix (WINEPREFIX, defaults to ~/.wine), so
                                 PyInstaller emits a real Windows .exe.

    By default ffmpeg.exe, ffprobe.exe, jpegoptim.exe and the shared FFmpeg
    DLLs are bundled into the exe (read from $FFMPEG2DISCORD_TOOLS, or tools/);
    pass -SkipTools to build an exe that instead expects them on the system PATH.
    See README.md.

.PARAMETER PythonExe
    Optional explicit path to the base python.exe used to create the venv.

.PARAMETER WinePrefix
    Optional Wine prefix to use on Linux. Defaults to $HOME/.wine.

.EXAMPLE
    pwsh -File scripts/build-windows.ps1
#>
[CmdletBinding()]
param(
    [string]$PythonExe,
    [string]$WinePrefix,
    # Override the output name. Defaults to the CI naming scheme
    # FFmpeg2Discord-x86_64-<short-sha> (a directory; sha falls back to git,
    # then 'local').
    [string]$OutputName,
    # Skip bundling ffmpeg.exe/ffprobe.exe/jpegoptim.exe (the exe then relies on
    # them being on PATH). By default the tools are bundled into the exe.
    [switch]$SkipTools
)

$ErrorActionPreference = 'Stop'

# The repository root is the parent of this script's directory.
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

# Detect the host OS
# Windows PowerShell 5.1 has no $IsWindows variable and only runs on Windows.
if (Get-Variable -Name IsWindows -ErrorAction SilentlyContinue) {
    $onWindows = $IsWindows
} else {
    $onWindows = $true
}

# Configure Wine when running on a non-Windows host
if (-not $onWindows) {
    # Respect an inherited WINEPREFIX (e.g. baked into the CI image); otherwise
    # fall back to the parameter and finally to ~/.wine.
    if (-not $WinePrefix) { $WinePrefix = $env:WINEPREFIX }
    if (-not $WinePrefix) { $WinePrefix = Join-Path $env:HOME '.wine' }
    $env:WINEPREFIX = $WinePrefix
    if (-not $env:WINEDEBUG) { $env:WINEDEBUG = '-all' }
    Write-Host "[INFO] Non-Windows host detected; using Wine prefix '$WinePrefix'."
}

# Filesystem path used for existence checks (PowerShell accepts '/' on Windows).
$venvFs  = Join-Path $root 'venv/Scripts/python.exe'
# Relative Windows path handed to the interpreter (native python or `wine`).
$venvExe = 'venv\Scripts\python.exe'

# Run a Windows executable (the venv interpreter, py launcher, ...) with the
# given arguments, transparently routing through Wine on Linux.
function Invoke-Python {
    param(
        [Parameter(Mandatory)][string]$Executable,
        [Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments
    )
    if ($onWindows) { & $Executable @Arguments }
    else            { & wine $Executable @Arguments }

    if ($LASTEXITCODE -ne 0) {
        throw "Command failed with exit code ${LASTEXITCODE}: $Executable $($Arguments -join ' ')"
    }
}

# Ensure the ICU runtime is available for PyQt6.
#
# PyQt6-Qt6 6.8+ ships Qt6Core.dll built *with* ICU, but the wheel no longer
# bundles the ICU DLLs, so `import PyQt6.QtCore` fails with
# "DLL load failed ... icuuc.dll" unless ICU is present. We fetch a matched
# ICU release and drop the DLLs next to Qt6Core.dll so both the venv and the
# PyInstaller bundle can load them. The imported symbols are unversioned, so a
# recent ICU satisfies any current PyQt6; the versioned DLLs are kept because
# icuuc.dll depends on them by their versioned names.
function Install-QtIcu {
    $qtBin = Join-Path $root 'venv/Lib/site-packages/PyQt6/Qt6/bin'
    if (-not (Test-Path $qtBin)) { return }
    # Already provided (bundled by the wheel or a previous run)?
    if (Test-Path (Join-Path $qtBin 'icuuc.dll')) { return }

    $qtCore = Join-Path $qtBin 'Qt6Core.dll'
    if (-not (Test-Path $qtCore)) { return }
    # Only needed when Qt6Core actually imports icuuc.dll (older PyQt6 built
    # without ICU does not, and must not be burdened with a download).
    $probe = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($qtCore))
    if ($probe -notmatch 'icuuc\.dll') { return }

    Write-Host '[INFO] Fetching ICU runtime for PyQt6 (Qt6Core needs icuuc.dll)...'
    $icuUrl = 'https://github.com/unicode-org/icu/releases/download/release-78.3/icu4c-78.3-Win64-MSVC2022.zip'
    $tmp    = Join-Path ([System.IO.Path]::GetTempPath()) 'ffmpeg2discord-icu'
    $zip    = Join-Path $tmp 'icu.zip'
    $dir    = Join-Path $tmp 'extract'
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    Invoke-WebRequest -Uri $icuUrl -OutFile $zip -UseBasicParsing
    Expand-Archive -Path $zip -DestinationPath $dir -Force

    $icuuc = Get-ChildItem -Path $dir -Recurse -Filter 'icuuc*.dll' |
             Where-Object { $_.Name -match '^icuuc\d+\.dll$' } | Select-Object -First 1
    if (-not $icuuc) { throw 'Could not locate a versioned icuuc*.dll in the ICU archive.' }
    $icuVer = $icuuc.BaseName -replace '^icuuc', ''   # e.g. '78'
    foreach ($name in "icuuc$icuVer.dll", "icuin$icuVer.dll", "icudt$icuVer.dll") {
        $src = Get-ChildItem -Path $dir -Recurse -Filter $name | Select-Object -First 1
        if ($src) { Copy-Item $src.FullName (Join-Path $qtBin $name) -Force }
    }
    # Qt imports the unversioned name; expose it as a copy of the versioned DLL.
    Copy-Item (Join-Path $qtBin "icuuc$icuVer.dll") (Join-Path $qtBin 'icuuc.dll') -Force
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    Write-Host "[INFO] Installed ICU $icuVer runtime into PyQt6/Qt6/bin."
}

# Create the virtual environment if it does not exist yet
if (-not (Test-Path $venvFs)) {
    Write-Host '[INFO] Creating virtual environment...'
    if ($PythonExe) {
        Invoke-Python -Executable $PythonExe -Arguments @('-m', 'venv', 'venv')
    } elseif ($onWindows) {
        if    (Get-Command py     -ErrorAction SilentlyContinue) { Invoke-Python -Executable 'py'     -Arguments @('-3', '-m', 'venv', 'venv') }
        elseif (Get-Command python -ErrorAction SilentlyContinue) { Invoke-Python -Executable 'python' -Arguments @('-m', 'venv', 'venv') }
        else { throw 'No Python interpreter found. Install Python 3 and retry.' }
    } else {
        # Wine: a Windows Python must already be installed in the prefix.
        Invoke-Python -Executable 'python.exe' -Arguments @('-m', 'venv', 'venv')
    }
}

# Install dependencies
Write-Host '[INFO] Installing requirements...'
Invoke-Python -Executable $venvExe -Arguments @('-m', 'pip', 'install', '--no-cache-dir', '--upgrade', 'pip')
Invoke-Python -Executable $venvExe -Arguments @('-m', 'pip', 'install', '--no-cache-dir', '-r', 'requirements.txt')

# PyQt6 6.8+ needs the ICU runtime that the wheel omits; provide it if required.
Install-QtIcu

# Build with PyInstaller (--onedir). The tools/DLLs and the Python/Qt runtime
# ship as loose files: no per-launch extraction to a temp dir (faster startup) and
# the binaries are not recompressed into one archive. --optimize 2 trims the
# bundled bytecode (matches build-appimage.sh).
Write-Host '[INFO] Running PyInstaller...'
$pyinstallerArgs = @(
    '-m', 'PyInstaller',
    '--noconfirm', '--clean', '--onedir', '--noconsole', '--optimize', '2',
    '--name', 'FFmpeg2Discord',
    '--add-data', 'src\FFmpeg2DiscordUI.ui;.'
)

if ($SkipTools) {
    Write-Host '[WARN] -SkipTools set; the exe will rely on the tools being on PATH.'
} else {
    $toolsDir = $env:FFMPEG2DISCORD_TOOLS
    if (-not $toolsDir) { $toolsDir = Join-Path $root 'tools' }

    foreach ($tool in 'ffmpeg.exe', 'ffprobe.exe', 'jpegoptim.exe') {
        $toolPath = Join-Path $toolsDir $tool
        if (-not (Test-Path $toolPath)) {
            throw "Bundled tool '$tool' not found in '$toolsDir'. Build the tools first (scripts/build-deps-windows.sh) or pass -SkipTools."
        }
        # Under Wine the Windows interpreter needs a Windows path; Z: maps to /.
        $srcPath = if ($onWindows) { $toolPath } else { 'Z:' + $toolPath }
        $pyinstallerArgs += @('--add-binary', "$srcPath;tools")
        Write-Host "[INFO] Bundling $tool -> tools/$tool"
    }

    # Shared FFmpeg libraries (avcodec, avformat, ...) sit beside the exes so
    # ffmpeg.exe and ffprobe.exe load the same copy instead of each embedding it.
    foreach ($dll in Get-ChildItem -Path $toolsDir -Filter '*.dll') {
        $srcPath = if ($onWindows) { $dll.FullName } else { 'Z:' + $dll.FullName }
        $pyinstallerArgs += @('--add-binary', "$srcPath;tools")
        Write-Host "[INFO] Bundling $($dll.Name) -> tools/$($dll.Name)"
    }
}

$pyinstallerArgs += 'src\FFmpeg2Discord.py'
Invoke-Python -Executable $venvExe -Arguments $pyinstallerArgs

# PyInstaller's dependency scan also copies the FFmpeg DLLs (deps of the added
# ffmpeg.exe/ffprobe.exe) into _internal/, duplicating the tools/ copies. The app
# and the tools load them from tools/, so drop the redundant root duplicates
# (avcodec-*.dll alone is ~34 MB).
$internalDir = Join-Path $root 'dist/FFmpeg2Discord/_internal'
if (Test-Path $internalDir) {
    foreach ($dup in Get-ChildItem -Path $internalDir -Filter '*.dll' -File) {
        if (Test-Path (Join-Path $internalDir ('tools/' + $dup.Name))) {
            Remove-Item $dup.FullName -Force
            Write-Host "[INFO] Removed duplicate $($dup.Name) from _internal/ (kept tools/ copy)"
        }
    }
}

# Determine the output name (CI naming scheme). Mirrors
# scripts/build-appimage.sh: FFmpeg2Discord-x86_64-<short-sha> (a directory with
# --onedir). The SHA comes from CI, then git, then the literal 'local'.
if (-not $OutputName) {
    $sha = $env:CI_COMMIT_SHORT_SHA
    if (-not $sha) {
        try { $sha = (& git rev-parse --short HEAD 2>$null) } catch { $sha = $null }
    }
    if (-not $sha) { $sha = 'local' }
    $OutputName = "FFmpeg2Discord-x86_64-$sha"
}

# Move the artifact directory to the repo root and clean intermediate files.
$builtDir = Join-Path $root 'dist/FFmpeg2Discord'
if (-not (Test-Path $builtDir)) { throw "Build finished but $builtDir was not produced." }

$destDir = Join-Path $root $OutputName
if (Test-Path $destDir) { Remove-Item -Recurse -Force $destDir }
Move-Item -Force $builtDir $destDir
Remove-Item -Recurse -Force (Join-Path $root 'build')            -ErrorAction SilentlyContinue
Remove-Item -Recurse -Force (Join-Path $root 'dist')             -ErrorAction SilentlyContinue

Write-Host "[SUCCESS] Built $OutputName in the repository root."
