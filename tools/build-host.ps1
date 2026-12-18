[CmdletBinding()]
param(
    [string]$OutputDir,
    [version]$Version
)
$ErrorActionPreference = 'Stop'
if (!$OutputDir) { $OutputDir = Join-Path $PSScriptRoot '..\artifacts\host' }
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (!$vs) { throw 'Install MSVC x64 build tools and the Windows SDK.' }
$vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
$source = (Resolve-Path (Join-Path $PSScriptRoot '..\src\WinShot.Host')).Path
if (!$Version) {
    $Version = ([xml](Get-Content "$source\..\WinShot\WinShot.csproj" -Raw)).Project.PropertyGroup[0].Version
}
$dest = New-Item -ItemType Directory -Force -Path $OutputDir
$work = New-Item -ItemType Directory -Path (Join-Path $dest.FullName ([guid]::NewGuid().ToString('N')))
Push-Location $work.FullName
try {
    & cmd.exe /d /c ('call "{0}" >nul && rc.exe /nologo /d VER_MAJOR={2} /d VER_MINOR={3} /d VER_BUILD={4} /i "{1}" /fo host.res "{1}\WinShot.Host.rc" && cl.exe /nologo /std:c++17 /EHsc /O2 /MT /DNDEBUG /DUNICODE /D_UNICODE /W4 /WX "{1}\WinShot.Host.cpp" host.res /link /SUBSYSTEM:WINDOWS /ENTRY:wmainCRTStartup /DELAYLOAD:shell32.dll /OUT:WinShot.Host.exe user32.lib shell32.lib advapi32.lib delayimp.lib' -f $vcvars, $source, $Version.Major, $Version.Minor, $Version.Build)
    if ($LASTEXITCODE) { throw 'WinShot.Host build failed.' }
    Copy-Item -LiteralPath 'WinShot.Host.exe' -Destination $dest.FullName -Force
}
finally {
    Pop-Location
    if ($work.Parent.FullName -eq $dest.FullName) {
        Remove-Item -LiteralPath $work.FullName -Recurse -Force
    }
}
