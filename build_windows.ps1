#Requires -Version 5.1

[CmdletBinding()]
param(
    [string]$Version = "",
    [ValidateSet(0, 1, 2, 3, 4, 5)]
    [int]$Mode = 0,
    [switch]$NonInteractive,
    [switch]$Clean,
    # 清理构建目录时保住 Rust 编译缓存（cargokit 的 cargo target），省掉一次全量 cargo 重编
    [switch]$KeepRustCache,
    # 只跑产物文件校验，不编译：-CheckKeyFiles <应用目录>
    [string]$CheckKeyFiles = "",
    # 性能排查构建：带 --dart-define=PERF_PROBE=true。压测脚本靠它自动进播放页、
    # 写探针日志；不带这个开关打出来的包，压测会静默地不跑（2026-11-30 踩过）。
    [switch]$PerfProbe
)

try { chcp 65001 | Out-Null } catch {}
try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
try { [Console]::InputEncoding = [System.Text.Encoding]::UTF8 } catch {}
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

$ErrorActionPreference = "Stop"

$finalOutputDir = Join-Path $PSScriptRoot "output"
$script:stagingContainer = $null
$vcRuntimeFiles = @("msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll")

try {
    $psv = $PSVersionTable.PSVersion
    $enc = [Console]::OutputEncoding.WebName
    Write-Host ("Env: PowerShell {0}, ConsoleEncoding {1}" -f $psv, $enc) -ForegroundColor Gray
} catch {}

function Get-AppSettingsVersion() {
    $pubspec = Join-Path $PSScriptRoot "pubspec.yaml"
    if (Test-Path $pubspec) {
        $content = Get-Content -Path $pubspec -Raw -ErrorAction SilentlyContinue
        if ($content) {
            $m = [regex]::Match($content, '(?m)^\s*version\s*:\s*([^\r\n]+)\s*$')
            if ($m.Success) { return $m.Groups[1].Value.Trim() }
        }
    }
    return ""
}

function ConvertTo-NormalizedVersion([string]$version) {
    $cleanVersion = $version.Trim()
    $cleanVersion = $cleanVersion -replace '^[vV]', ''

    $parts = $cleanVersion -split '\.'
    if ($parts.Count -lt 1 -or $parts.Count -gt 3) {
        throw "Invalid version format: '$version'. Expected X.Y.Z format (e.g., 1.2.3)"
    }

    foreach ($part in $parts) {
        if ($part -notmatch '^\d+$') {
            throw "Version contains non-numeric characters: '$version'. Each segment must be a pure number (e.g., 1.2.3)"
        }
    }

    while ($parts.Count -lt 3) { $parts += "0" }
    $normalized = ($parts -join '.')

    if ($normalized -ne $version) {
        Write-Host "Version auto-normalized: '$version' -> '$normalized'" -ForegroundColor Yellow
    }
    return $normalized
}

function Test-Version([string]$version) {
    $normalized = ConvertTo-NormalizedVersion $version
    $parts = $normalized -split '\.'
    if ([int]$parts[0] -gt 999 -or [int]$parts[1] -gt 999 -or [int]$parts[2] -gt 999) {
        throw "Version segments cannot exceed 999: '$version'"
    }
    Write-Host "Version validation passed: $normalized" -ForegroundColor Green
    return $normalized
}

function Read-Input([string]$prompt) {
    if ($NonInteractive) { return "" }
    $v = Read-Host $prompt
    if ($null -eq $v) { return "" }
    return $v
}

function Wait-ForExitPrompt() {
    if (-not $NonInteractive) {
        Read-Host "Press Enter to exit..." | Out-Null
    }
}

function Invoke-Step([string]$name, [scriptblock]$action) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Write-Host ("`n>>> {0}" -f $name) -ForegroundColor Cyan
    & $action
    $sw.Stop()
    Write-Host ("<<< {0} done in {1:n1}s" -f $name, $sw.Elapsed.TotalSeconds) -ForegroundColor Gray
}

function Invoke-RoboCopy([string]$src, [string]$dest) {
    if (-not (Test-Path $src)) { throw "Source not found: $src" }
    if (-not (Test-Path $dest)) { New-Item -ItemType Directory -Force -Path $dest | Out-Null }
    robocopy $src $dest /E /COPY:DAT /DCOPY:DAT /XJ /NFL /NDL /NJH /NJS /NP /R:2 /W:1 | Out-Null
    if ($LASTEXITCODE -gt 7) {
        throw "robocopy failed (code=$LASTEXITCODE) src=$src dest=$dest"
    }
}

function Write-Utf8NoBom([string]$path, [string]$content) {
    [System.IO.File]::WriteAllText($path, $content, [System.Text.UTF8Encoding]::new($false))
}

# 不依赖 Get-FileHash：长时间构建后 PowerShell 5.1 偶发找不到该命令。
function Get-Sha256Hex([string]$path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $stream = [System.IO.File]::OpenRead($path)
        try {
            $bytes = $sha.ComputeHash($stream)
        }
        finally {
            $stream.Dispose()
        }
    }
    finally {
        $sha.Dispose()
    }
    return ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
}

function Get-InnoSetupCompilerPath() {
    foreach ($candidate in @(
        "D:\App\Inno Setup 7\ISCC.exe",
        "C:\Program Files\Inno Setup 7\ISCC.exe",
        "C:\Program Files (x86)\Inno Setup 7\ISCC.exe",
        "C:\Program Files\Inno Setup 6\ISCC.exe",
        "C:\Program Files (x86)\Inno Setup 6\ISCC.exe"
    )) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    $command = Get-Command "ISCC.exe" -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    return $null
}

