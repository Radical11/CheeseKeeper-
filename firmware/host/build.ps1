# Builds firmware/host/build/ck_sim.exe (the CheeseKeeper device core running
# on Windows) with the Visual Studio C++ compiler.
#
#   powershell -ExecutionPolicy Bypass -File firmware\host\build.ps1
#
# Needs: Visual Studio 2019+ with "Desktop development with C++", and the
# ArduinoJson library (installed by `arduino-cli lib install ArduinoJson`;
# if it is missing the pinned single-header release is downloaded).
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$core = Resolve-Path (Join-Path $here '..\cheesekeeper')
$build = Join-Path $here 'build'
New-Item -ItemType Directory -Force $build | Out-Null

# --- locate ArduinoJson -----------------------------------------------------
$ajsonInclude = $env:ARDUINOJSON_DIR
if (-not $ajsonInclude) {
    $candidates = @()
    $acli = Get-Command arduino-cli -ErrorAction SilentlyContinue
    if ($acli) {
        $userDir = (& arduino-cli config get directories.user 2>$null) | Where-Object { $_ -and $_.Trim() } | Select-Object -First 1
        if ($userDir) { $candidates += (Join-Path $userDir.Trim() 'libraries\ArduinoJson\src') }
    }
    $candidates += (Join-Path $env:USERPROFILE 'Documents\Arduino\libraries\ArduinoJson\src')
    $candidates += (Join-Path $env:USERPROFILE 'OneDrive\Documents\Arduino\libraries\ArduinoJson\src')
    foreach ($c in $candidates) {
        if (Test-Path (Join-Path $c 'ArduinoJson.h')) { $ajsonInclude = $c; break }
    }
}
if (-not $ajsonInclude) {
    $ajsonInclude = Join-Path $build 'include'
    $header = Join-Path $ajsonInclude 'ArduinoJson.h'
    if (-not (Test-Path $header)) {
        New-Item -ItemType Directory -Force $ajsonInclude | Out-Null
        $url = 'https://github.com/bblanchon/ArduinoJson/releases/download/v7.4.2/ArduinoJson-v7.4.2.h'
        Write-Host "Downloading ArduinoJson single header from $url"
        Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $header
    }
}
Write-Host "ArduinoJson: $ajsonInclude"

# --- locate MSVC --------------------------------------------------------------
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
if (-not (Test-Path $vswhere)) { throw 'vswhere.exe not found - install Visual Studio with C++ tools' }
$vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vs) { throw 'Visual Studio C++ tools not found' }
$vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'

$out = Join-Path $build 'ck_sim.exe'
$cmd = "`"$vcvars`" >nul && cl /nologo /std:c++17 /EHsc /O2 /W3 /DNOMINMAX " +
       "/I`"$core`" /I`"$ajsonInclude`" `"$here\ck_sim.cpp`" `"$core\ck_core.cpp`" `"$core\ck_eth.cpp`" `"$core\ck_hd.cpp`" `"$core\ck_ui.cpp`" `"$core\ck_tftui.cpp`" " +
       "/Fo`"$build\\`" /Fe`"$out`" bcrypt.lib"
cmd /c $cmd
if ($LASTEXITCODE -ne 0) { throw "compile failed ($LASTEXITCODE)" }
Write-Host "Built $out"
