param(
    # Iteration profile: same output path and same bundling, but the release
    # profile's fat LTO and single codegen unit are switched off through cargo's
    # environment overrides. Cargo reads CARGO_PROFILE_<NAME>_<KEY>, so this
    # needs no extra profile in Cargo.toml and no --profile flag (the Tauri 2
    # CLI does not have one). Artifacts land in target\release as usual.
    [switch]$Fast,
    # Skip installer packaging; just the executable. For checking that code runs.
    [switch]$NoBundle
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root
$log = Join-Path $root "build.log"

function Say($m) { $t = "[{0:HH:mm:ss}] {1}" -f (Get-Date), $m; Write-Host $t; Add-Content -Path $log -Value $t }

Say ("=== Handy build start" + $(if ($Fast) { " (fast profile)" } else { "" }) + " ===")

# Locate cmake: the pinned portable copy first (CMake 4.x drops projects that
# declare cmake_minimum_required below 3.5), then whatever is on PATH.
$cmake = $null
$candidates = @(
    (Join-Path $root ".tools\cmake\cmake-3.31.6-windows-x86_64\bin\cmake.exe"),
    (Join-Path $root ".tools\pycmake\cmake\data\bin\cmake.exe")
)
foreach ($c in $candidates) {
    if (Test-Path $c) {
        $env:PATH = "$(Split-Path $c);$env:PATH"
        $cmake = Get-Item $c
        break
    }
}
if (-not $cmake) {
    $cmake = Get-Command cmake -ErrorAction SilentlyContinue
}

# Belt for any dependency still declaring a pre-3.5 policy floor.
$env:CMAKE_POLICY_VERSION_MINIMUM = "3.5"

if (-not $cmake) {
    Say "FATAL: no cmake found"
    exit 2
}
Say ("cmake: " + (& cmake --version | Select-Object -First 1))

# Frontend deps are already installed; make sure the VAD model is present.
$model = Join-Path $root "src-tauri\resources\models\silero-vad-v6.2-F32.gguf"
if (-not (Test-Path $model)) {
    Say "FATAL: missing $model"
    exit 3
}

if ($Fast) {
    # The release profile is lto = true, codegen-units = 1: the entire binary is
    # optimised as one unit. That is where ~8 minutes of every full rebuild goes.
    # Dropping it costs a few percent of throughput and saves the bulk of the
    # wall clock; the C++ inference libraries are prebuilt either way.
    #
    # Cargo keys its fingerprints on these values, so switching profile modes
    # rebuilds every dependency once. Same mode twice in a row is the cached path.
    $env:CARGO_PROFILE_RELEASE_LTO = "false"
    $env:CARGO_PROFILE_RELEASE_CODEGEN_UNITS = "16"
    $env:CARGO_PROFILE_RELEASE_INCREMENTAL = "true"
    $env:CARGO_PROFILE_RELEASE_OPT_LEVEL = "2"
    Say "CARGO_PROFILE_RELEASE_LTO=false CODEGEN_UNITS=16 INCREMENTAL=true"
} else {
    # Full release: fat LTO, one codegen unit. Recompiles everything, because the
    # fingerprints from a fast build do not match.
    Remove-Item Env:\CARGO_PROFILE_RELEASE_LTO -ErrorAction SilentlyContinue
    Remove-Item Env:\CARGO_PROFILE_RELEASE_CODEGEN_UNITS -ErrorAction SilentlyContinue
    Remove-Item Env:\CARGO_PROFILE_RELEASE_INCREMENTAL -ErrorAction SilentlyContinue
    Remove-Item Env:\CARGO_PROFILE_RELEASE_OPT_LEVEL -ErrorAction SilentlyContinue
}

Say "running: bun run tauri build"
# Local overrides: upstream signs with an Azure trusted-signing CLI we don't
# have, and updater artifacts need the maintainer's private key. Both are off
# for a local build via .tools\tauri.local.json, which is never committed.
$tauriArgs = @("build", "--config", "`"$(Join-Path $root '.tools\tauri.local.json')`"")
if (Test-Path (Join-Path $root ".tools\tauri.local.json")) {
    Say "config override: .tools\tauri.local.json"
} else {
    $tauriArgs = @("build")
}
if ($NoBundle) {
    # Tauri still patches the executable, it just skips NSIS/WiX.
    $tauriArgs += "--no-bundle"
    Say "packaging: skipped (--no-bundle)"
}
# Windows PowerShell 5.1 turns a native command's stderr into a terminating
# ErrorRecord once 2>&1 is in play and ErrorActionPreference is Stop. Let cmd
# do the merge so the pipeline only ever sees plain stdout lines.
$prevEap = $ErrorActionPreference
$ErrorActionPreference = "Continue"
$sw = [Diagnostics.Stopwatch]::StartNew()
& cmd /c "chcp 65001 >nul & bun run tauri $($tauriArgs -join ' ') 2>&1" | ForEach-Object {
    $line = $_.ToString()
    Write-Host $line
    Add-Content -Path $log -Value $line
}
$code = $LASTEXITCODE
$sw.Stop()
$ErrorActionPreference = $prevEap
Say ("tauri build exit code: " + $code + " in " + [math]::Round($sw.Elapsed.TotalMinutes, 1) + " min")

if ($code -eq 0) {
    Say "=== artifacts ==="
    Get-ChildItem (Join-Path $root "src-tauri\target\release") -Filter "*.exe" -ErrorAction SilentlyContinue |
        ForEach-Object { Say ($_.FullName + "  " + [math]::Round($_.Length/1MB,1) + " MB") }
    Get-ChildItem (Join-Path $root "src-tauri\target\release\bundle") -Recurse -Include *.exe,*.msi -ErrorAction SilentlyContinue |
        ForEach-Object { Say ($_.FullName + "  " + [math]::Round($_.Length/1MB,1) + " MB") }
}
Say "=== Handy build end ==="
exit $code
