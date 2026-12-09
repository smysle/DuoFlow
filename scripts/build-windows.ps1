#Requires -Version 7.0
param(
    [string]$OutDir,
    [ValidateSet('auto', 'amd64', 'arm64', 'all')]
    [string]$Arch = 'auto',
    [switch]$SkipInstaller,
    [ValidateRange(1, 20)]
    [int]$KeepReleases = 1
)
$ErrorActionPreference = 'Stop'
$selectedArches = switch ($Arch) {
    'auto' {
        if ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq [Runtime.InteropServices.Architecture]::Arm64) {
            @('arm64')
        } else {
            @('amd64')
        }
    }
    'all' { @('amd64', 'arm64') }
    default { @($Arch) }
}
$platformArg = ($selectedArches | ForEach-Object { "windows/$_" }) -join ','
$repo = Split-Path $PSScriptRoot
$revision = git -C $repo rev-parse HEAD
if ($LASTEXITCODE -ne 0) { throw 'Run from a Git checkout.' }
if (git -C $repo status --porcelain) { throw 'Commit the source before building a snapshot.' }
$managedOut = -not $OutDir
if ($managedOut) { $OutDir = Join-Path $repo "build.noindex/release-$($revision.Substring(0,12))" }
$OutDir = [IO.Path]::GetFullPath($OutDir)
$outExisted = Test-Path $OutDir
$succeeded = $false
$tempRoot = Join-Path $env:LOCALAPPDATA "Alma Go/temp/$(Get-Date -Format yyyy-MM-dd)"
$work = Join-Path $tempRoot "mydouyin-build-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $work -Force | Out-Null
$oldProxy = @($env:HTTP_PROXY, $env:HTTPS_PROXY, $env:ALL_PROXY)
try {
    git -C $repo archive --format=zip -o (Join-Path $work 'source.zip') $revision
    if ($LASTEXITCODE -ne 0) { throw 'Cannot archive the source commit.' }
    $source = Join-Path $work 'source'
    Expand-Archive (Join-Path $work 'source.zip') $source
    $env:HTTP_PROXY = 'http://127.0.0.1:10808'
    $env:HTTPS_PROXY = $env:HTTP_PROXY
    $env:ALL_PROXY = 'socks5://127.0.0.1:10808'
    Push-Location $source
    try {
        $buildArgs = @('tool','mygo','build','-platform',$platformArg,'-o',$OutDir)
        if ($SkipInstaller) { $buildArgs += '-skip-installer' }
        & go @buildArgs
        if ($LASTEXITCODE -ne 0) { throw 'Windows build failed.' }
    } finally { Pop-Location }
    $succeeded = $true
    if ($managedOut) {
        $buildRoot = Join-Path $repo 'build.noindex'
        $oldReleases = Get-ChildItem -Path $buildRoot -Directory -Filter 'release-*' -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -ne $OutDir } |
            Sort-Object LastWriteTimeUtc -Descending |
            Select-Object -Skip ([Math]::Max(0, $KeepReleases - 1))
        foreach ($old in $oldReleases) {
            Remove-Item $old.FullName -Recurse -Force
        }
    }
    $artifactDirs = ($selectedArches | ForEach-Object { "$OutDir/windows-$_" }) -join ', '
    Write-Host "Source commit: $revision"
    Write-Host "Platforms: $platformArg"
    Write-Host "Artifacts: $artifactDirs"
} finally {
    $env:HTTP_PROXY, $env:HTTPS_PROXY, $env:ALL_PROXY = $oldProxy
    Remove-Item $work -Recurse -Force
    if (-not $succeeded -and $managedOut -and -not $outExisted -and (Test-Path $OutDir)) {
        Remove-Item $OutDir -Recurse -Force
    }
}
