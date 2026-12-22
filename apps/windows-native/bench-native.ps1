[CmdletBinding()]
param(
    [ValidateSet('MT', 'MD')][string]$Runtime = 'MT',
    [ValidateSet('Speed', 'Size')][string]$Optimize = 'Size',
    [string]$RustLibrary,
    [switch]$CompareRuntimes,
    [switch]$UseExistingBinary,
    [switch]$NoPublish,
    [string]$ArtifactDirectory,
    [ValidateRange(1, 3600)][int]$SelfTestTimeoutSeconds = 180,
    [string]$BuildDirectory = (Join-Path $PSScriptRoot 'out')
)
$ErrorActionPreference = 'Stop'
$build = @{ Runtime = $Runtime; Optimize = $Optimize; BuildDirectory = $BuildDirectory }
if ($RustLibrary) { $build.RustLibrary = $RustLibrary }
if ($UseExistingBinary) {
    $buildName = "$Runtime-$Optimize"
    if ($RustLibrary) { $buildName += '-Rust' }
    $binary = Get-Item -LiteralPath (Join-Path $BuildDirectory "$buildName/WinShotX.Native.exe")
} else {
    $binary = & (Join-Path $PSScriptRoot 'build.ps1') @build
}

function Measure-Samples([double[]]$Samples) {
    if (!$Samples.Count) { return $null }
    $sorted = @($Samples | Sort-Object)
    $middle = [int][Math]::Floor($sorted.Count / 2)
    $median = if ($sorted.Count % 2) { $sorted[$middle] } else { ($sorted[$middle - 1] + $sorted[$middle]) / 2 }
    [ordered]@{
        count = $sorted.Count
        min_ms = [Math]::Round($sorted[0], 4)
        median_ms = [Math]::Round($median, 4)
        p95_ms = [Math]::Round($sorted[[int][Math]::Ceiling($sorted.Count * 0.95) - 1], 4)
        max_ms = [Math]::Round($sorted[-1], 4)
    }
}

function Start-NativeProcess([string]$Executable, [string]$Arguments, [string]$WorkingDirectory) {
    $info = [Diagnostics.ProcessStartInfo]::new($Executable, $Arguments)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.WorkingDirectory = if ($WorkingDirectory) { $WorkingDirectory } else { Split-Path -Parent $Executable }
    [Diagnostics.Process]::Start($info)
}