function Get-BandizipCliPath() {
    foreach ($candidate in @(
        "D:\App\Bandizip\bz.exe",
        "C:\Program Files\Bandizip\bz.exe",
        "C:\Program Files (x86)\Bandizip\bz.exe"
    )) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    $command = Get-Command "bz.exe" -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    return $null
}

function Set-CompileParallelism() {
    $logical = [Environment]::ProcessorCount
    if ($logical -lt 1) { $logical = 4 }
    # Cap parallel jobs so 16GB machines do not thrash.
    $jobCount = [Math]::Max(2, [Math]::Min(6, $logical - 4))
    $env:CARGO_BUILD_JOBS = "$jobCount"
    $env:CMAKE_BUILD_PARALLEL_LEVEL = "$jobCount"
    Write-Host ("Compile parallelism: jobs={0} (logical={1})" -f $jobCount, $logical) -ForegroundColor Gray
}

function Get-FlutterIconTools {
    $flutterCommand = Get-Command "flutter" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $flutterCommand -or [string]::IsNullOrWhiteSpace($flutterCommand.Source)) { return $null }
    $flutterRoot = Split-Path (Split-Path $flutterCommand.Source -Parent) -Parent
    $engineDir = Join-Path $flutterRoot "bin\cache\artifacts\engine\windows-x64"
    $tools = @{
        Dart        = Join-Path $flutterRoot "bin\cache\dart-sdk\bin\dart.exe"
        ConstFinder = Join-Path $engineDir "const_finder.dart.snapshot"
        FontSubset  = Join-Path $engineDir "font-subset.exe"
    }
    foreach ($path in $tools.Values) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    }
    return $tools
}

