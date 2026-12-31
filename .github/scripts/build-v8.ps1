$ErrorActionPreference = 'Stop'

if (-not $env:TARGET_CPU) { throw 'TARGET_CPU must be set' }
if (-not $env:BUILD_NAME) { throw 'BUILD_NAME must be set' }
if (-not $env:V8_VERSION) { throw 'V8_VERSION must be set' }

$buildVariant = if ($env:BUILD_VARIANT) { $env:BUILD_VARIANT } else { 'default' }

$workspace = if ($env:GITHUB_WORKSPACE) { $env:GITHUB_WORKSPACE } else { (Get-Location).Path }
$runnerTemp = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { $env:TEMP }
$depotToolsDir = Join-Path $runnerTemp 'depot_tools'

$env:DEPOT_TOOLS_UPDATE = '0'
$env:DEPOT_TOOLS_WIN_TOOLCHAIN = '0'

if (-not (Test-Path (Join-Path $depotToolsDir '.git'))) {
    git clone --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git $depotToolsDir
    if ($LASTEXITCODE -ne 0) { throw 'Failed to clone depot_tools' }
}
$env:PATH = "$depotToolsDir;$env:PATH"

Set-Location $workspace

# The v8 submodule is already checked out at the pinned commit, so use an
# unmanaged gclient solution: gclient syncs DEPS into the existing checkout
# without trying to update v8 itself.
$gclientContent = @"
solutions = [
  {
    "name": "v8",
    "url": "https://github.com/v8/v8.git",
    "deps_file": "DEPS",
    "managed": False,
    "custom_deps": {
      "v8/test/benchmarks/data": None,
      "v8/test/mozilla/data": None,
      "v8/test/test262/data": None,
    },
    "custom_vars": {},
  },
]
target_cpu = ["$($env:TARGET_CPU)"]
"@
Set-Content -Path (Join-Path $workspace '.gclient') -Value $gclientContent -Encoding ascii

& "$depotToolsDir\gclient.bat" sync --no-history --shallow
if ($LASTEXITCODE -ne 0) { throw 'gclient sync failed' }

# Apply the v8dasm patch (idempotently) and copy the tool source into the V8
# tree so the GN target added by the patch can build it.
$patchFile = Join-Path $workspace "patches\v8dasm.patch"
if (-not (Test-Path $patchFile)) {
    throw "v8dasm patch not found at $patchFile"
}
& git -C v8 apply --ignore-whitespace --reverse --check $patchFile 2>$null
if ($LASTEXITCODE -ne 0) {
    & git -C v8 apply --ignore-whitespace $patchFile
    if ($LASTEXITCODE -ne 0) { throw 'failed to apply v8dasm patch' }
}
$v8dasmTarget = Join-Path $workspace 'v8\v8dasm'
Remove-Item -Recurse -Force $v8dasmTarget -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $v8dasmTarget | Out-Null
Copy-Item (Join-Path $workspace 'v8dasm\*') $v8dasmTarget -Recurse -Force

Set-Location (Join-Path $workspace 'v8')

$gn = 'buildtools\win\gn.exe'
$ninja = 'third_party\ninja\ninja.exe'

if (-not (Test-Path $gn)) { throw "gn not found at $gn" }
if (-not (Test-Path $ninja)) { throw "ninja not found at $ninja" }

New-Item -ItemType Directory -Force -Path 'out\release' | Out-Null
$gnArgsContent = @"
is_debug = false
is_component_build = false
is_clang = true
symbol_level = 0
target_cpu = "$($env:TARGET_CPU)"
v8_target_cpu = "$($env:TARGET_CPU)"
v8_use_external_startup_data = true
v8_enable_disassembler = true
v8_enable_object_print = true
v8_enable_google_benchmark = false
use_remoteexec = false
cc_wrapper = "sccache"
"@
if ($buildVariant -eq 'electron') {
    # Match Electron's V8 build configuration (see Electron's build/args/all.gn
    # and build/args/release.gn) so the binary can consume Electron snapshots.
    $gnArgsContent += @"

is_official_build = true
chrome_pgo_phase = 0
is_cfi = false
enable_cet_shadow_stack = false
use_thin_lto = false
compute_build_timestamp = "//v8dasm/compute_build_timestamp.py"
v8_embedder_string = "-electron.0"
v8_promise_internal_field_count = 1
v8_enable_snapshot_native_code_counters = false
v8_enable_javascript_promise_hooks = true
v8_builtins_profiling_log_file = ""
v8_expose_public_symbols = true
v8_enable_private_mapping_fork_optimization = true
"@
}
Set-Content -Path 'out\release\args.gn' -Value $gnArgsContent -Encoding ascii

& $gn gen out\release
if ($LASTEXITCODE -ne 0) { throw 'gn gen failed' }

& $ninja -C out\release d8 v8dasm
if ($LASTEXITCODE -ne 0) { throw 'ninja build failed' }

# Smoke-test native builds only; cross-compiled binaries cannot run here.
$hostCpu = if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq [System.Runtime.InteropServices.Architecture]::Arm64) { 'arm64' } else { 'x64' }
if ($hostCpu -eq $env:TARGET_CPU) {
    & .\out\release\d8.exe --version | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'd8 --version failed' }
    & .\out\release\v8dasm.exe --help | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'v8dasm --help failed' }
}

$pkgName = "v8-$($env:V8_VERSION)-$($env:BUILD_NAME)"
$distDir = Join-Path $workspace 'dist'
$stageDir = Join-Path $distDir $pkgName

Remove-Item -Recurse -Force $stageDir -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $stageDir | Out-Null

foreach ($file in @('d8.exe', 'v8dasm.exe', 'icudtl.dat', 'snapshot_blob.bin')) {
    $src = Join-Path 'out\release' $file
    if (-not (Test-Path $src)) {
        throw "Expected build output $src is missing"
    }
    Copy-Item $src (Join-Path $stageDir $file)
}
Copy-Item 'out\release\args.gn' (Join-Path $stageDir 'args.gn')
if (Test-Path 'out\release\v8_build_config.json') {
    Copy-Item 'out\release\v8_build_config.json' (Join-Path $stageDir 'v8_build_config.json')
}
Set-Content -Path (Join-Path $stageDir 'VERSION') -Value $env:V8_VERSION -Encoding ascii

$zipPath = Join-Path $distDir "$pkgName.zip"
Compress-Archive -Path (Join-Path $stageDir '*') -DestinationPath $zipPath -Force
Get-Item $zipPath | Format-List Name, Length