function Measure-Tray([string]$Executable, [switch]$MeasureIdle, [switch]$VerifyProtocol) {
    $eventName = 'Local\WinShotX.Native.Bench.' + [Guid]::NewGuid().ToString('N')
    $ready = [Threading.EventWaitHandle]::new($false, 'ManualReset', $eventName)
    $inputs = [Threading.EventWaitHandle]::new($false, 'ManualReset', "$eventName.Inputs")
    $stop = [Threading.EventWaitHandle]::new($false, 'ManualReset', "$eventName.Stop")
    $phaseNames = 'entry', 'pipe_listening', 'window_created', 'hotkeys_registered', 'shell_loaded', 'tray_added', 'ready_signal_prepared', 'entry_since_process_creation', 'inputs_ready'
    $moduleNames = 'shell32.dll', 'combase.dll', 'ole32.dll', 'windows.storage.dll', 'shlwapi.dll', 'MSCTF.dll', 'ucrtbase.dll', 'vcruntime140.dll'
    $trace = [IO.MemoryMappedFiles.MemoryMappedFile]::CreateNew("$eventName.Trace", 16 * $phaseNames.Count)
    $process = $null
    try {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $process = Start-NativeProcess $Executable "--probe-start $eventName"
        $startReturnMs = [Math]::Round($clock.Elapsed.TotalMilliseconds, 4)
        if (!$inputs.WaitOne(5000)) {
            $exitCode = if ($process.HasExited) { $process.ExitCode } else { 'still running' }
            $failure = [InvalidOperationException]::new("The native hotkeys and command pipe did not signal readiness ($exitCode).")
            $failure.Data['ProbeExitCode'] = $exitCode
            throw $failure
        }
        $inputsMs = [Math]::Round($clock.Elapsed.TotalMilliseconds, 4)
        if ($VerifyProtocol) {
            $client = Start-NativeProcess $Executable "--probe-forward $eventName winshot://exit"
            try {
                if (!$client.WaitForExit(5000)) { $client.Kill(); throw 'The protocol client timed out.' }
                if ($client.ExitCode -or !$process.WaitForExit(5000) -or $process.ExitCode) {
                    throw 'The existing tray instance did not accept the winshot://exit command through the pipe.'
                }
                return @{ protocol_forwarded = $true }
            } finally { $client.Dispose() }
        }
        if (!$ready.WaitOne(5000)) {
            $exitCode = if ($process.HasExited) { $process.ExitCode } else { 'still running' }
            $failure = [InvalidOperationException]::new("The hidden tray and hotkeys did not signal readiness ($exitCode).")
            $failure.Data['ProbeExitCode'] = $exitCode
            throw $failure
        }
        $result = [ordered]@{
            ready_ms = [Math]::Round($clock.Elapsed.TotalMilliseconds, 4)
            inputs_ready_ms = $inputsMs
            start_return_ms = $startReturnMs
        }
        $view = $trace.CreateViewAccessor()
        try {
            $result.phases = [ordered]@{}
            for ($i = 0; $i -lt $phaseNames.Count; ++$i) {
                $mask = $view.ReadUInt64(16 * $i + 8)
                $result.phases[$phaseNames[$i]] = [ordered]@{
                    ms_from_entry = [Math]::Round($view.ReadDouble(16 * $i), 4)
                    modules = @(for ($j = 0; $j -lt $moduleNames.Count; ++$j) {
                        if ($mask -band (1 -shl $j)) { $moduleNames[$j] }
                    })
                }
            }
            if ($result.phases.tray_added.ms_from_entry -le 0) { throw 'Missing native startup phase trace.' }
        } finally { $view.Dispose() }
        if ($MeasureIdle) {
            Start-Sleep -Seconds 10
            $process.Refresh()
            $result.private_bytes = $process.PrivateMemorySize64
            $result.working_set_bytes = $process.WorkingSet64
            $result.loaded_modules = @($process.Modules | ForEach-Object ModuleName | Sort-Object)
            $cpuStart = $process.TotalProcessorTime.TotalMilliseconds
            $idleClock = [Diagnostics.Stopwatch]::StartNew()
            Start-Sleep -Seconds 3
            $process.Refresh()
            $cpuMs = $process.TotalProcessorTime.TotalMilliseconds - $cpuStart
            $result.cpu_sample_ms = [Math]::Round($idleClock.Elapsed.TotalMilliseconds, 3)
            $result.cpu_time_ms = [Math]::Round($cpuMs, 3)
            $result.cpu_percent_of_one_core = [Math]::Round(100 * $cpuMs / $idleClock.Elapsed.TotalMilliseconds, 4)
            $maximum = [UIntPtr]::new([UInt64]::MaxValue)
            if (![WinShotNativeMemoryProbe]::SetProcessWorkingSetSize($process.Handle, $maximum, $maximum)) {
                throw [ComponentModel.Win32Exception]::new()
            }
            $process.Refresh()
            $result.trimmed_private_bytes = $process.PrivateMemorySize64
            $result.trimmed_working_set_bytes = $process.WorkingSet64
        }
        $result
    } finally {
        [void]$stop.Set()
        if ($process) {
            if (!$process.WaitForExit(5000)) { $process.Kill(); $process.WaitForExit() }
            $process.Dispose()
        }
        $ready.Dispose()
        $inputs.Dispose()
        $stop.Dispose()
        $trace.Dispose()
    }
}

