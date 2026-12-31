# build_win.ps1 — Build the VCV Rack plugin for Windows (MinGW-w64 ucrt64).
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File build_win.ps1
#
# Prerequisites:
#   MSYS2 ucrt64 gcc (auto-detected at C:\msys64\ucrt64\bin, like the
#   engine's own build_win.ps1) and the Windows Rack SDK extracted to
#   vendor\Rack-SDK (see README). RACK_DIR overrides the SDK location.
#
# Outputs:
#   octopus\build\liboctopus.a  — engine static lib (octopus\build_win.ps1)
#   engines\engine1..4.dll      — per-instance engine DSOs
#   plugin.dll                  — the Rack plugin
#   dist\Octopus\               — staged plugin folder for manual install
#
# The multi-test/dltest checks are Linux-only for now; CI gates Windows
# on build success plus a DLL dependency inspection.

$ErrorActionPreference = "Continue"

if (-not (Get-Command gcc -ErrorAction SilentlyContinue)) {
    $msysGcc = "C:\msys64\ucrt64\bin"
    if (Test-Path "$msysGcc\gcc.exe") {
        $env:Path = "$msysGcc;$env:Path"
        Write-Host "Using gcc from: $msysGcc" -ForegroundColor Cyan
    } else {
        Write-Host "ERROR: gcc not found. Install MSYS2 ucrt64 gcc:" -ForegroundColor Red
        Write-Host "  pacman -S mingw-w64-x86_64-gcc" -ForegroundColor Yellow
        exit 1
    }
}

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $ScriptDir

$sdk = if ($env:RACK_DIR) { $env:RACK_DIR } else { Join-Path $ScriptDir "vendor\Rack-SDK" }
if (-not (Test-Path (Join-Path $sdk "libRack.dll.a"))) {
    Write-Host "ERROR: Rack SDK not found at $sdk (set RACK_DIR, or see README)" -ForegroundColor Red
    exit 1
}

function Check($what) {
    if ($LASTEXITCODE -ne 0) {
        Write-Host "FAIL: $what (exit $LASTEXITCODE)" -ForegroundColor Red
        exit 1
    }
}

# --- Engine static lib (single firmware TU + Win32 HAL) ---
Write-Host "Building octopus\build\liboctopus.a" -ForegroundColor Green
powershell -ExecutionPolicy Bypass -File "octopus\build_win.ps1" -Lib
Check "engine lib"

# --- Per-instance engine DLLs ---
# Same library set as the engine's standalone build: winpthread goes in
# statically so the DLLs need nothing beyond system DLLs at runtime.
New-Item -ItemType Directory -Force -Path engines | Out-Null
$engineLibs = @(
    "-shared",
    "-Wl,--whole-archive", "octopus\build\liboctopus.a", "-Wl,--no-whole-archive",
    "-lwinmm", "-lws2_32",
    "-Wl,-Bstatic,--whole-archive,-lwinpthread,--no-whole-archive,-Bdynamic",
    "-lm", "-lkernel32", "-lavrt"
)
foreach ($slot in 1..4) {
    Write-Host "  LINK engines\engine$slot.dll" -ForegroundColor DarkGray
    gcc @engineLibs -o "engines\engine$slot.dll"
    Check "engine$slot.dll"
}

# --- Plugin DLL ---
# Flags mirror the SDK's compile.mk/plugin.mk ARCH_X64 + ARCH_WIN sections.
# -march=nehalem matters beyond tuning: it defines __SSE4_2__, which keeps
# Rack's simd headers on native intrinsics — the simde fallback collides
# with the intrinsic headers windows.h pulls in.
$cxxFlags = @(
    "-std=c++11",
    "-march=nehalem",
    "-O3", "-funsafe-math-optimizations", "-fno-omit-frame-pointer", "-g",
    "-Wall", "-Wextra", "-Wno-unused-parameter", "-Wsuggest-override",
    "-D_USE_MATH_DEFINES", "-municode",
    "-I", "octopus\include",
    "-I", (Join-Path $sdk "include"),
    "-I", (Join-Path $sdk "dep\include")
)
New-Item -ItemType Directory -Force -Path build | Out-Null
$objs = @()
foreach ($cpp in Get-ChildItem "src\*.cpp") {
    $obj = Join-Path "build" ($cpp.BaseName + ".o")
    Write-Host "  CXX $($cpp.Name)" -ForegroundColor DarkGray
    g++ @cxxFlags -c -o $obj $cpp.FullName
    Check $cpp.Name
    $objs += $obj
}
Write-Host "  LINK plugin.dll" -ForegroundColor DarkGray
$pluginLink = @("-shared", "-o", "plugin.dll", "-static-libstdc++", "-static-libgcc", "-L", $sdk, "-lRack")
g++ @objs @pluginLink
Check "plugin.dll"

# --- Stage an installable plugin folder ---
$manifest = Get-Content "plugin.json" -Raw | ConvertFrom-Json
$stage = "dist\Octopus"
New-Item -ItemType Directory -Force -Path (Join-Path $stage "engines") | Out-Null
Copy-Item "plugin.dll", "plugin.json" $stage -Force
Copy-Item "engines\*.dll" (Join-Path $stage "engines") -Force

# --- Package .vcvplugin (tar+zstd, the format the Linux build produces) ---
# Windows' built-in tar is bsdtar (no --no-xattrs) and PowerShell pipes
# mangle binaries, so package via a temp .tar with MSYS2's GNU tools;
# zstd is not in MSYS2's base, pacman brings it in.
$msysBin = "C:\msys64\usr\bin"
if (-not (Test-Path "$msysBin\zstd.exe")) {
    & "$msysBin\pacman.exe" -S --noconfirm zstd
    if ($LASTEXITCODE -ne 0) { Write-Host "FAIL: pacman install zstd" -ForegroundColor Red; exit 1 }
}
$pkg = "dist\Octopus-$($manifest.version)-win-x64.vcvplugin"
& "$msysBin\tar.exe" --no-xattrs -cf build\pkg.tar -C dist Octopus
if ($LASTEXITCODE -ne 0) { Write-Host "FAIL: tar packaging" -ForegroundColor Red; exit 1 }
& "$msysBin\zstd.exe" -19 -f -o $pkg build\pkg.tar
if ($LASTEXITCODE -ne 0) { Write-Host "FAIL: zstd packaging" -ForegroundColor Red; exit 1 }
Remove-Item build\pkg.tar -Force

Write-Host ""
Write-Host "Build successful: $pkg" -ForegroundColor Green
Write-Host "  Manual install: copy dist\Octopus to %LOCALAPPDATA%\Rack2\plugins-win-x64\" -ForegroundColor Cyan