function Get-UsedIconCodePoints($tools) {
    $buildRoot = Join-Path $PSScriptRoot ".dart_tool\flutter_build"
    if (-not (Test-Path -LiteralPath $buildRoot -PathType Container)) { return $null }
    $appDill = Get-ChildItem -LiteralPath $buildRoot -Recurse -File -Filter "app.dill" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if (-not $appDill) { return $null }
    $dart = $tools.Dart
    $constFinder = $tools.ConstFinder
    # 码点提取/解析失败只跳过裁剪并保留全量字体，不能中断打包
    try {
        $json = & $dart $constFinder `
            --kernel-file $appDill.FullName `
            --class-library-uri "package:flutter/src/widgets/icon_data.dart" `
            --class-name "IconData" `
            --annotation-class-name "_StaticIconProvider" `
            --annotation-class-library-uri "package:flutter/src/widgets/icon_data.dart" 2>$null
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($json)) { return $null }
        $parsed = $json | ConvertFrom-Json
        # 有动态 IconData 时无法静态枚举，保持全量字体
        if (@($parsed.nonConstantLocations).Count -gt 0) { return $null }
        $result = @{}
        foreach ($icon in @($parsed.constantInstances)) {
            $family = [string]$icon.fontFamily
            if ([string]::IsNullOrWhiteSpace($family)) { continue }
            $package = [string]$icon.fontPackage
            $key = if ([string]::IsNullOrWhiteSpace($package)) { $family } else { "packages/$package/$family" }
            if (-not $result.ContainsKey($key)) { $result[$key] = @() }
            $result[$key] += [int]$icon.codePoint
        }
        return $result
    }
    catch {
        Write-Warning ("Icon code point extraction failed ({0}); skipping icon font subsetting." -f $_.Exception.Message)
        return $null
    }
}

function Invoke-FontSubset($fontPath, $codePoints, $fontSubset) {
    if (-not (Test-Path -LiteralPath $fontPath -PathType Leaf)) { return }
    $unique = @($codePoints | Sort-Object -Unique)
    if ($unique.Count -eq 0) { return }
    $before = (Get-Item -LiteralPath $fontPath).Length
    $tempPath = "$fontPath.subset"
    if (Test-Path -LiteralPath $tempPath) { Remove-Item -LiteralPath $tempPath -Force }
    $payloadText = (($unique -join " ") -replace "[^0-9 ]", "").Trim()
    if ([string]::IsNullOrWhiteSpace($payloadText)) { return }
    $codeFile = "$tempPath.codes"
    [System.IO.File]::WriteAllText($codeFile, $payloadText, [System.Text.UTF8Encoding]::new($false))
    $cmdLine = 'type "{0}" | "{1}" "{2}" "{3}"' -f $codeFile, $fontSubset, $tempPath, $fontPath
    & $env:ComSpec /c $cmdLine | Out-Null
    $exitCode = $LASTEXITCODE
    Remove-Item -LiteralPath $codeFile -Force -ErrorAction SilentlyContinue
    if ($exitCode -ne 0 -or -not (Test-Path -LiteralPath $tempPath -PathType Leaf)) {
        if (Test-Path -LiteralPath $tempPath) { Remove-Item -LiteralPath $tempPath -Force }
        Write-Warning ("Font subsetting failed ({0}), keeping original: {1}" -f $exitCode, $fontPath)
        return
    }
    $after = (Get-Item -LiteralPath $tempPath).Length
    if ($after -le 0 -or $after -ge $before) {
        Remove-Item -LiteralPath $tempPath -Force
        return
    }
    Move-Item -LiteralPath $tempPath -Destination $fontPath -Force
    Write-Host ("Subset {0}: {1:N1} MB -> {2:N0} KB" -f (Split-Path -Leaf $fontPath), ($before / 1MB), ($after / 1KB)) -ForegroundColor Gray
}

function Optimize-FlutterIconFonts([string]$appDir) {
    $assetsDir = Join-Path $appDir "data\flutter_assets"
    $manifestPath = Join-Path $assetsDir "FontManifest.json"
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return }

    $removedBytes = [int64]0
    $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $kept = @()
    foreach ($entry in @($manifest)) {
        if ($entry.family -match "MaterialSymbols(Rounded|Sharp)$") {
            foreach ($font in @($entry.fonts)) {
                $rel = [string]$font.asset
                if ([string]::IsNullOrWhiteSpace($rel)) { continue }
                $filePath = Join-Path $assetsDir ($rel -replace "/", "\")
                if (Test-Path -LiteralPath $filePath -PathType Leaf) {
                    $size = (Get-Item -LiteralPath $filePath).Length
                    try {
                        Remove-Item -LiteralPath $filePath -Force
                        $removedBytes += $size
                    } catch {
                        # 删除失败（文件被占用、被安全策略拦截等）只跳过瘦身，
                        # 不影响打包产物的正确性。
                        Write-Verbose "跳过字体瘦身：$($_.Exception.Message)"
                    }
                }
            }
            continue
        }
        $kept += $entry
    }
    if ($kept.Count -eq 0) { return }
    $parts = @()
    foreach ($entry in $kept) {
        $fontParts = @()
        foreach ($font in @($entry.fonts)) {
            $asset = ([string]$font.asset).Replace("\", "\\").Replace('"', '\"')
            $fontParts += ('{{"asset":"{0}"}}' -f $asset)
        }
        $family = ([string]$entry.family).Replace("\", "\\").Replace('"', '\"')
        $parts += ('{{"family":"{0}","fonts":[{1}]}}' -f $family, ($fontParts -join ","))
    }
    Write-Utf8NoBom $manifestPath ("[{0}]" -f ($parts -join ","))
    if ($removedBytes -gt 0) {
        Write-Host ("Removed unused icon fonts: {0:N1} MB" -f ($removedBytes / 1MB)) -ForegroundColor Gray
    }

    $tools = Get-FlutterIconTools
    if (-not $tools) {
        Write-Warning "Flutter icon tools not found; skipping icon font subsetting."
        return
    }
    $codePoints = Get-UsedIconCodePoints $tools
    if (-not $codePoints) {
        Write-Warning "Icon code points unavailable; skipping icon font subsetting."
        return
    }
    $outlinedKey = "packages/material_symbols_icons/MaterialSymbolsOutlined"
    if ($codePoints.ContainsKey($outlinedKey)) {
        Invoke-FontSubset (Join-Path $assetsDir "packages\material_symbols_icons\lib\fonts\MaterialSymbolsOutlined.ttf") $codePoints[$outlinedKey] $tools.FontSubset
    }
    if ($codePoints.ContainsKey("MaterialIcons")) {
        Invoke-FontSubset (Join-Path $assetsDir "fonts\MaterialIcons-Regular.otf") $codePoints["MaterialIcons"] $tools.FontSubset
    }
}

function Assert-PathWithin([string]$path, [string]$parent) {
    $fullPath = [System.IO.Path]::GetFullPath($path).TrimEnd('\')
    $fullParent = [System.IO.Path]::GetFullPath($parent).TrimEnd('\') + '\'
    if (-not ($fullPath + '\').StartsWith($fullParent, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Path is outside the expected directory: $fullPath"
    }
}

function Update-PubspecVersion([string]$version) {
    $pubspecPath = Join-Path $PSScriptRoot "pubspec.yaml"
    if (-not (Test-Path $pubspecPath)) { throw "pubspec.yaml not found." }

    $content = Get-Content -Path $pubspecPath -Raw -Encoding UTF8
    $pattern = [regex]::new('(?m)^version\s*:\s*[^\r\n]+$')
    if (-not $pattern.IsMatch($content)) {
        throw "Version field not found in pubspec.yaml."
    }
    $content = $pattern.Replace($content, "version: $version", 1)
    [System.IO.File]::WriteAllText($pubspecPath, $content, [System.Text.UTF8Encoding]::new($false))
    Write-Host "Synced pubspec.yaml: version=$version" -ForegroundColor Gray
}

function Update-RunnerRcVersion([string]$version) {
    $runnerRcPath = Join-Path $PSScriptRoot "windows\runner\Runner.rc"
    if (-not (Test-Path $runnerRcPath)) {
        Write-Warning "Runner.rc not found at $runnerRcPath, skipping version sync."
        return
    }

    $parts = $version -split '\.'
    $major = $parts[0]
    $minor = $parts[1]
    $patch = $parts[2]
    $build = "0"

    $content = Get-Content -Path $runnerRcPath -Raw -Encoding UTF8
    $content = $content -replace '(?m)^#define\s+VERSION_AS_NUMBER\s+[\d,]+\r?$', "#define VERSION_AS_NUMBER $major,$minor,$patch,$build"
    $content = $content -replace '(?m)^#define\s+PRODUCT_VERSION\s+"[^"]*"', "#define PRODUCT_VERSION `"$major.$minor.$patch`""
    $content = $content -replace '(?m)^#define\s+FILE_VERSION_STR\s+"[^"]*"', "#define FILE_VERSION_STR `"$major.$minor.$patch.$build`""

    [System.IO.File]::WriteAllText($runnerRcPath, $content, [System.Text.UTF8Encoding]::new($false))
    Write-Host "Synced Runner.rc: ProductVersion=$major.$minor.$patch, FileVersion=$major.$minor.$patch.$build" -ForegroundColor Gray
}

function New-StagingContainer() {
    if (-not (Test-Path -LiteralPath $finalOutputDir)) {
        New-Item -ItemType Directory -Force -Path $finalOutputDir | Out-Null
    }
    $script:stagingContainer = Join-Path $finalOutputDir (".staging-{0}" -f [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $script:stagingContainer | Out-Null
    return $script:stagingContainer
}

function Remove-StagingContainer() {
    if ($script:stagingContainer -and (Test-Path -LiteralPath $script:stagingContainer)) {
        Assert-PathWithin $script:stagingContainer $finalOutputDir
        try {
            Remove-Item -LiteralPath $script:stagingContainer -Recurse -Force -ErrorAction SilentlyContinue
        } catch {
            # 清理被安全策略拦住时留下暂存目录也不影响产物。
            Write-Verbose "暂存目录清理跳过：$($_.Exception.Message)"
        }
        $script:stagingContainer = $null
    }
}

function Update-BuildVersionFiles([string]$version) {
    Update-PubspecVersion $version
    Update-RunnerRcVersion $version
}

function Invoke-Build([string]$version, [bool]$isPortable) {
    if (-not (Get-Command "flutter" -ErrorAction SilentlyContinue)) {
        throw "flutter command not found in PATH."
    }

    Invoke-Step "pub get" {
        $needPubGet = $true
        $packageConfig = Join-Path $PSScriptRoot ".dart_tool\package_config.json"
        if ((Test-Path (Join-Path $PSScriptRoot "pubspec.lock")) -and (Test-Path $packageConfig)) {
            $yamlTime = (Get-Item (Join-Path $PSScriptRoot "pubspec.yaml")).LastWriteTime
            $lockTime = (Get-Item (Join-Path $PSScriptRoot "pubspec.lock")).LastWriteTime
            if ($yamlTime -le $lockTime) { $needPubGet = $false }
        }
        if ($needPubGet) {
            Push-Location $PSScriptRoot
            try {
                flutter pub get --offline
                if ($LASTEXITCODE -ne 0) {
                    Write-Warning "Offline dependency resolution failed; retrying online."
                    flutter pub get
                    if ($LASTEXITCODE -ne 0) { throw "Failed to resolve Flutter dependencies." }
                }
            }
            finally { Pop-Location }
        }
        else {
            Write-Host "Dependencies up to date; skipping pub get." -ForegroundColor Gray
        }
    }

    $appIconSource = Join-Path $PSScriptRoot "app_icon.ico"
    $appIconResourceDest = Join-Path $PSScriptRoot "windows\runner\resources\app_icon.ico"
    if (Test-Path $appIconSource) {
        Write-Host "Updating application icon..." -ForegroundColor Cyan
        Copy-Item -Path $appIconSource -Destination $appIconResourceDest -Force
    }
    else {
        Write-Warning "app_icon.ico not found in project root."
    }

    Invoke-Step "sync version files" {
        Update-BuildVersionFiles $version
    }

    Set-CompileParallelism

    Invoke-Step "flutter build windows" {
        $buildRoot = Join-Path $PSScriptRoot "build\windows"
        $stampFile = Join-Path $buildRoot ".build_stamp"
        $stamp = "{0}|portable={1}|perf={2}" -f $version, $isPortable.ToString().ToLowerInvariant(), $PerfProbe.IsPresent.ToString().ToLowerInvariant()
        $stampPrevious = if (Test-Path $stampFile) {
            (Get-Content -LiteralPath $stampFile -TotalCount 1 -ErrorAction SilentlyContinue)
        } else { $null }
        # 增量构建不会因为 dart-define 变化重链 app.so，模式不一致时必须整目录重建。
        if ($Clean -or ($stampPrevious -ne $null -and $stampPrevious -ne $stamp)) {
            if (-not $Clean) {
                Write-Host "Build mode changed ($stampPrevious -> $stamp); wiping Windows build cache." -ForegroundColor Yellow
            }
            else {
                Write-Host "Clean build requested; removing previous Windows build cache." -ForegroundColor Yellow
            }
            $pluginSymlinkDir = Join-Path $PSScriptRoot "windows\flutter\ephemeral\.plugin_symlinks"
            if (Test-Path $pluginSymlinkDir) {
                Assert-PathWithin $pluginSymlinkDir $PSScriptRoot
                Remove-Item -LiteralPath $pluginSymlinkDir -Recurse -Force -ErrorAction SilentlyContinue
            }
            $rustCacheDir = Join-Path $buildRoot "x64\plugins\rust_lib_pure_music\cargokit_build"
            $rustCacheKeep = Join-Path $PSScriptRoot "build\.cargokit_cache"
            if ($KeepRustCache.IsPresent -and (Test-Path $rustCacheDir)) {
                if (Test-Path $rustCacheKeep) {
                    Remove-Item -LiteralPath $rustCacheKeep -Recurse -Force -ErrorAction SilentlyContinue
                }
                try {
                    Move-Item -LiteralPath $rustCacheDir -Destination $rustCacheKeep -Force -ErrorAction Stop
                    Write-Host "Kept Rust build cache for reuse." -ForegroundColor Yellow
                }
                catch {
                    Write-Warning "Could not keep Rust build cache: $($_.Exception.Message)"
                }
            }
            if (Test-Path $buildRoot) {
                Assert-PathWithin $buildRoot $PSScriptRoot
                Remove-Item -LiteralPath $buildRoot -Recurse -Force -ErrorAction SilentlyContinue
            }
            if ($KeepRustCache.IsPresent -and (Test-Path $rustCacheKeep)) {
                $rustCacheParent = Split-Path -Parent $rustCacheDir
                New-Item -ItemType Directory -Force -Path $rustCacheParent | Out-Null
                try {
                    Move-Item -LiteralPath $rustCacheKeep -Destination $rustCacheDir -Force -ErrorAction Stop
                    Write-Host "Restored Rust build cache." -ForegroundColor Yellow
                }
                catch {
                    Write-Warning "Could not restore Rust build cache: $($_.Exception.Message)"
                }
            }
        }
        else {
            Write-Host "Incremental build (pass -Clean to wipe build\windows)." -ForegroundColor Gray
        }

        $flutterArgs = @(
            "build",
            "windows",
            "--release",
            "--no-pub",
            "--tree-shake-icons",
            "--dart-define=APP_VERSION=$version",
            "--dart-define=PORTABLE_BUILD=$($isPortable.ToString().ToLowerInvariant())"
        )
        if ($PerfProbe) {
            $flutterArgs += "--dart-define=PERF_PROBE=true"
        }
        Push-Location $PSScriptRoot
        try {
            flutter @flutterArgs
            if ($LASTEXITCODE -ne 0) { throw "Flutter Windows build failed with exit code $LASTEXITCODE." }
        }
        finally { Pop-Location }
        New-Item -ItemType Directory -Force -Path $buildRoot | Out-Null
        Set-Content -LiteralPath $stampFile -Value $stamp -Encoding ascii
    }
}

function Get-VcRuntimeDirectory {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path -LiteralPath $vswhere -PathType Leaf)) {
        throw "Cannot locate vswhere.exe to find the Visual C++ redistributable files."
    }
    $vsRoot = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $vsRoot) { throw "Visual Studio C++ tools not found." }
    $versionFile = Join-Path $vsRoot "VC\Auxiliary\Build\Microsoft.VCRedistVersion.default.txt"
    $redistVersion = (Get-Content -LiteralPath $versionFile -Raw).Trim()
    $redist = Join-Path $vsRoot "VC\Redist\MSVC\$redistVersion\x64"
    $crt = Get-ChildItem -LiteralPath $redist -Directory -Filter "Microsoft.VC*.CRT" | Select-Object -First 1
    if (-not $crt) { throw "Visual C++ x64 CRT directory not found: $redist" }
    return $crt.FullName
}

function New-AppPackage([string]$artifactRoot, [string]$version) {
    $buildDir = Join-Path $PSScriptRoot "build\windows\x64\runner\Release"
    if (-not (Test-Path -LiteralPath (Join-Path $buildDir "pure_music.exe") -PathType Leaf)) {
        throw "Build output is incomplete: $buildDir"
    }

    $finalAppDir = $artifactRoot
    $finalDllDir = Join-Path $finalAppDir "dll"
    New-Item -ItemType Directory -Force -Path $finalDllDir | Out-Null

    Invoke-Step "copy build artifacts" {
        Invoke-RoboCopy $buildDir $finalAppDir
    }

    # 之前从 Release 目录直接运行过便携模式，运行时把用户数据写进了
    # build 输出的 data\ 和 logs\；这些不是编译产物，混进安装包会带出
    # 本机听歌记录和设置。首跑会自己重建，这里从临时副本里删掉。
    Invoke-Step "strip runtime data from staging" {
        foreach ($relative in @(
            "logs",
            "build",
            "data\audio_echo_logs",
            "data\cache",
            "data\db",
            "data\settings",
            "data\library.sqlite",
            "data\library.sqlite-shm",
            "data\library.sqlite-wal",
            "data\index.json"
        )) {
            $target = Join-Path $finalAppDir $relative
            if (Test-Path -LiteralPath $target) {
                Assert-PathWithin $target $finalAppDir
                Remove-Item -LiteralPath $target -Recurse -Force
            }
        }
    }

    Write-Host "Normalizing plugin DLL locations..." -ForegroundColor Cyan
    Get-ChildItem -Path $finalAppDir -Recurse -File -Filter "*_plugin.dll" -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.Directory.FullName -eq (Get-Item $finalAppDir).FullName) { return }
        Move-Item -Path $_.FullName -Destination (Join-Path $finalAppDir $_.Name) -Force
    }
    foreach ($pattern in @("msvcp*.dll", "vcruntime*.dll")) {
        Get-ChildItem -Path $finalAppDir -Recurse -File -Filter $pattern -ErrorAction SilentlyContinue | ForEach-Object {
            if ($_.Directory.FullName -eq (Get-Item $finalAppDir).FullName) { return }
            Move-Item -Path $_.FullName -Destination (Join-Path $finalAppDir $_.Name) -Force
        }
    }

    Write-Host "Organizing DLLs into: $finalDllDir" -ForegroundColor Cyan
    function Test-DllInRoot([string]$name) {
        if ($name -eq "flutter_windows.dll") { return $true }
        if ($name -like "*_plugin.dll") { return $true }
        if ($name -like "msvcp*.dll") { return $true }
        if ($name -like "vcruntime*.dll") { return $true }
        return $false
    }
    Get-ChildItem -Path $finalAppDir -File -Filter "*.dll" | ForEach-Object {
        if (Test-DllInRoot $_.Name) { return }
        Move-Item -Path $_.FullName -Destination (Join-Path $finalDllDir $_.Name) -Force
    }

    Get-ChildItem -Path $finalAppDir -Recurse -File -Include "*.pdb","*.ilk","*.exp","*.lib","native_assets.json" -ErrorAction SilentlyContinue | ForEach-Object {
        Remove-Item -Path $_.FullName -Force -ErrorAction SilentlyContinue
    }

    Invoke-Step "copy BASS DLLs" {
        $bassSrcDir = Join-Path $PSScriptRoot "BASS"
        $bassDestDir = Join-Path $finalDllDir "BASS"
        if (-not (Test-Path $bassSrcDir)) {
            throw "BASS directory not found in project root: $bassSrcDir"
        }
        New-Item -ItemType Directory -Force -Path $bassDestDir | Out-Null
        foreach ($dll in @("bass.dll", "basswasapi.dll", "bass_fx.dll", "bassmix.dll")) {
            $src = Join-Path $bassSrcDir $dll
            if (-not (Test-Path $src)) { throw "$dll not found in source BASS folder: $bassSrcDir" }
            Copy-Item -Path $src -Destination (Join-Path $bassDestDir $dll) -Force
        }
        Invoke-RoboCopy $bassSrcDir $bassDestDir
        foreach ($dll in @("bass.dll", "basswasapi.dll", "bass_fx.dll", "bassmix.dll")) {
            if (-not (Test-Path "$bassDestDir\$dll")) { throw "Missing BASS DLL: $dll" }
        }
    }

    Invoke-Step "copy desktop_lyric" {
        $desktopLyricSrc = Join-Path $PSScriptRoot "desktop_lyric"
        $desktopLyricDest = Join-Path $finalAppDir "desktop_lyric"
        if (-not (Test-Path $desktopLyricSrc)) {
            throw "desktop_lyric directory not found in project root: $desktopLyricSrc"
        }
        Invoke-RoboCopy $desktopLyricSrc $desktopLyricDest
    }

    Invoke-Step "copy Visual C++ runtime" {
        $runtimeDir = Get-VcRuntimeDirectory
        foreach ($name in $vcRuntimeFiles) {
            $source = Join-Path $runtimeDir $name
            Copy-Item -LiteralPath $source -Destination $finalAppDir -Force
            Copy-Item -LiteralPath $source -Destination (Join-Path $finalAppDir "desktop_lyric") -Force
        }
    }

    Invoke-Step "strip unused icon fonts" {
        Optimize-FlutterIconFonts $finalAppDir
    }

    return $finalAppDir
}

function Test-KeyFiles([string]$appDir) {
    $required = @(
        "pure_music.exe",
        "flutter_windows.dll",
        "data\app.so",
        "dll\rust_lib_pure_music.dll",
        "dll\BASS\bass.dll",
        "dll\BASS\basswasapi.dll",
        "dll\BASS\bass_fx.dll",
        "dll\BASS\bassmix.dll",
        "desktop_lyric\desktop_lyric.exe",
        "desktop_lyric\data\app.so",
        "desktop_lyric\fonts\PretendardVariable.ttf",
        "desktop_lyric\fonts\MaterialIcons-Regular.otf"
    )
    foreach ($name in $vcRuntimeFiles) {
        $required += $name
        $required += "desktop_lyric\$name"
    }
    $missing = @()
    if (-not (Test-Path -LiteralPath (Join-Path $appDir "desktop_lyric\data\flutter_assets") -PathType Container)) {
        $missing += "desktop_lyric\data\flutter_assets"
    }
    foreach ($rp in $required) {
        if (-not (Test-Path -LiteralPath (Join-Path $appDir $rp) -PathType Leaf)) { $missing += $rp }
    }
    $pluginCount = @(Get-ChildItem -LiteralPath $appDir -File -Filter "*_plugin.dll" -ErrorAction SilentlyContinue).Count
    if ($pluginCount -eq 0) { $missing += "*_plugin.dll (none found)" }

    if ($missing.Count -gt 0) {
        throw "Package missing required files: $($missing -join ', ')"
    }
    Write-Host "Key file check passed." -ForegroundColor Green
}

# 只读校验入口：给已有产物目录跑一遍 Test-KeyFiles，不进入交互式打包流程。
if (-not [string]::IsNullOrWhiteSpace($CheckKeyFiles)) {
    try {
        Test-KeyFiles (Resolve-Path -LiteralPath $CheckKeyFiles).Path
        exit 0
    }
    catch {
        Write-Host $_.Exception.Message -ForegroundColor Red
        exit 1
    }
}

function Write-PortableIntegrityFiles([string]$artifactRoot, [string]$version) {
    $manifestEntries = @()
    $checksumLines = @()
    $excludedNames = @("package_manifest.json", "SHA256SUMS.txt")
    $supportDir = Join-Path $artifactRoot ".update"

    Get-ChildItem -LiteralPath $artifactRoot -Recurse -File | Sort-Object FullName | ForEach-Object {
        if ($excludedNames -contains $_.Name) { return }
        $relativePath = $_.FullName.Substring($artifactRoot.Length).TrimStart('\').Replace('\', '/')
        $hash = Get-Sha256Hex $_.FullName
        $manifestEntries += [ordered]@{
            path = $relativePath
            size = $_.Length
            sha256 = $hash
        }
        $checksumLines += "{0} *{1}" -f $hash, $relativePath
    }

    $manifest = [ordered]@{
        version = $version
        files = $manifestEntries
    }
    Write-Utf8NoBom (
        Join-Path $supportDir "package_manifest.json"
    ) (($manifest | ConvertTo-Json -Depth 5) + "`n")
    Write-Utf8NoBom (
        Join-Path $supportDir "SHA256SUMS.txt"
    ) (($checksumLines -join "`n") + "`n")
}

function Set-PortableSupportHidden([string]$artifactRoot) {
    $supportDir = Join-Path $artifactRoot ".update"
    if (-not (Test-Path -LiteralPath $supportDir -PathType Container)) {
        throw "Portable update directory not found: $supportDir"
    }

    Get-ChildItem -LiteralPath $supportDir -Force -Recurse | ForEach-Object {
        $_.Attributes = $_.Attributes -bor [System.IO.FileAttributes]::Hidden
    }
    $directory = Get-Item -LiteralPath $supportDir -Force
    $directory.Attributes = $directory.Attributes -bor [System.IO.FileAttributes]::Hidden
}

function Add-ZipCompressionTypes() {
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
}

function Set-ZipPortableSupportHidden([string]$zipPath) {
    Add-ZipCompressionTypes
    $zip = [System.IO.Compression.ZipFile]::Open(
        $zipPath,
        [System.IO.Compression.ZipArchiveMode]::Update
    )
    try {
        $directoryEntry = @($zip.Entries) | Where-Object {
            $_.FullName -eq ".update/"
        } | Select-Object -First 1
        if ($null -eq $directoryEntry) {
            $directoryEntry = $zip.CreateEntry(".update/")
        }
        $directoryEntry.ExternalAttributes =
            ([int][System.IO.FileAttributes]::Hidden -bor
            [int][System.IO.FileAttributes]::Directory)

        foreach ($entry in @($zip.Entries)) {
            if ($entry.FullName.StartsWith(
                    ".update/",
                    [System.StringComparison]::OrdinalIgnoreCase
                ) -and -not $entry.FullName.EndsWith("/")) {
                $entry.ExternalAttributes = [int][System.IO.FileAttributes]::Hidden
            }
        }
    }
    finally {
        $zip.Dispose()
    }
}

function New-PortablePackage([string]$version, [bool]$buildFirst, [bool]$makeZip) {
    if ($buildFirst) { Invoke-Build $version $true }
    $artifactName = "pure_music_{0}_release_portable" -f $version
    $publishedRoot = Join-Path $finalOutputDir $artifactName
    $publishedZip = Join-Path $finalOutputDir "$artifactName.zip"
    $publishedChecksum = "$publishedZip.sha256"

    if (Test-Path -LiteralPath $publishedRoot) {
        Assert-PathWithin $publishedRoot $finalOutputDir
        Remove-Item -LiteralPath $publishedRoot -Recurse -Force
    }
    foreach ($path in @($publishedZip, $publishedChecksum)) {
        if ($makeZip -and (Test-Path -LiteralPath $path)) {
            Assert-PathWithin $path $finalOutputDir
            Remove-Item -LiteralPath $path -Force
        }
    }

    $staging = New-StagingContainer
    try {
        $artifactRoot = Join-Path $staging $artifactName
        New-Item -ItemType Directory -Force -Path $artifactRoot | Out-Null
        $finalAppDir = New-AppPackage $artifactRoot $version

        Invoke-Step "copy portable update scripts" {
            $supportDir = Join-Path $artifactRoot ".update"
            New-Item -ItemType Directory -Force -Path $supportDir | Out-Null
            foreach ($fileName in @(
                "PORTABLE_README.txt",
                "upgrade_from_previous.ps1",
                "apply_portable_update.ps1"
            )) {
                $source = Join-Path $PSScriptRoot "tool\$fileName"
                if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
                    throw "Portable update file not found: $source"
                }
                Copy-Item -LiteralPath $source -Destination (
                    Join-Path $supportDir $fileName
                ) -Force
            }
        }
        Write-PortableIntegrityFiles $artifactRoot $version

        Invoke-Step "validate portable package" {
            Test-KeyFiles $finalAppDir
            foreach ($fileName in @(
                "PORTABLE_README.txt",
                "upgrade_from_previous.ps1",
                "apply_portable_update.ps1"
            )) {
                $supportFile = Join-Path $artifactRoot ".update\$fileName"
                if (-not (Test-Path -LiteralPath $supportFile -PathType Leaf)) {
                    throw "Portable update file missing from package: $supportFile"
                }
            }
        }

        if ($makeZip) {
            Invoke-Step "create portable archive" {
                $bz = Get-BandizipCliPath
                if ($bz) {
                    Push-Location $artifactRoot
                    try {
                        & $bz c -y -l:9 -r -fmt:zip $publishedZip *
                        if ($LASTEXITCODE -ne 0) {
                            throw "Bandizip failed with exit code $LASTEXITCODE."
                        }
                    }
                    finally { Pop-Location }
                }
                else {
                    Add-ZipCompressionTypes
                    [System.IO.Compression.ZipFile]::CreateFromDirectory(
                        $artifactRoot,
                        $publishedZip,
                        [System.IO.Compression.CompressionLevel]::Optimal,
                        $false
                    )
                }
                if (-not (Test-Path -LiteralPath $publishedZip -PathType Leaf)) {
                    throw "Portable zip was not created: $publishedZip"
                }
                Set-ZipPortableSupportHidden $publishedZip
                $hash = Get-Sha256Hex $publishedZip
                Write-Utf8NoBom $publishedChecksum (
                    "{0} *{1}`n" -f $hash, [System.IO.Path]::GetFileName($publishedZip)
                )
            }
        }

        # Copy first, then hide .update. Hidden folders are skipped by Copy-Item.
        Copy-Item -LiteralPath $artifactRoot -Destination $publishedRoot -Recurse -Force
        Set-PortableSupportHidden $publishedRoot
    }
    finally {
        Remove-StagingContainer
    }

    Write-Host "`n========================================" -ForegroundColor Cyan
    Write-Host "Portable package completed successfully." -ForegroundColor Green
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "Folder:   $publishedRoot" -ForegroundColor Yellow
    if ($makeZip) {
        Write-Host "Archive:  $publishedZip" -ForegroundColor Yellow
        Write-Host "SHA256:   $publishedChecksum" -ForegroundColor Yellow
    }
}

