[CmdletBinding()]
param(
    [ValidateSet('MT', 'MD')][string]$Runtime = 'MT',
    [ValidateSet('Speed', 'Size')][string]$Optimize = 'Size',
    [string]$RustLibrary,
    [string]$BuildDirectory = (Join-Path $PSScriptRoot 'out')
)
$ErrorActionPreference = 'Stop'
$locator = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$install = & $locator -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (!$install) { throw 'Install the Visual Studio x64 C++ Build Tools.' }
$vcvars = Join-Path $install 'VC\Auxiliary\Build\vcvars64.bat'
$out = Join-Path $BuildDirectory "$Runtime-$Optimize"
if ($RustLibrary) {
    $RustLibrary = (Resolve-Path -LiteralPath $RustLibrary).Path
    $out += '-Rust'
}
$out = (New-Item -ItemType Directory -Force -Path $out).FullName
$opt = if ($Optimize -eq 'Size') { '/O1 /Ob1 /GR- /Zc:inline' } else { '/O2' }
$sources = Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'src') -Filter '*.cpp' |
    ForEach-Object { '"' + $_.FullName + '"' }
$rustFlags = if ($RustLibrary) {
    $include = Join-Path $PSScriptRoot '../../crates/winshot-ffi/include'
    "/DWINSHOT_USE_RUST_CORE /I""$include"""
} else { '' }
$rustLink = if ($RustLibrary) { """$RustLibrary"" bcrypt.lib userenv.lib ntdll.lib" } else { '' }
$delayedDlls = @(
    'version.dll', 'winmm.dll', 'msimg32.dll', 'd3d11.dll', 'dxgi.dll', 'dcomp.dll', 'd2d1.dll', 'DWrite.dll', 'dwmapi.dll',
    'MFPlat.dll', 'MFReadWrite.dll', 'mf.dll',
    'ole32.dll', 'OLEAUT32.dll', 'COMDLG32.dll', 'SHELL32.dll',
    'api-ms-win-core-winrt-l1-1-0.dll', 'api-ms-win-core-winrt-error-l1-1-1.dll',
    'api-ms-win-shcore-scaling-l1-1-1.dll'
)
if ($RustLibrary) { $delayedDlls += 'gdiplus.dll' }
# WIC loads through COM activation. windowscodecs.lib and mfuuid.lib supply GUIDs.
$delayFlags = ($delayedDlls | ForEach-Object { "/DELAYLOAD:$_" }) -join ' '
$batch = @"
@echo off
call "$vcvars" >nul
if errorlevel 1 exit /b 1
pushd "$PSScriptRoot\src"
rc /nologo /fo "$out\winshot.res" winshot.rc
if errorlevel 1 exit /b 1
popd
if errorlevel 1 exit /b 1
cl /nologo /std:c++20 /permissive- /W4 /EHsc /utf-8 $opt /GL /Gy /Gw /$Runtime /DNDEBUG /DUNICODE /D_UNICODE /DWIN32_LEAN_AND_MEAN /DNOMINMAX $rustFlags /I"%WindowsSdkDir%Include\%WindowsSDKVersion%cppwinrt" $($sources -join ' ') winshot.res /link /OUT:WinShotX.Native.exe /SUBSYSTEM:WINDOWS /INCREMENTAL:NO /LTCG /OPT:REF /OPT:ICF /DEBUG:NONE $delayFlags delayimp.lib user32.lib shell32.lib gdi32.lib msimg32.lib advapi32.lib dwmapi.lib ole32.lib oleaut32.lib uuid.lib runtimeobject.lib d3d11.lib dxgi.lib dcomp.lib d2d1.lib dwrite.lib windowscodecs.lib mf.lib mfplat.lib mfreadwrite.lib mfuuid.lib shlwapi.lib shcore.lib comdlg32.lib winmm.lib version.lib $rustLink
exit /b %errorlevel%
"@
$compile = Join-Path $out 'compile.cmd'
Set-Content -LiteralPath $compile -Value $batch -Encoding Ascii
Push-Location -LiteralPath $out
try {
    & $env:ComSpec /d /c .\compile.cmd | Out-Host
    if ($LASTEXITCODE) { throw "MSVC exited with code $LASTEXITCODE." }
    Get-Item -LiteralPath 'WinShotX.Native.exe'
} finally { Pop-Location }
