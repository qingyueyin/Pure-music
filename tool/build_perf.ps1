# 性能排查构建 —— 压测唯一入口。
#
# 两个 dart-define 缺一不可：
#   PORTABLE_BUILD=false  默认是 true。便携模式的数据目录是 exe 同级的 data\，
#                         不读 LOCALAPPDATA；压测靠隔离的 LOCALAPPDATA 提供曲库，
#                         打成便携模式会停在首次启动页、库为空、不播放。
#   PERF_PROBE=true       不带它，PURE_MUSIC_PERF_SCRIPT 自动流程不触发，
#                         build\performance\perf-probe-<pid>.jsonl 一条都不写，
#                         压测等于空跑（2026-11-30 白跑过一组）。
#
# dart-define 变了 Flutter 增量构建不会重链 app.so，所以换了模式必须整目录重建。
# 这里用 build\windows\.build_stamp 判断上一次是不是同模式构建：
#   不是 → 先删 build\windows 再编；是 → 增量构建，省几分钟。

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    $stampFile = Join-Path $root 'build\windows\.build_stamp'
    $needWipe = $true
    if (Test-Path -LiteralPath $stampFile) {
        $previous = Get-Content -LiteralPath $stampFile -TotalCount 1 -ErrorAction SilentlyContinue
        if ($previous -match 'perf=true') { $needWipe = $false }
    }

    if ($needWipe -and (Test-Path -LiteralPath 'build\windows')) {
        Remove-Item -LiteralPath 'build\windows' -Recurse -Force
        Write-Host 'Wiped build\windows (previous build was not a perf build).' -ForegroundColor Yellow
    }

    Write-Host 'Building perf probe release...' -ForegroundColor Cyan
    flutter build windows --release `
        --dart-define=PORTABLE_BUILD=false `
        --dart-define=PERF_PROBE=true
    if ($LASTEXITCODE -ne 0) { throw "flutter build failed (exit $LASTEXITCODE)." }

    $exe = Join-Path $root 'build\windows\x64\runner\Release\pure_music.exe'
    if (-not (Test-Path -LiteralPath $exe)) { throw "Build output missing: $exe" }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $stampFile) | Out-Null
    Set-Content -LiteralPath $stampFile -Value 'perf-build|portable=false|perf=true' -Encoding ascii

    Get-Item -LiteralPath $exe | Select-Object FullName, Length, LastWriteTime | Format-List
    Write-Host ''
    Write-Host '开跑前自检：启动产物，等 30 秒，确认有新的探针日志：' -ForegroundColor Cyan
    Write-Host '  Get-ChildItem build\performance\perf-probe-*.jsonl | Sort-Object LastWriteTime -Descending | Select-Object -First 1'
}
finally {
    Pop-Location
}
