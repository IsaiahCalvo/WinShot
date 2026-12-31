<#
.SYNOPSIS
  Uses the installed x64 .NET 8 Desktop Runtime when available. Pass
  -SelfContained to include a compressed runtime. Publishes to a
  stable per-user location, creates Desktop + Start Menu shortcuts pointing there,
  and launches the native tray. Preserve the user's logon preference.

.NOTES
  Because the exe lives at a fixed install path, you can move/delete the shortcuts
  freely and rebuild the source repo without ever breaking the installed app.
  Re-run this script to update the installed copy after code changes.
#>
[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'Programs\WinShot'),
    [switch]$SelfContained,
    [switch]$NoLaunch
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$proj = Join-Path $repo 'src\WinShot\WinShot.csproj'
$InstallDir = [IO.Path]::GetFullPath($InstallDir)
$stage = Join-Path $repo ('artifacts\install-stage-' + [Guid]::NewGuid().ToString('N'))

$dotnet = Join-Path $env:ProgramW6432 'dotnet\dotnet.exe'
$desktop = $false
if (-not $SelfContained -and (Test-Path -LiteralPath $dotnet)) {
    $desktop = [bool]((& $dotnet --list-runtimes) -match '^Microsoft\.WindowsDesktop\.App 8\.0\.\d+ ')
}
$portable = (-not $desktop).ToString().ToLowerInvariant()
Write-Host "Publishing WinShot before stopping the installed app (self-contained: $portable) ..."
dotnet publish $proj -c Release -r win-x64 --self-contained $portable "-p:PublishReadyToRun=$($desktop.ToString().ToLowerInvariant())" "-p:PublishSingleFile=$portable" "-p:EnableCompressionInSingleFile=$portable" -o $stage --nologo
if ($LASTEXITCODE -ne 0) { throw "Publish failed with exit code $LASTEXITCODE; the installed app was not changed." }
& (Join-Path $PSScriptRoot 'build-host.ps1') -OutputDir $stage
foreach ($required in 'WinShot.Host.exe','WinShot.exe','winshot_ffi.dll','THIRD_PARTY_NOTICES.md','licenses\WinShot.txt','Theme\Icons') {
    if (-not (Test-Path -LiteralPath (Join-Path $stage $required))) { throw "Publish did not produce $required." }
}

# Only prune known app files. The previous dependency list identifies runtime
# DLLs, including native ones. A compressed bundle has no loose dependency list.
$oldFiles = @{}
$oldLocales = @()
if (Test-Path -LiteralPath (Join-Path $InstallDir 'WinShot.exe')) {
    $depsPath = Join-Path $InstallDir 'WinShot.deps.json'
    if (Test-Path -LiteralPath $depsPath) {
        $deps = Get-Content -LiteralPath $depsPath -Raw | ConvertFrom-Json
        foreach ($target in $deps.targets.PSObject.Properties) {
            foreach ($package in $target.Value.PSObject.Properties) {
                foreach ($asset in 'runtime','native') {
                    foreach ($name in $package.Value.$asset.PSObject.Properties.Name) {
                        if ($name -like '*.dll') { $oldFiles[[IO.Path]::GetFileName($name)] = $true }
                    }
                }
            }
        }
    }
    foreach ($name in 'WinShot.deps.json','WinShot.runtimeconfig.json','WinShot.pdb','libSkiaSharp.pdb',
        'licenses\Apache-2.0.txt','licenses\SkiaSharp-NativeAssets-THIRD-PARTY-NOTICES.txt','licenses\README.txt',
        'licenses\DotNet-LICENSE.txt','licenses\DotNet-THIRD-PARTY-NOTICES.txt','licenses\WindowsDesktop-LICENSE.txt',
        'libSkiaSharp.dll','SkiaSharp.dll','Microsoft.Windows.SDK.NET.dll','WinRT.Runtime.dll',
        'Vortice.Direct3D11.dll','Vortice.DirectX.dll','Vortice.Mathematics.dll','Vortice.DXGI.dll',
        'SharpGen.Runtime.dll','SharpGen.Runtime.COM.dll','zxing.dll',
        'System.Text.Json.dll','System.IO.Pipelines.dll','System.Text.Encodings.Web.dll',
        'ScreenRecorderLib.dll','ScreenRecorderLib.xml','ScreenRecorderLib.pdb',
        'D3DCompiler_47_cor3.dll','PenImc_cor3.dll','PresentationNative_cor3.dll',
        'vcruntime140_cor3.dll','wpfgfx_cor3.dll','createdump.exe') {
        $oldFiles[$name] = $true
    }
    Get-ChildItem -LiteralPath $InstallDir -File -Filter 'mscordaccore_amd64_amd64_*.dll' | ForEach-Object {
        $oldFiles[$_.Name] = $true
    }
    $oldLocales = Get-ChildItem -LiteralPath $InstallDir -Directory | Where-Object {
        $_.Name -in 'cs','de','es','fr','it','ja','ko','pl','pt-BR','ru','tr','zh-Hans','zh-Hant' -and
        -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
    }
    foreach ($locale in $oldLocales) {
        Get-ChildItem -LiteralPath $locale.FullName -File -Filter '*.resources.dll' | ForEach-Object {
            $oldFiles[(Join-Path $locale.Name $_.Name)] = $true
        }
    }
}