function New-InstallerPackage([string]$version, [bool]$buildFirst) {
    if ($buildFirst) { Invoke-Build $version $false }
    $artifactName = "pure_music_{0}_release_installer" -f $version
    $publishedInstaller = Join-Path $finalOutputDir "$artifactName.exe"
    $publishedChecksum = "$publishedInstaller.sha256"

    $innoCompiler = Get-InnoSetupCompilerPath
    if (-not $innoCompiler) {
        throw "Inno Setup compiler not found. Install Inno Setup 7 or add ISCC.exe to PATH."
    }

    $installerScript = Join-Path $PSScriptRoot "installer\pure_music.iss"
    if (-not (Test-Path -LiteralPath $installerScript -PathType Leaf)) {
        throw "Inno Setup script not found: $installerScript"
    }

    $staging = New-StagingContainer
    try {
        $artifactRoot = Join-Path $staging $artifactName
        New-Item -ItemType Directory -Force -Path $artifactRoot | Out-Null
        $finalAppDir = New-AppPackage $artifactRoot $version

        Invoke-Step "validate installer application" {
            Test-KeyFiles $finalAppDir
        }

        Invoke-Step "create Inno Setup installer" {
            $compiledOutputDir = Join-Path $staging "compiled"
            New-Item -ItemType Directory -Force -Path $compiledOutputDir | Out-Null
            $innoArgs = @(
                "/DSourceDir=$finalAppDir",
                "/DAppVersion=$version",
                "/O$compiledOutputDir",
                "/F$artifactName",
                $installerScript
            )
            & $innoCompiler @innoArgs
            if ($LASTEXITCODE -ne 0) {
                throw "Inno Setup compilation failed with exit code $LASTEXITCODE."
            }

            $compiledInstaller = Join-Path $compiledOutputDir "$artifactName.exe"
            if (-not (Test-Path -LiteralPath $compiledInstaller -PathType Leaf)) {
                throw "Inno Setup did not create the expected installer."
            }

            foreach ($path in @($publishedInstaller, $publishedChecksum)) {
                if (Test-Path -LiteralPath $path) {
                    Assert-PathWithin $path $finalOutputDir
                    try {
                        Remove-Item -LiteralPath $path -Force
                    } catch {
                        # 删除可能被安全策略拦住（甚至先删后抛），旧产物还在
                        # 就改名挪开，保证新产物能落位；不在就无需处理。
                        if (Test-Path -LiteralPath $path) {
                            try {
                                $backup = '{0}.old-{1}' -f (Split-Path $path -Leaf), (Get-Date -Format 'yyyyMMddHHmmss')
                                Rename-Item -LiteralPath $path -NewName $backup
                            } catch {
                                Write-Verbose "旧产物改名失败：$($_.Exception.Message)"
                            }
                        }
                    }
                }
            }
            Move-Item -LiteralPath $compiledInstaller -Destination $publishedInstaller

            $hash = Get-Sha256Hex $publishedInstaller
            Write-Utf8NoBom $publishedChecksum ("{0} *{1}`n" -f $hash, [System.IO.Path]::GetFileName($publishedInstaller))
        }
    }
    finally {
        Remove-StagingContainer
    }

    Write-Host "`n========================================" -ForegroundColor Cyan
    Write-Host "Installer completed successfully." -ForegroundColor Green
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "Installer: $publishedInstaller" -ForegroundColor Yellow
    Write-Host "SHA256:   $publishedChecksum" -ForegroundColor Yellow
}

