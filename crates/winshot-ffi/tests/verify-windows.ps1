$ErrorActionPreference = 'Stop'
$crate = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $crate)
$env:CARGO_TARGET_DIR = Join-Path $crate 'target'
$release = Join-Path $env:CARGO_TARGET_DIR 'release'
$smoke = Join-Path $env:CARGO_TARGET_DIR ('abi-smoke-' + [Guid]::NewGuid().ToString('N'))

function Assert-Exit([string]$Operation) {
    if ($LASTEXITCODE -ne 0) { throw "$Operation failed with exit code $LASTEXITCODE." }
}

New-Item -ItemType Directory -Path $smoke -Force | Out-Null
Push-Location $root
try {
    cargo build --workspace --release --locked
    Assert-Exit 'Build release'

    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
    if (-not (Test-Path -LiteralPath $vswhere)) { throw 'Visual Studio Build Tools were not found.' }
    $vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $vs) { throw 'Visual Studio x64 C tools were not found.' }
    $setup = Join-Path $vs 'VC/Auxiliary/Build/vcvars64.bat'
    $inc = Join-Path $crate 'include'
    $source = Join-Path $PSScriptRoot 'abi_smoke.c'
    $batch = Join-Path $smoke 'build-smoke.cmd'
    @"
@echo off
call "$setup"
if errorlevel 1 exit /b %errorlevel%
cd /d "$smoke"
cl /nologo /W4 /WX /TC /DWINSHOT_USE_DLL /I"$inc" /Fe:abi-dynamic.exe "$source" /link "$release\winshot_ffi.dll.lib"
if errorlevel 1 exit /b %errorlevel%
cl /nologo /W4 /WX /TC /I"$inc" /Fe:abi-static.exe "$source" /link "$release\winshot_ffi.lib" ws2_32.lib userenv.lib bcrypt.lib advapi32.lib ntdll.lib
if errorlevel 1 exit /b %errorlevel%
cl /nologo /W4 /WX /TP /DWINSHOT_USE_DLL /I"$inc" /Fe:abi-cpp.exe "$source" /link "$release\winshot_ffi.dll.lib"
if errorlevel 1 exit /b %errorlevel%
"@ | Set-Content -LiteralPath $batch -Encoding Ascii
    & $env:ComSpec /d /c $batch
    Assert-Exit 'Build C ABI smoke programs'
    Copy-Item -LiteralPath (Join-Path $release 'winshot_ffi.dll') -Destination $smoke -Force
    & (Join-Path $smoke 'abi-dynamic.exe')
    Assert-Exit 'C DLL smoke'
    & (Join-Path $smoke 'abi-static.exe')
    Assert-Exit 'C static library smoke'
    & (Join-Path $smoke 'abi-cpp.exe')
    Assert-Exit 'C++ DLL smoke'

    $project = Join-Path $smoke 'AbiSmoke.csproj'
    @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net8.0</TargetFramework>
    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>
    <UseAppHost>false</UseAppHost>
  </PropertyGroup>
</Project>
"@ | Set-Content -LiteralPath $project -Encoding Utf8
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'AbiSmoke.cs') -Destination $smoke -Force
    dotnet build $project -c Release --output (Join-Path $smoke 'managed') --nologo
    Assert-Exit 'Build C# P/Invoke smoke program'
    Copy-Item -LiteralPath (Join-Path $release 'winshot_ffi.dll') -Destination (Join-Path $smoke 'managed') -Force
    dotnet (Join-Path $smoke 'managed/AbiSmoke.dll')
    Assert-Exit 'C# P/Invoke smoke'
    Write-Output 'C DLL, C static library, C++ DLL, and C# P/Invoke smoke programs passed.'
}
finally {
    Pop-Location
}