if (!('WinShotNativeMemoryProbe' -as [type])) {
    Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class WinShotNativeMemoryProbe {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetProcessWorkingSetSize(IntPtr process, UIntPtr minimum, UIntPtr maximum);
}
'@
}
$artifactDir = $binary.DirectoryName
if ($ArtifactDirectory) {
    $artifactDir = (New-Item -ItemType Directory -Force -Path $ArtifactDirectory).FullName
}
$diagnostics = Join-Path $artifactDir 'self-test.json'
$recording = Join-Path $artifactDir 'synthetic-4k60.mp4'
foreach ($file in @($diagnostics, $recording)) {
    if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file }
}
$selfTest = Start-NativeProcess $binary.FullName "--self-test ""$diagnostics"" ""$recording""" $artifactDir
try {
    # Live conformance checks run before the measured startup and idle trials.
    # Their timeout does not change the startup sample count, idle period or encode workload.
    if (!$selfTest.WaitForExit($SelfTestTimeoutSeconds * 1000)) {
        $selfTest.Kill()
        $selfTest.WaitForExit()
        throw "Native self-test exceeded $SelfTestTimeoutSeconds seconds."
    }
    $selfTestExit = $selfTest.ExitCode
} finally { $selfTest.Dispose() }
if (!(Test-Path -LiteralPath $diagnostics)) { throw "The self-test exited with $selfTestExit and produced no report." }
$native = Get-Content -LiteralPath $diagnostics -Raw | ConvertFrom-Json
$encodeStreams = $null
$ffprobe = Get-Command ffprobe -ErrorAction SilentlyContinue
if ($ffprobe -and (Test-Path -LiteralPath $recording)) {
    $probe = & $ffprobe.Source -v error -count_packets -show_entries stream=codec_name,width,height,avg_frame_rate,nb_read_packets -of json $recording
    if ($LASTEXITCODE -eq 0) { $encodeStreams = ($probe | ConvertFrom-Json).streams }
}
$startupConflicts = 0
$launches = @(foreach ($sample in 1..20) {
    for ($retry = 0; ; ++$retry) {
        try { Measure-Tray $binary.FullName; break }
        catch {
            if ($retry -eq 2 -or $_.Exception.Data['ProbeExitCode'] -ne 6) { throw }
            ++$startupConflicts
        }
    }
})
$startup = @($launches | ForEach-Object { $_.ready_ms })
$idle = Measure-Tray $binary.FullName -MeasureIdle
$protocol = Measure-Tray $binary.FullName -VerifyProtocol
$hardware = Get-CimInstance Win32_ComputerSystem | Select-Object Manufacturer, Model, NumberOfLogicalProcessors
$os = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$gpu = @(Get-PnpDevice -Class Display -PresentOnly | Select-Object -ExpandProperty FriendlyName)

$variants = @()
if ($CompareRuntimes) {
    foreach ($variantRuntime in @('MT', 'MD')) {
        foreach ($variantOptimize in @('Size', 'Speed')) {
            if ($variantRuntime -eq $Runtime -and $variantOptimize -eq $Optimize) { continue }
            $variantBuild = @{ Runtime = $variantRuntime; Optimize = $variantOptimize; BuildDirectory = $BuildDirectory }
            if ($RustLibrary) { $variantBuild.RustLibrary = $RustLibrary }
            $variant = & (Join-Path $PSScriptRoot 'build.ps1') @variantBuild
            $samples = @(1..5 | ForEach-Object { (Measure-Tray $variant.FullName).ready_ms })
            $variantIdle = Measure-Tray $variant.FullName -MeasureIdle
            $variants += [ordered]@{
                runtime = $variantRuntime
                optimize = $variantOptimize
                bytes = $variant.Length
                startup_ready = Measure-Samples $samples
                idle_private_bytes = $variantIdle.private_bytes
                idle_working_set_bytes = $variantIdle.working_set_bytes
                trimmed_working_set_bytes = $variantIdle.trimmed_working_set_bytes
            }
        }
    }
}