Write-Host "Stopping the installed WinShot ..."
$exe = Join-Path $InstallDir 'WinShot.exe'
$native = Join-Path $InstallDir 'WinShot.Host.exe'
$running = @(Get-Process -Name 'WinShot.Host','WinShot' -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -in $native,$exe })
# The old tray keeps untitled selector and quick-action windows around at idle.
if ($running | Where-Object { $_.MainWindowTitle }) {
    throw 'WinShot has an open window. Finish editing or recording before installing.'
}
if ($running.Count) {
    # The host also shuts down its worker. Older installs listen for --exit.
    $target = if ($running.Path -contains $native) { $native } else { $exe }
    $stopper = Start-Process -FilePath $target -ArgumentList '--exit' -WindowStyle Hidden -PassThru
    foreach ($process in @($stopper) + $running) {
        if (!$process.WaitForExit(15000)) { throw "WinShot process $($process.Id) did not exit. Installation cancelled." }
    }
}

New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
$backup = Join-Path $repo ('artifacts\install-backup-' + [Guid]::NewGuid().ToString('N'))
function Move-PreviousFile([string]$RelativePath) {
    $saved = Join-Path $backup $RelativePath
    New-Item -ItemType Directory -Path (Split-Path -Parent $saved) -Force | Out-Null
    Move-Item -LiteralPath (Join-Path $InstallDir $RelativePath) -Destination $saved
}
Get-ChildItem -LiteralPath $stage -File -Recurse | ForEach-Object {
    $source = $_.FullName
    $relative = $source.Substring($stage.Length + 1)
    $oldFiles.Remove($relative)
    $target = Join-Path $InstallDir $relative
    New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
    try { Copy-Item -LiteralPath $source -Destination $target -Force }
    catch [IO.IOException], [UnauthorizedAccessException] {
        # Windows can retain a file mapping briefly after the process exits.
        # Keep the old file in the repo's build artifacts before replacing it.
        if (-not (Test-Path -LiteralPath $target)) { throw }
        Move-PreviousFile $relative
        Copy-Item -LiteralPath $source -Destination $target
    }
    if ((Get-FileHash -LiteralPath $source).Hash -ne (Get-FileHash -LiteralPath $target).Hash) {
        throw "Installed file did not match the staged build: $relative"
    }
}
foreach ($relative in $oldFiles.Keys) {
    $target = Join-Path $InstallDir $relative
    if (Test-Path -LiteralPath $target -PathType Leaf) {
        try { Remove-Item -LiteralPath $target -Force }
        catch [IO.IOException] { Move-PreviousFile $relative }
        catch [UnauthorizedAccessException] { Move-PreviousFile $relative }
    }
}
foreach ($locale in $oldLocales) {
    if (-not (Get-ChildItem -LiteralPath $locale.FullName -Force)) { [IO.Directory]::Delete($locale.FullName) }
}
if ((Resolve-Path -LiteralPath $stage).Path -eq $stage -and
    (Split-Path -Parent $stage) -eq (Join-Path $repo 'artifacts')) {
    Remove-Item -LiteralPath $stage -Recurse -Force
}
if (-not (Test-Path $exe)) { throw "Publish failed: $exe not found." }

function Set-Shortcut([string]$Path) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $ws = New-Object -ComObject WScript.Shell
    $sc = $ws.CreateShortcut($Path)
    $sc.TargetPath = $native
    $sc.WorkingDirectory = $InstallDir
    $sc.IconLocation = "$exe,0"
    $sc.Description = 'WinShot'
    $sc.Save()
}

Set-Shortcut (Join-Path ([Environment]::GetFolderPath('Desktop')) 'WinShot.lnk')
Set-Shortcut (Join-Path ([Environment]::GetFolderPath('Programs')) 'WinShot.lnk')
Start-Process ie4uinit.exe -ArgumentList '-show' -WindowStyle Hidden  # refresh icon cache

$registration = Start-Process -FilePath $exe -ArgumentList '--install-desktop' -WindowStyle Hidden -PassThru -Wait
if ($registration.ExitCode) { throw "WinShot registration failed: $($registration.ExitCode)" }
if (-not $NoLaunch) {
    $tray = Start-Process -FilePath $native -WorkingDirectory $InstallDir -WindowStyle Hidden -PassThru
    Start-Sleep -Seconds 5
    $tray.Refresh()
    if ($tray.HasExited) { throw "Native tray exited: $($tray.ExitCode)" }
    Write-Host "Host PID $($tray.Id), private $($tray.PrivateMemorySize64) bytes, working set $($tray.WorkingSet64) bytes, $($tray.Threads.Count) threads"
    if ($tray.PrivateMemorySize64 -ge 15MB -or $tray.Threads.Count -notin (1..6)) {
        throw "Native tray exceeds its idle resource budget."
    }
}
Write-Host "Installed WinShot -> $native"
