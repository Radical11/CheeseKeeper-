# Builds firmware/host/build/fuzz/fuzz.exe (the firmware core under
# AddressSanitizer, driven by fuzz.cpp) and runs a fuzz campaign:
#
#   powershell -ExecutionPolicy Bypass -File firmware\host\fuzz.ps1 [-Steps N] [-Seeds '1,2,3'] [-BuildOnly]
#
# Each seed runs the protocol fuzzer (clean, then with random storage
# failures), the same with a screen and wallets created on the device, and the
# transaction-parser fuzzer. The app-side differential check
# of the parser runs in `flutter test test/tx_differential_test.dart` once
# fuzz.exe exists. Needs the same tools as build.ps1 (Visual Studio C++,
# ArduinoJson).
param([int]$Steps = 30000, [string]$Seeds = '1,2,3', [switch]$BuildOnly, [string]$Core = '')
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $Core) { $Core = (Resolve-Path (Join-Path $here '..\cheesekeeper')).Path }
$out = Join-Path $here 'build\fuzz'
New-Item -ItemType Directory -Force $out | Out-Null

# --- ArduinoJson: same places as build.ps1 ------------------------------------
$ajson = $env:ARDUINOJSON_DIR
if (-not $ajson) {
    $candidates = @()
    $acli = Get-Command arduino-cli -ErrorAction SilentlyContinue
    if ($acli) {
        $userDir = (& arduino-cli config get directories.user 2>$null) | Where-Object { $_ -and $_.Trim() } | Select-Object -First 1
        if ($userDir) { $candidates += (Join-Path $userDir.Trim() 'libraries\ArduinoJson\src') }
    }
    $candidates += (Join-Path $env:USERPROFILE 'Documents\Arduino\libraries\ArduinoJson\src')
    $candidates += (Join-Path $env:USERPROFILE 'OneDrive\Documents\Arduino\libraries\ArduinoJson\src')
    $candidates += (Join-Path $here 'build\include')
    foreach ($c in $candidates) { if (Test-Path (Join-Path $c 'ArduinoJson.h')) { $ajson = $c; break } }
}
if (-not $ajson) { throw 'ArduinoJson not found: run build.ps1 first (it downloads it)' }

# --- MSVC with AddressSanitizer -------------------------------------------------
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vs) { throw 'Visual Studio C++ tools not found' }
$vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
$exe = Join-Path $out 'fuzz.exe'
$cmd = "`"$vcvars`" >nul && cl /nologo /std:c++17 /EHsc /O1 /Zi /W3 /DNOMINMAX /fsanitize=address " +
       "/I`"$Core`" /I`"$here`" /I`"$ajson`" `"$here\fuzz.cpp`" `"$Core\ck_core.cpp`" `"$Core\ck_eth.cpp`" `"$Core\ck_hd.cpp`" `"$Core\ck_ui.cpp`" `"$Core\ck_tftui.cpp`" " +
       "/Fo`"$out\\`" /Fd`"$out\\`" /Fe`"$exe`" bcrypt.lib"
cmd /c $cmd
if ($LASTEXITCODE -ne 0) { throw "compile failed ($LASTEXITCODE)" }
$asan = Get-ChildItem (Join-Path $vs 'VC\Tools\MSVC') -Recurse -Filter 'clang_rt.asan_dynamic-x86_64.dll' |
        Where-Object { $_.FullName -match 'Hostx64\\x64' } | Select-Object -First 1
if ($asan) { Copy-Item $asan.FullName $out -Force }
Write-Host "Built $exe"
if ($BuildOnly) { exit 0 }

# The fuzzer reports on stderr: let PowerShell 5.1 pass it through.
$ErrorActionPreference = 'Continue'
$failed = $false
foreach ($s in ($Seeds -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
    foreach ($kind in @('proto', 'seed')) {
        foreach ($mode in @('', 'fail')) {
            # Wallet creation runs two full BIP-39/BIP-32 derivations per new
            # phrase under the sanitizer: a tenth of the steps.
            $n = if ($kind -eq 'seed') { [Math]::Max(1, [int]($Steps / 10)) } else { $Steps }
            $fuzzArgs = @($kind, "$s", "$n")
            if ($mode) { $fuzzArgs += $mode }
            & $exe $fuzzArgs 2>&1 | Select-Object -Last 3 | ForEach-Object { Write-Host "seed $s $kind $mode : $_" }
            if ($LASTEXITCODE -ne 0) { $failed = $true }
        }
    }
    & $exe rlp $s 100000 (Join-Path $out "corpus-$s.txt") 2>&1 | ForEach-Object { Write-Host "seed $s : $_" }
    if ($LASTEXITCODE -ne 0) { $failed = $true }
}
if ($failed) { throw 'fuzzing found a problem (see above)' }
Write-Host 'fuzzing: no invariant failures, no sanitizer errors'