# ---------- entry ----------

$script:exitCode = 0

trap {
    Remove-StagingContainer
    Write-Host $_.Exception.Message -ForegroundColor Red
    $script:exitCode = 1
    Wait-ForExitPrompt
    exit 1
}

Write-Host "`n===== Pure Music Build =====" -ForegroundColor Cyan
Write-Host "  1. 编译便携版（只出文件夹，不打包）" -ForegroundColor White
Write-Host "  2. 编译便携版并打包 zip" -ForegroundColor White
Write-Host "  3. 编译并制作 Inno Setup 安装器" -ForegroundColor White
Write-Host "  4. 跳过编译，打包已有产物（便携版 zip）" -ForegroundColor White
Write-Host "  5. 跳过编译，使用已有产物制作安装器" -ForegroundColor White
Write-Host "===========================" -ForegroundColor Cyan

if ($Mode -eq 0) {
    $modeInput = (Read-Input "请选择 [1/2/3/4/5]").Trim()
    if ([string]::IsNullOrWhiteSpace($modeInput)) { $modeInput = "2" }
    if ($modeInput -notin @("1", "2", "3", "4", "5")) {
        throw "Invalid selection: $modeInput"
    }
    $selectedMode = [int]$modeInput
}
else {
    $selectedMode = $Mode
}

$defaultVersion = Get-AppSettingsVersion
if ([string]::IsNullOrWhiteSpace($defaultVersion)) { $defaultVersion = "unknown" }

if (-not [string]::IsNullOrWhiteSpace($Version)) {
    $version = $Version.Trim()
}
else {
    $version = (Read-Input "Version (default $defaultVersion)").Trim()
    if ([string]::IsNullOrWhiteSpace($version)) { $version = $defaultVersion }
}
$version = Test-Version $version

switch ($selectedMode) {
    1 { New-PortablePackage $version $true $false }
    2 { New-PortablePackage $version $true $true }
    3 { New-InstallerPackage $version $true }
    4 { New-PortablePackage $version $false $true }
    5 { New-InstallerPackage $version $false }
}

Write-Host "The running Pure Music process was not stopped." -ForegroundColor Gray
Wait-ForExitPrompt
exit 0