$combined = @()
if ($native.warm_snapshot_poll_ms.Count -eq $native.hidden_dcomp_commit_ms.Count) {
    for ($i = 0; $i -lt $native.warm_snapshot_poll_ms.Count; ++$i) {
        $combined += $native.warm_snapshot_poll_ms[$i] + $native.hidden_dcomp_commit_ms[$i]
    }
}
$phaseSummary = [ordered]@{}
foreach ($phase in $launches[0].phases.Keys) {
    $phaseSummary[$phase] = Measure-Samples @($launches | ForEach-Object { $_.phases[$phase].ms_from_entry })
}
$baseline = [ordered]@{
    timestamp_utc = [DateTime]::UtcNow.ToString('o')
    machine = $hardware
    windows = [ordered]@{ version = $os.DisplayVersion; build = "$($os.CurrentBuild).$($os.UBR)" }
    gpu = $gpu
    build = [ordered]@{
        runtime = $Runtime
        optimize = $Optimize
        binary = if ($BuildDirectory -eq (Join-Path $PSScriptRoot 'out')) {
            "out/$($binary.Directory.Name)/$($binary.Name)"
        } else { $binary.FullName }
        bytes = $binary.Length
        kib = [Math]::Round($binary.Length / 1KB, 3)
        mib = [Math]::Round($binary.Length / 1MB, 6)
        sha256 = (Get-FileHash -LiteralPath $binary.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    startup = [ordered]@{
        method = 'Process launch to hidden Shell_NotifyIconW success and all global hotkeys registered. Each run starts a new process with caches as found.'
        ready = Measure-Samples $startup
        samples_ms = $startup
        inputs_method = 'Process launch to global hotkey registration and command pipe listening, with icon setup on a separate thread.'
        inputs_ready = Measure-Samples @($launches | ForEach-Object { $_.inputs_ready_ms })
        inputs_samples_ms = @($launches | ForEach-Object { $_.inputs_ready_ms })
        hotkey_conflict_retries = $startupConflicts
        process_start_return = Measure-Samples @($launches | ForEach-Object { $_.start_return_ms })
        phases_ms_from_entry = $phaseSummary
        shell_load_duration = Measure-Samples @($launches | ForEach-Object { $_.phases.shell_loaded.ms_from_entry - $_.phases.hotkeys_registered.ms_from_entry })
        tray_ipc_duration = Measure-Samples @($launches | ForEach-Object { $_.phases.tray_added.ms_from_entry - $_.phases.shell_loaded.ms_from_entry })
        launch_traces = @($launches | ForEach-Object { $_.phases })
    }
    idle = [ordered]@{
        method = 'Hidden tray-only process for 10 seconds before any capture or editor GPU initialization.'
        private_bytes = $idle.private_bytes
        private_mib = [Math]::Round($idle.private_bytes / 1MB, 4)
        working_set_bytes = $idle.working_set_bytes
        working_set_mib = [Math]::Round($idle.working_set_bytes / 1MB, 4)
        trimmed_private_bytes = $idle.trimmed_private_bytes
        trimmed_working_set_bytes = $idle.trimmed_working_set_bytes
        trimmed_private_mib = [Math]::Round($idle.trimmed_private_bytes / 1MB, 4)
        trimmed_working_set_mib = [Math]::Round($idle.trimmed_working_set_bytes / 1MB, 4)
        loaded_modules = $idle.loaded_modules
        cpu_sample_ms = $idle.cpu_sample_ms
        cpu_time_ms = $idle.cpu_time_ms
        cpu_percent_of_one_core = $idle.cpu_percent_of_one_core
    }
    dxgi = [ordered]@{
        method = 'Real desktop acquisition plus GPU copy submission on a warm device. Separate series for re-created duplication, continuous duplication, and warm nonblocking snapshot reuse.'
        first_frame_after_reopening_duplication = Measure-Samples $native.fresh_dxgi_capture_ms
        reopen_duplication = Measure-Samples $native.reopen_dxgi_duplication_ms
        continuous_fresh_capture = Measure-Samples $native.continuous_fresh_dxgi_ms
        warm_snapshot_poll = Measure-Samples $native.warm_snapshot_poll_ms
        crop_readback = Measure-Samples $native.selected_crop_readback_ms
        hidden_dcomp_commit = Measure-Samples $native.hidden_dcomp_commit_ms
        warm_snapshot_plus_hidden_commit = Measure-Samples $combined
        visible_overlay_measured = $false
    }
    named_pipe_protocol_forwarded = $protocol.protocol_forwarded
    self_test_exit_code = $selfTestExit
    self_test_passed = @($native.checks.PSObject.Properties | Where-Object { $_.Value.ok }).Count
    self_test_total = @($native.checks.PSObject.Properties).Count
    self_test = $native
    encoded_mp4_streams = $encodeStreams
    other_build_variants = $variants
}
$json = $baseline | ConvertTo-Json -Depth 12
if (!$selfTestExit -and !$RustLibrary -and !$NoPublish) {
    foreach ($name in 'native-baseline-v9.json', 'native-baseline.json') {
        $destination = Join-Path $PSScriptRoot $name
        [IO.File]::WriteAllText($destination, $json + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    }
}
Write-Output $json
if ($selfTestExit) { exit $selfTestExit }
