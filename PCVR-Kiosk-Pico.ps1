<#
.SYNOPSIS
    Pico 4E PCVR kiosk automation for institutional deployments.

.DESCRIPTION
    PowerShell replacement candidate for PCVR_Kiosk_Pico.bat. It does not
    modify or depend on the .bat file, so the two can coexist during a pilot:
    disable the old task on one station, enable PCVR_Kiosk_Pico_PS there,
    and roll back by reversing those two task states.

    Design goals, relative to PCVR_Kiosk_Pico.bat (v0.9.0) and
    PCVR_Kiosk_Meta.ps1 (v3.3.0):

    * Transition-based state machine (Unknown / Asleep / Starting / Awake /
      SleepPending / Degraded) with debounce in both directions, instead of
      the .bat file's stateless 10-second poll.
    * A third observation value, Unknown, for ADB failures. An unauthorized,
      offline, missing, or ambiguous headset is never treated as "asleep",
      so an ADB trust problem cannot tear down a live student session.
    * Non-blocking start phases with deadlines. Sleep can interrupt startup,
      and watchdogs are not starved by a long blocking wake sequence.
    * Pico-specific sequencing: PC Business Streaming first, then the
      headset streaming assistant UI, then SteamVR (vrmonitor), then a
      settle delay, then the PCVR app. SteamVR and Business Streaming are
      not routinely killed: they are the shared runtime, the PC streaming
      app is launched elevated by its own task, and restarting either one
      is slower and more disruptive than restarting the kiosk app.
    * Session adoption on script restart. If the headset is awake and the
      app plus SteamVR are already running, a restarted script adopts the
      session instead of forcing the headset to sleep mid-class.
    * Recovery ladder with backoff and a Degraded state instead of rebooting
      the headset after a few failures. Headset reboot is available only
      behind -AllowHeadsetReboot and is off by default.
    * Single-instance mutex, structured file logging with rotation, a JSON
      status heartbeat for remote checks, a read-only -Diagnose snapshot,
      and a -DryRun mode that logs intended actions without taking them.
    * ADB calls use argument arrays with timeouts and captured exit codes,
      and the target headset is selected explicitly when more than one ADB
      device is attached.

    Signals used as gates are only the ones the fielded .bat already proved
    on this hardware: dumpsys power mWakefulness, pidof for the headset
    streaming assistant, vrmonitor for SteamVR, and the PCVR app process.
    Anything not yet validated on a Pico 4E (a tracking-ready signal, a
    streaming-connected signal) is diagnostic-only until it is observed on
    real hardware. See README_Pico_PS.md for the validation checklist.

.NOTES
    Author: Chad Eitel | License: GPL-3.0 | See README for details
    Developed for the VR Lab, Department of Biomedical Sciences,
    Colorado State University.
    Created: 2026-12-21 | Version: 1.0.6 | Last Updated: 2026-12-21
    Requires SDK Platform-Tools for Windows:
    https://developer.android.com/tools/releases/platform-tools
    Compatible with Windows PowerShell 5.1. No modules required.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\PCVR_Kiosk_Pico.ps1 -Diagnose

    Prints a one-shot, read-only snapshot of ADB, headset, streaming,
    SteamVR, and app state, then exits. Safe to run while the kiosk task
    is running.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\PCVR_Kiosk_Pico.ps1 -DryRun

    Runs the state machine and logs what it would do, without launching or
    killing anything.
#>

[CmdletBinding()]
param(
    # Label used in logs and the status file. Set a distinct value per PC
    # in the pod, for example PICO-POD-01 through PICO-POD-04.
    [string]$StationName = $env:COMPUTERNAME,

    # Full path to adb.exe. Empty means auto-discover from the known lab
    # locations, then PATH.
    [string]$AdbPath = "",

    # Optional ADB serial. Empty means use the only authorized device, and
    # refuse to guess when more than one authorized device is attached.
    [string]$DeviceSerial = "",

    # PCVR app process name (no .exe) and launch target. The launch target
    # may be a UWP shell:appsfolder reference or a full .exe path.
    [string]$AppProcessName = "bv",
    [string]$AppPath = "shell:appsfolder\Perspectus.VR.edu.release_5r2c0dmngbwzj!PerspectusViewer",

    # Browser closed on sleep and on clean-slate wake to clear cached
    # credentials between students, matching the Meta kiosk behavior.
    [string]$EdgeProcessName = "msedge",
    [switch]$KeepEdgeOnSleep,

    # PC-side Pico Business Streaming. Process names cover both the 1.x
    # "Business StreamingUW" naming used by PCVR_Pico_Streaming.xml and
    # the 2.x "Business Streaming" naming. Verify on the pilot PC with
    # -Diagnose and trim this list to what is actually installed.
    [string[]]$PcStreamingProcessNames = @(
        "Business Streaming",
        "Business StreamingUW",
        "BusinessStreamingUW",
        "BusinessStreaming"
    ),
    [string[]]$PcStreamingExePaths = @(
        "C:\Program Files\BusinessStreaming\BusinessStreamingUW\Business StreamingUW.exe"
    ),

    # SteamVR gate process (proven by the .bat) and the runtime process
    # reported for diagnostics only.
    [string]$SteamVrProcessName = "vrmonitor",
    [string]$SteamVrServerProcessName = "vrserver",
    [string]$SteamVrStartupPath = "C:\Program Files (x86)\Steam\steamapps\common\SteamVR\bin\win64\vrstartup.exe",

    # Headset-side streaming assistant package and activity (from the .bat).
    [string]$StreamingPackage = "com.picoxr.bstreamassistant",
    [string]$StreamingActivity = "com.picovr.streamingapplication.ui.MainActivity",

    [string]$LogDirectory = "C:\Users\Public\Documents\Perspectus\Logs\PCVR_Kiosk_Pico",
    [switch]$NoFileLog,
    [switch]$QuietConsole,
    [switch]$DebugLog,

    [int]$PollSeconds = 1,
    [int]$StartupSettleSeconds = 10,
    [int]$WakeDebouncePolls = 2,
    [int]$SleepDebouncePolls = 10,
    [int]$PcStreamingWaitSeconds = 60,
    [int]$AssistantWaitSeconds = 30,
    [int]$SteamVrWaitSeconds = 90,
    [int]$SteamVrSettleSeconds = 5,
    [int]$AppWaitSeconds = 30,
    [int]$MaxStartAttempts = 3,
    [int]$DegradedRetrySeconds = 60,
    [int]$AdbTimeoutSeconds = 8,
    [int]$UnknownTeardownSeconds = 45,

    # Behavior switches. Defaults are the conservative lab settings.
    [switch]$Diagnose,
    [switch]$DryRun,
    [switch]$CleanSlateOnStartup,
    [switch]$StartPcStreamingIfMissing,
    [switch]$StartSteamVrIfMissing,
    [switch]$StopStreamingAssistantOnSleep,
    [switch]$AllowHeadsetReboot
)

$script:Version = "1.0.6"

# Clamp timing inputs to sane ranges so a bad task argument cannot create
# a busy loop or a multi-hour deadline.
$PollSeconds            = [Math]::Max(1, [Math]::Min(30, $PollSeconds))
$StartupSettleSeconds   = [Math]::Max(0, [Math]::Min(600, $StartupSettleSeconds))
$WakeDebouncePolls      = [Math]::Max(1, [Math]::Min(30, $WakeDebouncePolls))
$SleepDebouncePolls     = [Math]::Max(1, [Math]::Min(120, $SleepDebouncePolls))
$PcStreamingWaitSeconds = [Math]::Max(5, [Math]::Min(600, $PcStreamingWaitSeconds))
$AssistantWaitSeconds   = [Math]::Max(5, [Math]::Min(300, $AssistantWaitSeconds))
$SteamVrWaitSeconds     = [Math]::Max(10, [Math]::Min(900, $SteamVrWaitSeconds))
$SteamVrSettleSeconds   = [Math]::Max(0, [Math]::Min(120, $SteamVrSettleSeconds))
$AppWaitSeconds         = [Math]::Max(5, [Math]::Min(300, $AppWaitSeconds))
$MaxStartAttempts       = [Math]::Max(1, [Math]::Min(10, $MaxStartAttempts))
$DegradedRetrySeconds   = [Math]::Max(10, [Math]::Min(3600, $DegradedRetrySeconds))
$AdbTimeoutSeconds      = [Math]::Max(2, [Math]::Min(60, $AdbTimeoutSeconds))

# -----------------------------
# Logging and status
# -----------------------------

$script:LogFile = $null
$script:StatusFile = $null
$script:LogWriteCount = 0
$script:LastAction = ""
$script:LastError = ""

function Get-Timestamp {
    return (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
}

function Initialize-Logging {
    if ($NoFileLog) { return }

    $suffix = ""
    if ($DryRun) { $suffix = ".dryrun" }

    $candidates = @($LogDirectory, (Join-Path $env:TEMP "PCVR_Kiosk_Pico\Logs"))
    foreach ($dir in $candidates) {
        try {
            if (-not (Test-Path -LiteralPath $dir)) {
                New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
            }
            $script:LogFile = Join-Path $dir ("PCVR_Kiosk_Pico_{0}{1}.log" -f $env:COMPUTERNAME, $suffix)
            if (-not $DryRun -and -not $Diagnose) {
                $script:StatusFile = Join-Path $dir ("PCVR_Kiosk_Pico_{0}.status.json" -f $env:COMPUTERNAME)
            }
            # Probe writability now so a permissions problem is visible at
            # startup instead of silently swallowing every log line.
            Add-Content -LiteralPath $script:LogFile -Value "" -Encoding UTF8 -ErrorAction Stop
            return
        }
        catch {
            $script:LogFile = $null
            $script:StatusFile = $null
            continue
        }
    }
    Write-Host "[$(Get-Timestamp)] [WARN] Could not create a log directory; continuing with console logging only."
}

function Rotate-LogIfNeeded {
    if (-not $script:LogFile) { return }
    try {
        $item = Get-Item -LiteralPath $script:LogFile -ErrorAction SilentlyContinue
        if ($item -and $item.Length -gt 5MB) {
            $archive = $script:LogFile + "." + (Get-Date).ToString("yyyyMMdd-HHmmss")
            Move-Item -LiteralPath $script:LogFile -Destination $archive -Force -ErrorAction Stop
            # Keep the newest five archives.
            $dir = Split-Path -Parent $script:LogFile
            $base = Split-Path -Leaf $script:LogFile
            Get-ChildItem -LiteralPath $dir -Filter ($base + ".*") -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending |
                Select-Object -Skip 5 |
                Remove-Item -Force -ErrorAction SilentlyContinue
        }
    }
    catch {
        # Rotation failure must never stop the kiosk loop.
    }
}

function Write-Log {
    param(
        [ValidateSet("DEBUG", "INFO", "WARN", "ERROR")]
        [string]$Level = "INFO",
        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    if ($Level -eq "DEBUG" -and -not $DebugLog) { return }
    if ($Level -eq "ERROR") { $script:LastError = $Message }

    $line = "[{0}] [{1}] [{2}] {3}" -f (Get-Timestamp), $Level, $StationName, $Message

    if (-not $QuietConsole) {
        Write-Host $line
    }
    if ($script:LogFile) {
        try {
            Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction Stop
            $script:LogWriteCount++
            if (($script:LogWriteCount % 300) -eq 0) { Rotate-LogIfNeeded }
        }
        catch {
            # A full disk or locked log file must not stop the kiosk loop.
        }
    }
}

function Write-StatusFile {
    param([System.Collections.IDictionary]$Snapshot)

    if (-not $script:StatusFile) { return }
    try {
        $json = $Snapshot | ConvertTo-Json -Depth 4
        $tmp = $script:StatusFile + ".tmp"
        Set-Content -LiteralPath $tmp -Value $json -Encoding UTF8 -ErrorAction Stop
        Move-Item -LiteralPath $tmp -Destination $script:StatusFile -Force -ErrorAction Stop
    }
    catch {
        # Status reporting is best effort.
    }
}

# -----------------------------
# Console setup
# -----------------------------

function Disable-ConsoleQuickEdit {
    # A stray click in the console window enables QuickEdit selection and
    # pauses the script, which looks exactly like a hung kiosk. The Meta
    # script disables it; keep that protection, guarded so a hidden or
    # redirected console cannot fail startup.
    try {
        if ([Console]::IsInputRedirected) { return }
        if (-not ("Win32.Kernel32Utils" -as [type])) {
            Add-Type -MemberDefinition @"
[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
[DllImport("kernel32.dll", SetLastError = true)]
public static extern IntPtr GetStdHandle(int nStdHandle);
"@ -Name "Kernel32Utils" -Namespace "Win32" -ErrorAction Stop | Out-Null
        }
        $handle = [Win32.Kernel32Utils]::GetStdHandle(-10)
        $mode = 0
        if ([Win32.Kernel32Utils]::GetConsoleMode($handle, [ref]$mode)) {
            $mode = $mode -band -not 0x0040
            $mode = $mode -bor 0x0080
            [void][Win32.Kernel32Utils]::SetConsoleMode($handle, $mode)
        }
    }
    catch {
        Write-Log -Level DEBUG -Message "QuickEdit disable skipped: $($_.Exception.Message)"
    }
}

function Close-SteamVrInitDialog {
    # Field finding 2026-12-22: shortly after the headset sleeps,
    # SteamVR pops "SteamVR initialization failed! No headset
    # detected." with an OK button. It blocks nothing in the engine
    # but a student should never see it. Close it whenever present.
    try {
        if (-not ("Win32.User32Utils" -as [type])) {
            Add-Type -MemberDefinition @"
public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
[DllImport("user32.dll", SetLastError = true)]
public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern int GetWindowText(IntPtr hWnd, System.Text.StringBuilder lpString, int nMaxCount);
[DllImport("user32.dll", SetLastError = true)]
public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
"@ -Name "User32Utils" -Namespace "Win32" -ErrorAction Stop | Out-Null
        }
        $script:DialogHwnd = [IntPtr]::Zero
        $callback = [Win32.User32Utils+EnumWindowsProc] {
            param($hwnd, $lParam)
            $sb = New-Object System.Text.StringBuilder 256
            [void][Win32.User32Utils]::GetWindowText($hwnd, $sb, 256)
            if ($sb.ToString() -like "SteamVR initialization failed*") {
                $script:DialogHwnd = $hwnd
                return $false
            }
            return $true
        }
        [void][Win32.User32Utils]::EnumWindows($callback, [IntPtr]::Zero)
        if ($script:DialogHwnd -ne [IntPtr]::Zero) {
            [void][Win32.User32Utils]::PostMessage($script:DialogHwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
            Write-Log -Message "Closed SteamVR initialization-failed dialog."
        }
    }
    catch {
        Write-Log -Level DEBUG -Message "SteamVR dialog close skipped: $($_.Exception.Message)"
    }
}

# -----------------------------
# ADB wrapper
# -----------------------------

$script:ResolvedAdbPath = $null

function Resolve-AdbPath {
    if ($AdbPath) {
        if (Test-Path -LiteralPath $AdbPath) { return $AdbPath }
        Write-Log -Level ERROR -Message "Configured adb path does not exist: $AdbPath"
        return $null
    }

    $candidates = @(
        "C:\Users\Public\Documents\Perspectus\platform-tools\adb.exe",
        "C:\platform-tools\adb.exe"
    )
    if ($PSScriptRoot) {
        $candidates += (Join-Path $PSScriptRoot "platform-tools\adb.exe")
        $candidates += (Join-Path $PSScriptRoot "adb.exe")
    }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }

    $onPath = Get-Command adb.exe -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }
    return $null
}

function Format-AdbArgument {
    param([string]$Argument)
    if ($Argument -match '[\s"]') {
        return '"' + ($Argument -replace '"', '\"') + '"'
    }
    return $Argument
}

function Invoke-Adb {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,
        [int]$TimeoutSeconds = $AdbTimeoutSeconds
    )

    $result = [pscustomobject]@{
        ExitCode = -1
        TimedOut = $false
        StdOut   = ""
        StdErr   = ""
    }

    if (-not $script:ResolvedAdbPath) {
        $result.StdErr = "adb.exe not found"
        return $result
    }

    $proc = $null
    try {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $script:ResolvedAdbPath
        $startInfo.Arguments = (($Arguments | ForEach-Object { Format-AdbArgument $_ }) -join " ")
        $startInfo.UseShellExecute = $false
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.CreateNoWindow = $true

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $startInfo
        [void]$proc.Start()

        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()

        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
            $result.TimedOut = $true
            try { $proc.Kill() } catch { }
            [void]$proc.WaitForExit(2000)
        }
        else {
            $result.ExitCode = $proc.ExitCode
        }

        try { $result.StdOut = $stdoutTask.Result } catch { }
        try { $result.StdErr = $stderrTask.Result } catch { }
    }
    catch {
        $result.StdErr = $_.Exception.Message
    }
    finally {
        if ($proc) { $proc.Dispose() }
    }

    if ($null -eq $result.StdOut) { $result.StdOut = "" }
    if ($null -eq $result.StdErr) { $result.StdErr = "" }
    return $result
}

function Invoke-AdbMutating {
    # Every state-changing ADB command goes through here so -DryRun has a
    # single, auditable choke point.
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,
        [Parameter(Mandatory = $true)]
        [string]$Description
    )

    $script:LastAction = $Description
    if ($DryRun) {
        Write-Log -Message "[DryRun] Would run adb $($Arguments -join ' ') ($Description)"
        return [pscustomobject]@{ ExitCode = 0; TimedOut = $false; StdOut = ""; StdErr = "" }
    }
    Write-Log -Message "$Description (adb $($Arguments -join ' '))"
    return (Invoke-Adb -Arguments $Arguments)
}

# -----------------------------
# Local process helpers
# -----------------------------

function Get-ProcessesSafe {
    param([Parameter(Mandatory = $true)][string[]]$Names)

    $found = @()
    foreach ($name in $Names) {
        if (-not $name) { continue }
        $procs = Get-Process -Name $name -ErrorAction SilentlyContinue
        if ($procs) { $found += @($procs) }
    }
    return , $found
}

function Test-ProcessRunning {
    param([Parameter(Mandatory = $true)][string[]]$Names)
    return ((Get-ProcessesSafe -Names $Names).Count -gt 0)
}

function Stop-Processes {
    param(
        [Parameter(Mandatory = $true)][string[]]$Names,
        [Parameter(Mandatory = $true)][string]$Reason,
        [int]$GraceSeconds = 0
    )

    $procs = Get-ProcessesSafe -Names $Names
    if ($procs.Count -eq 0) { return $true }

    $script:LastAction = "Stop $($Names -join ', '): $Reason"
    if ($DryRun) {
        Write-Log -Message "[DryRun] Would stop $($Names -join ', ') ($Reason)"
        return $true
    }

    if ($GraceSeconds -gt 0) {
        foreach ($proc in $procs) {
            try {
                if ($proc.MainWindowHandle -ne [IntPtr]::Zero) {
                    [void]$proc.CloseMainWindow()
                }
            }
            catch { }
        }
        $deadline = (Get-Date).AddSeconds($GraceSeconds)
        while ((Get-Date) -lt $deadline) {
            if (-not (Test-ProcessRunning -Names $Names)) { return $true }
            Start-Sleep -Milliseconds 250
        }
    }

    # Force-kill the whole tree so helper child processes cannot hold the
    # OpenXR session or the app singleton into the next student session.
    foreach ($proc in (Get-ProcessesSafe -Names $Names)) {
        Write-Log -Message "Force-stopping $($proc.ProcessName) (PID $($proc.Id)): $Reason"
        & taskkill.exe /T /F /PID $proc.Id 2>$null | Out-Null
    }

    $deadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-ProcessRunning -Names $Names)) { return $true }
        Start-Sleep -Milliseconds 250
    }
    Write-Log -Level WARN -Message "$($Names -join ', ') still running after stop attempt: $Reason"
    return $false
}

# -----------------------------
# Headset observation
# -----------------------------

$script:CurrentSerial = $null
$script:BatteryLevel = $null
$script:LastBatteryCheck = $null

function Get-AdbDeviceSelection {
    $selection = [pscustomobject]@{
        Status = "AdbMissing"
        Serial = $null
        Detail = ""
    }

    if (-not $script:ResolvedAdbPath) {
        $selection.Detail = "adb.exe not found in configured or known locations"
        return $selection
    }

    $result = Invoke-Adb -Arguments @("devices")
    if ($result.TimedOut) {
        $selection.Status = "AdbError"
        $selection.Detail = "adb devices timed out after $AdbTimeoutSeconds seconds"
        return $selection
    }
    if ($result.ExitCode -ne 0) {
        $selection.Status = "AdbError"
        $selection.Detail = ("adb devices failed: " + $result.StdErr.Trim())
        return $selection
    }

    $devices = @()
    foreach ($line in ($result.StdOut -split "`r?`n")) {
        if ($line -match '^(\S+)\s+(device|unauthorized|offline|recovery|sideload|bootloader)\b') {
            $devices += [pscustomobject]@{ Serial = $Matches[1]; State = $Matches[2] }
        }
    }

    if ($DeviceSerial) {
        $match = $devices | Where-Object { $_.Serial -eq $DeviceSerial } | Select-Object -First 1
        if (-not $match) {
            $selection.Status = "NoDevice"
            $selection.Detail = "Configured headset serial is not attached"
            return $selection
        }
        if ($match.State -eq "device") {
            $selection.Status = "Ready"
            $selection.Serial = $match.Serial
        }
        elseif ($match.State -eq "unauthorized") {
            $selection.Status = "Unauthorized"
            $selection.Serial = $match.Serial
            $selection.Detail = "Headset has not authorized this PC for ADB"
        }
        else {
            $selection.Status = "Offline"
            $selection.Serial = $match.Serial
            $selection.Detail = "Headset ADB state is $($match.State)"
        }
        return $selection
    }

    $authorized = @($devices | Where-Object { $_.State -eq "device" })
    if ($authorized.Count -eq 1) {
        $selection.Status = "Ready"
        $selection.Serial = $authorized[0].Serial
        return $selection
    }
    if ($authorized.Count -gt 1) {
        $selection.Status = "Ambiguous"
        $selection.Detail = "$($authorized.Count) authorized ADB devices attached; set -DeviceSerial to choose the headset"
        return $selection
    }
    $unauthorized = @($devices | Where-Object { $_.State -eq "unauthorized" })
    if ($unauthorized.Count -gt 0) {
        $selection.Status = "Unauthorized"
        $selection.Serial = $unauthorized[0].Serial
        $selection.Detail = "Headset has not authorized this PC for ADB"
        return $selection
    }
    if ($devices.Count -gt 0) {
        $selection.Status = "Offline"
        $selection.Serial = $devices[0].Serial
        $selection.Detail = "Headset ADB state is $($devices[0].State)"
        return $selection
    }

    $selection.Status = "NoDevice"
    $selection.Detail = "No ADB device attached"
    return $selection
}

function Update-BatteryLevel {
    if (-not $script:CurrentSerial) { return }
    $now = Get-Date
    if ($script:LastBatteryCheck -and ($now - $script:LastBatteryCheck).TotalSeconds -lt 60) { return }
    $script:LastBatteryCheck = $now

    $result = Invoke-Adb -Arguments @("-s", $script:CurrentSerial, "shell", "dumpsys", "battery")
    if ($result.StdOut -match '(?m)^\s*level:\s*(\d+)') {
        $script:BatteryLevel = [int]$Matches[1]
    }
}

function Get-HeadsetObservation {
    # Returns Awake, Asleep, or Unknown. Unknown is the load-bearing
    # difference from the Meta script: ADB trouble is not sleep, and it
    # must never count toward the sleep debounce or tear down a session.
    $observation = [pscustomobject]@{
        Value        = "Unknown"
        DeviceStatus = "Unknown"
        Serial       = $null
        Wakefulness  = $null
        Detail       = ""
    }

    $selection = Get-AdbDeviceSelection
    $observation.DeviceStatus = $selection.Status
    $observation.Serial = $selection.Serial
    $observation.Detail = $selection.Detail
    $script:CurrentSerial = $selection.Serial

    if ($selection.Status -ne "Ready") {
        return $observation
    }

    $power = Invoke-Adb -Arguments @("-s", $selection.Serial, "shell", "dumpsys", "power")
    if ($power.TimedOut) {
        $observation.DeviceStatus = "AdbError"
        $observation.Detail = "dumpsys power timed out"
        return $observation
    }

    if ($power.StdOut -match 'mWakefulness=(\w+)') {
        $observation.Wakefulness = $Matches[1]
        if ($Matches[1] -eq "Awake") {
            $observation.Value = "Awake"
        }
        elseif ($Matches[1] -eq "Asleep" -or $Matches[1] -eq "Dozing") {
            $observation.Value = "Asleep"
        }
    }

    if ($observation.Value -eq "Unknown") {
        # Fallback only. mWakefulness is the signal the fielded .bat proved
        # on the Pico 4E; deviceidle is the Meta script's lighter check.
        $idle = Invoke-Adb -Arguments @("-s", $selection.Serial, "shell", "dumpsys", "deviceidle")
        if ($idle.StdOut -match 'mScreenOn=(true|false)') {
            if ($Matches[1] -eq "true") { $observation.Value = "Awake" }
            else { $observation.Value = "Asleep" }
            $observation.Detail = "Wakefulness unavailable; used deviceidle mScreenOn"
        }
        else {
            $observation.Detail = "Could not parse headset wakefulness"
        }
    }

    Update-BatteryLevel
    return $observation
}

function Get-AssistantPid {
    if (-not $script:CurrentSerial) { return $null }
    $result = Invoke-Adb -Arguments @("-s", $script:CurrentSerial, "shell", "pidof", $StreamingPackage)
    if ($result.StdOut -match '(\d+)') {
        return [int]$Matches[1]
    }
    return $null
}

function Start-AssistantUi {
    if (-not $script:CurrentSerial) {
        Write-Log -Level WARN -Message "Cannot present streaming assistant UI: no ready headset selected."
        return $false
    }
    $component = "$StreamingPackage/$StreamingActivity"
    $result = Invoke-AdbMutating -Description "Present Pico streaming assistant UI" -Arguments @(
        "-s", $script:CurrentSerial, "shell", "am", "start",
        "-n", $component,
        "-a", "android.intent.action.MAIN",
        "-c", "android.intent.category.LAUNCHER"
    )
    if ($result.TimedOut -or $result.StdOut -match 'Error|Exception') {
        Write-Log -Level WARN -Message "Streaming assistant UI launch reported a problem: $($result.StdOut.Trim()) $($result.StdErr.Trim())"
        return $false
    }
    return $true
}

function Stop-Assistant {
    if (-not $script:CurrentSerial) { return }
    [void](Invoke-AdbMutating -Description "Force-stop Pico streaming assistant for recovery" -Arguments @(
        "-s", $script:CurrentSerial, "shell", "am", "force-stop", $StreamingPackage
    ))
}

# -----------------------------
# Kiosk app actions
# -----------------------------

function Start-KioskApp {
    $script:LastAction = "Launch kiosk app"
    if ($DryRun) {
        Write-Log -Message "[DryRun] Would launch kiosk app: $AppPath"
        return $true
    }
    try {
        Write-Log -Message "Launching kiosk app: $AppPath"
        Start-Process $AppPath -ErrorAction Stop
        return $true
    }
    catch {
        Write-Log -Level ERROR -Message "Kiosk app launch failed: $($_.Exception.Message)"
        return $false
    }
}

function Stop-KioskAppAndEdge {
    param([Parameter(Mandatory = $true)][string]$Reason)

    [void](Stop-Processes -Names @($AppProcessName) -Reason $Reason -GraceSeconds 3)
    if (-not $KeepEdgeOnSleep) {
        [void](Stop-Processes -Names @($EdgeProcessName) -Reason $Reason -GraceSeconds 0)
    }
}

function Start-PcStreamingIfConfigured {
    if (-not $StartPcStreamingIfMissing) { return $false }
    foreach ($path in $PcStreamingExePaths) {
        if (Test-Path -LiteralPath $path) {
            $script:LastAction = "Start PC Business Streaming"
            if ($DryRun) {
                Write-Log -Message "[DryRun] Would start PC Business Streaming: $path"
                return $true
            }
            try {
                Write-Log -Message "Starting PC Business Streaming: $path"
                Start-Process -FilePath $path -ErrorAction Stop
                return $true
            }
            catch {
                Write-Log -Level WARN -Message "PC Business Streaming start failed: $($_.Exception.Message)"
                return $false
            }
        }
    }
    Write-Log -Level WARN -Message "PC Business Streaming is missing and no configured executable path exists."
    return $false
}

function Start-SteamVrIfConfigured {
    if (-not $StartSteamVrIfMissing) { return $false }
    if (-not (Test-Path -LiteralPath $SteamVrStartupPath)) {
        Write-Log -Level WARN -Message "SteamVR startup executable not found: $SteamVrStartupPath"
        return $false
    }
    $script:LastAction = "Start SteamVR"
    if ($DryRun) {
        Write-Log -Message "[DryRun] Would start SteamVR: $SteamVrStartupPath"
        return $true
    }
    try {
        Write-Log -Message "Starting SteamVR: $SteamVrStartupPath"
        Start-Process -FilePath $SteamVrStartupPath -ErrorAction Stop
        return $true
    }
    catch {
        Write-Log -Level WARN -Message "SteamVR start failed: $($_.Exception.Message)"
        return $false
    }
}

# -----------------------------
# Diagnostics (read-only)
# -----------------------------

function Show-Diagnosis {
    Write-Host ""
    Write-Host "PCVR Kiosk Pico diagnosis"
    Write-Host "  Station:        $StationName ($env:COMPUTERNAME)"
    Write-Host "  Script version: $script:Version"
    Write-Host "  Time:           $(Get-Timestamp)"
    Write-Host "  Log file:       $script:LogFile"
    Write-Host "  Status file:    $script:StatusFile"
    Write-Host ""

    if ($script:ResolvedAdbPath) {
        Write-Host "ADB: $script:ResolvedAdbPath"
        $version = Invoke-Adb -Arguments @("version")
        $firstLine = ($version.StdOut -split "`r?`n" | Select-Object -First 1)
        Write-Host "  $firstLine"
        $devices = Invoke-Adb -Arguments @("devices", "-l")
        Write-Host "  adb devices -l:"
        foreach ($line in ($devices.StdOut -split "`r?`n")) {
            if ($line.Trim()) { Write-Host "    $line" }
        }
    }
    else {
        Write-Host "ADB: NOT FOUND (checked configured path, lab locations, and PATH)"
    }
    Write-Host ""

    $observation = Get-HeadsetObservation
    Write-Host "Headset observation: $($observation.Value)"
    Write-Host "  Device status: $($observation.DeviceStatus)"
    Write-Host "  Serial:        $($observation.Serial)"
    Write-Host "  mWakefulness:  $($observation.Wakefulness)"
    Write-Host "  Battery level: $script:BatteryLevel"
    if ($observation.Detail) { Write-Host "  Detail:        $($observation.Detail)" }

    if ($observation.DeviceStatus -eq "Ready") {
        $assistantPid = Get-AssistantPid
        Write-Host "  Streaming assistant package: $StreamingPackage"
        Write-Host "  Streaming assistant PID:     $assistantPid"

        $model = Invoke-Adb -Arguments @("-s", $observation.Serial, "shell", "getprop", "ro.product.model")
        $release = Invoke-Adb -Arguments @("-s", $observation.Serial, "shell", "getprop", "ro.build.version.release")
        Write-Host "  Model:         $($model.StdOut.Trim())"
        Write-Host "  Android:       $($release.StdOut.Trim())"

        # Diagnostic only until validated on the Pico 4E: which activity is
        # resumed tells us whether the streaming UI is actually in front of
        # the student when its process is alive but SteamVR has not started.
        $activity = Invoke-Adb -Arguments @("-s", $observation.Serial, "shell", "dumpsys", "activity", "activities")
        $resumed = $activity.StdOut -split "`r?`n" |
            Where-Object { $_ -match 'mResumedActivity|topResumedActivity' } |
            Select-Object -First 3
        if ($resumed) {
            Write-Host "  Resumed activity (diagnostic):"
            foreach ($line in $resumed) { Write-Host "    $($line.Trim())" }
        }
    }
    Write-Host ""

    Write-Host "PC processes:"
    $checks = @(
        @{ Label = "PC Business Streaming"; Names = $PcStreamingProcessNames },
        @{ Label = "SteamVR monitor (gate)"; Names = @($SteamVrProcessName) },
        @{ Label = "SteamVR server (diagnostic)"; Names = @($SteamVrServerProcessName) },
        @{ Label = "Kiosk app"; Names = @($AppProcessName) },
        @{ Label = "Edge"; Names = @($EdgeProcessName) }
    )
    foreach ($check in $checks) {
        $procs = Get-ProcessesSafe -Names $check.Names
        if ($procs.Count -eq 0) {
            Write-Host ("  {0}: not running (looked for: {1})" -f $check.Label, ($check.Names -join ", "))
        }
        else {
            foreach ($proc in $procs) {
                $path = ""
                try { $path = $proc.Path } catch { $path = "(path not readable, likely elevated)" }
                Write-Host ("  {0}: {1} PID {2} {3}" -f $check.Label, $proc.ProcessName, $proc.Id, $path)
            }
        }
    }
    Write-Host ""
    Write-Host "Configured paths:"
    foreach ($path in $PcStreamingExePaths) {
        Write-Host ("  PC streaming exe exists={0}  {1}" -f (Test-Path -LiteralPath $path), $path)
    }
    Write-Host ("  SteamVR startup exists={0}  {1}" -f (Test-Path -LiteralPath $SteamVrStartupPath), $SteamVrStartupPath)
    Write-Host "  Kiosk app launch target: $AppPath"
    Write-Host ""
}

# -----------------------------
# State machine
# -----------------------------

$script:State = "Unknown"
$script:StateSince = Get-Date
$script:WakeCount = 0
$script:SleepCount = 0
$script:StartPhase = $null
$script:PhaseStartedAt = $null
$script:PhaseDeadline = $null
$script:NextActionAt = $null
$script:StartAttempt = 0
$script:UiPresentations = 0
$script:LastUiPresentedAt = $null
$script:PcStreamingStartTried = $false
$script:PcStreamingMissingLogged = $false
$script:SteamVrStartTried = $false
$script:AppLaunchAt = $null
$script:AppLaunchCount = 0
$script:WakeDetectedAt = $null
$script:SessionStartedAt = $null
$script:DegradedCycles = 0
$script:NextDegradedRetryAt = $null
$script:LastRebootAt = $null
$script:LastWatchdogAt = $null
$script:LastAssistantPid = $null
$script:AssistantMissingLogged = $false
$script:PcStreamingMissingAwakeLogged = $false
$script:SteamVrMissingSince = $null
$script:AppExitTimes = @()
$script:AsleepCleanupDone = $false
$script:StartupAdoptionChecked = $false
$script:LastDeviceStatus = $null
$script:LastStatusWriteAt = $null
$script:LastHeartbeatAt = $null
$script:UnknownSince = $null

function Set-State {
    param(
        [Parameter(Mandatory = $true)][string]$NewState,
        [string]$Reason = ""
    )
    if ($script:State -ne $NewState) {
        $message = "State: $($script:State) -> $NewState"
        if ($Reason) { $message += " ($Reason)" }
        Write-Log -Message $message
        $script:State = $NewState
        $script:StateSince = Get-Date
    }
}

function Set-StartPhase {
    param(
        [Parameter(Mandatory = $true)][string]$Phase,
        [int]$DeadlineSeconds = 30
    )
    $script:StartPhase = $Phase
    $script:PhaseStartedAt = Get-Date
    $script:PhaseDeadline = (Get-Date).AddSeconds($DeadlineSeconds)
    Write-Log -Level DEBUG -Message "Start phase: $Phase (deadline ${DeadlineSeconds}s, attempt $($script:StartAttempt)/$MaxStartAttempts)"
}

function Get-StatusSnapshot {
    param($Observation)

    $serialDisplay = $null
    if ($Observation -and $Observation.Serial) {
        $serial = [string]$Observation.Serial
        if ($serial.Length -gt 4) { $serialDisplay = "..." + $serial.Substring($serial.Length - 4) }
        else { $serialDisplay = $serial }
    }

    return [ordered]@{
        station          = $StationName
        computerName     = $env:COMPUTERNAME
        scriptVersion    = $script:Version
        scriptPid        = $PID
        updated          = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ssK")
        state            = $script:State
        stateSince       = $script:StateSince.ToString("yyyy-MM-ddTHH:mm:ssK")
        startPhase       = $script:StartPhase
        observation      = $(if ($Observation) { $Observation.Value } else { $null })
        deviceStatus     = $(if ($Observation) { $Observation.DeviceStatus } else { $null })
        deviceDetail     = $(if ($Observation) { $Observation.Detail } else { $null })
        headsetSerial    = $serialDisplay
        batteryLevel     = $script:BatteryLevel
        assistantPid     = $script:LastAssistantPid
        pcStreaming      = (Test-ProcessRunning -Names $PcStreamingProcessNames)
        steamVr          = (Test-ProcessRunning -Names @($SteamVrProcessName))
        steamVrServer    = (Test-ProcessRunning -Names @($SteamVrServerProcessName))
        kioskApp         = (Test-ProcessRunning -Names @($AppProcessName))
        sessionStarted   = $(if ($script:SessionStartedAt) { $script:SessionStartedAt.ToString("yyyy-MM-ddTHH:mm:ssK") } else { $null })
        degradedCycles   = $script:DegradedCycles
        lastAction       = $script:LastAction
        lastError        = $script:LastError
    }
}

function Publish-Status {
    param($Observation, [switch]$Force)

    $now = Get-Date
    if (-not $Force -and $script:LastStatusWriteAt -and ($now - $script:LastStatusWriteAt).TotalSeconds -lt 15) {
        return
    }
    $script:LastStatusWriteAt = $now
    Write-StatusFile -Snapshot (Get-StatusSnapshot -Observation $Observation)
}

function Begin-Starting {
    param(
        [Parameter(Mandatory = $true)][string]$Reason,
        [bool]$CleanSlate = $false,
        [string]$InitialPhase = ""
    )

    if (-not $script:WakeDetectedAt) { $script:WakeDetectedAt = Get-Date }
    $script:StartAttempt = 1
    $script:AppLaunchCount = 0
    $script:AppLaunchAt = $null
    $script:UiPresentations = 0
    $script:LastUiPresentedAt = $null
    $script:PcStreamingStartTried = $false
    $script:PcStreamingMissingLogged = $false
    $script:SteamVrStartTried = $false
    $script:NextActionAt = $null
    $script:WakeCount = 0
    $script:SleepCount = 0
    $script:AsleepCleanupDone = $false

    Set-State -NewState "Starting" -Reason $Reason

    if ($InitialPhase) {
        Set-StartPhase -Phase $InitialPhase -DeadlineSeconds $AppWaitSeconds
    }
    elseif ($CleanSlate) {
        Set-StartPhase -Phase "CleanSlate" -DeadlineSeconds 30
    }
    else {
        Set-StartPhase -Phase "WaitPcStreaming" -DeadlineSeconds $PcStreamingWaitSeconds
    }
}

function Enter-Degraded {
    param(
        [Parameter(Mandatory = $true)][string]$Reason,
        $Observation
    )

    Write-Log -Level ERROR -Message "Start sequence failed: $Reason"
    Stop-KioskAppAndEdge -Reason "Degraded state: $Reason"

    if ($AllowHeadsetReboot -and $Observation -and $Observation.Value -eq "Awake" -and $script:CurrentSerial) {
        $rebootAllowed = $true
        if ($script:LastRebootAt -and ((Get-Date) - $script:LastRebootAt).TotalHours -lt 4) {
            $rebootAllowed = $false
        }
        if ($rebootAllowed) {
            Write-Log -Level WARN -Message "AllowHeadsetReboot is set; rebooting headset as last-resort recovery."
            $script:LastRebootAt = Get-Date
            [void](Invoke-AdbMutating -Description "Reboot headset (last-resort recovery)" -Arguments @("-s", $script:CurrentSerial, "reboot"))
            $script:WakeCount = 0
            $script:SleepCount = 0
            $script:WakeDetectedAt = $null
            Set-State -NewState "Unknown" -Reason "headset rebooting"
            return
        }
        Write-Log -Level WARN -Message "Headset reboot suppressed: one reboot already issued in the last 4 hours."
    }

    $script:DegradedCycles++
    $backoff = [Math]::Min(900, $DegradedRetrySeconds * [Math]::Pow(2, [Math]::Min(4, $script:DegradedCycles - 1)))
    $script:NextDegradedRetryAt = (Get-Date).AddSeconds($backoff)
    $script:WakeDetectedAt = $null
    Set-State -NewState "Degraded" -Reason "$Reason; retry in ${backoff}s"
    Write-Log -Level WARN -Message "Degraded cycle $($script:DegradedCycles). Next automatic retry at $($script:NextDegradedRetryAt.ToString('HH:mm:ss')), or immediately on the next sleep/wake cycle."
}

function Fail-StartAttempt {
    param(
        [Parameter(Mandatory = $true)][string]$Reason,
        $Observation
    )

    if ($script:StartAttempt -lt $MaxStartAttempts) {
        Write-Log -Level WARN -Message "Start attempt $($script:StartAttempt)/$MaxStartAttempts failed: $Reason"
        $script:StartAttempt++
        $script:UiPresentations = 0
        $script:LastUiPresentedAt = $null
        $script:PcStreamingStartTried = $false
        $script:PcStreamingMissingLogged = $false
        $script:SteamVrStartTried = $false
        $script:AppLaunchCount = 0
        $script:AppLaunchAt = $null

        # A wedged assistant process is the most likely recoverable cause,
        # and the kiosk app is not running yet, so force-stopping it here
        # cannot interrupt a student session.
        if ($script:StartAttempt -ge 2) { Stop-Assistant }

        $script:NextActionAt = (Get-Date).AddSeconds(5 * $script:StartAttempt)
        Set-StartPhase -Phase "WaitPcStreaming" -DeadlineSeconds $PcStreamingWaitSeconds
    }
    else {
        Enter-Degraded -Reason $Reason -Observation $Observation
    }
}

function Teardown-Session {
    param([Parameter(Mandatory = $true)][string]$Reason)

    if ($script:SessionStartedAt) {
        $duration = [Math]::Round(((Get-Date) - $script:SessionStartedAt).TotalMinutes, 1)
        Write-Log -Message "Ending session after $duration minutes: $Reason"
    }
    else {
        Write-Log -Message "Teardown: $Reason"
    }

    Stop-KioskAppAndEdge -Reason $Reason
    if ($StopStreamingAssistantOnSleep) { Stop-Assistant }

    $script:SessionStartedAt = $null
    $script:WakeDetectedAt = $null
    $script:WakeCount = 0
    $script:SleepCount = 0
    $script:DegradedCycles = 0
    $script:AppExitTimes = @()
    $script:SteamVrMissingSince = $null
    $script:AsleepCleanupDone = $true
    Set-State -NewState "Asleep" -Reason $Reason
}

function Invoke-StartingTick {
    param($Observation)

    $now = Get-Date
    if ($script:NextActionAt -and $now -lt $script:NextActionAt) { return }
    $script:NextActionAt = $null

    switch ($script:StartPhase) {

        "CleanSlate" {
            Stop-KioskAppAndEdge -Reason "clean slate before new session"
            if ($DryRun -or -not (Test-ProcessRunning -Names @($AppProcessName))) {
                Set-StartPhase -Phase "WaitPcStreaming" -DeadlineSeconds $PcStreamingWaitSeconds
            }
            elseif ($now -gt $script:PhaseDeadline) {
                Fail-StartAttempt -Reason "residual kiosk app would not exit" -Observation $Observation
            }
        }

        "WaitPcStreaming" {
            if (Test-ProcessRunning -Names $PcStreamingProcessNames) {
                # Launch SteamVR before presenting the headset assistant
                # (field finding 2026-12-22: waiting until WaitSteamVr
                # made cold-boot SteamVR launch slow and it opened with
                # its menu up). SteamVR first, streaming second.
                if ($StartSteamVrIfMissing -and -not $script:SteamVrStartTried -and
                    -not (Test-ProcessRunning -Names @($SteamVrProcessName))) {
                    $script:SteamVrStartTried = $true
                    [void](Start-SteamVrIfConfigured)
                }
                Set-StartPhase -Phase "Assistant" -DeadlineSeconds $AssistantWaitSeconds
            }
            else {
                if (-not $script:PcStreamingMissingLogged) {
                    Write-Log -Level WARN -Message "PC Business Streaming is not running (looked for: $($PcStreamingProcessNames -join ', ')). Waiting; its own logon task normally starts it."
                    $script:PcStreamingMissingLogged = $true
                }
                if ($StartPcStreamingIfMissing -and -not $script:PcStreamingStartTried) {
                    $script:PcStreamingStartTried = $true
                    [void](Start-PcStreamingIfConfigured)
                }
                if ($now -gt $script:PhaseDeadline) {
                    Fail-StartAttempt -Reason "PC Business Streaming did not start" -Observation $Observation
                }
            }
        }

        "Assistant" {
            $script:LastAssistantPid = Get-AssistantPid
            $steamVrRunning = Test-ProcessRunning -Names @($SteamVrProcessName)

            if ($script:UiPresentations -eq 0) {
                # Always present the assistant UI once per attempt, even
                # when SteamVR is still running from a previous session.
                # Field finding 2026-12-21 pod02-02: SteamVR running does
                # not mean the headset is streaming; after sleep the
                # student lands in Pico OS and must select Business
                # Streaming manually unless we present it. With Auto
                # Streaming enabled in the headset app, presenting the
                # UI is enough to reconnect hands-off.
                $script:LastUiPresentedAt = $now
                if (Start-AssistantUi) {
                    $script:UiPresentations++
                    Set-StartPhase -Phase "WaitSteamVr" -DeadlineSeconds $SteamVrWaitSeconds
                }
                elseif ($now -gt $script:PhaseDeadline) {
                    Fail-StartAttempt -Reason "could not present streaming assistant UI" -Observation $Observation
                }
                else {
                    $script:NextActionAt = $now.AddSeconds(5)
                }
            }
            elseif ($script:LastAssistantPid -and $script:UiPresentations -gt 0) {
                Set-StartPhase -Phase "WaitSteamVr" -DeadlineSeconds $SteamVrWaitSeconds
            }
            elseif ($script:UiPresentations -eq 0) {
                # Process alive but SteamVR down means not connected, and
                # the assistant UI may not be in front of the student.
                # Present it once per attempt. This is the case the .bat
                # missed: it only presented the UI when the process was dead.
                $script:LastUiPresentedAt = $now
                if (Start-AssistantUi) {
                    $script:UiPresentations++
                    if ($script:LastAssistantPid) {
                        Set-StartPhase -Phase "WaitSteamVr" -DeadlineSeconds $SteamVrWaitSeconds
                    }
                    else {
                        Set-StartPhase -Phase "Assistant" -DeadlineSeconds $AssistantWaitSeconds
                    }
                }
                elseif ($now -gt $script:PhaseDeadline) {
                    Fail-StartAttempt -Reason "could not present streaming assistant UI" -Observation $Observation
                }
                else {
                    # Throttle UI launch retries so a failing intent cannot
                    # spam the headset once per poll.
                    $script:NextActionAt = $now.AddSeconds(5)
                }
            }
            elseif ($now -gt $script:PhaseDeadline) {
                Fail-StartAttempt -Reason "streaming assistant process did not start" -Observation $Observation
            }
        }

        "WaitSteamVr" {
            if (Test-ProcessRunning -Names @($SteamVrProcessName)) {
                Write-Log -Message "SteamVR is running; settling ${SteamVrSettleSeconds}s before launching the kiosk app."
                Set-StartPhase -Phase "Settle" -DeadlineSeconds $SteamVrSettleSeconds
                return
            }

            $script:LastAssistantPid = Get-AssistantPid
            if (-not $script:LastAssistantPid -and $script:LastUiPresentedAt -and
                ($now - $script:LastUiPresentedAt).TotalSeconds -gt 10) {
                Write-Log -Level WARN -Message "Streaming assistant process disappeared while waiting for SteamVR; restarting assistant phase."
                $script:UiPresentations = 0
                $script:LastUiPresentedAt = $null
                Set-StartPhase -Phase "Assistant" -DeadlineSeconds $AssistantWaitSeconds
                return
            }

            if ($StartSteamVrIfMissing -and -not $script:SteamVrStartTried) {
                $script:SteamVrStartTried = $true
                [void](Start-SteamVrIfConfigured)
            }

            if ($now -gt $script:PhaseDeadline) {
                if ($script:UiPresentations -lt 3 -and $script:LastUiPresentedAt -and
                    ($now - $script:LastUiPresentedAt).TotalSeconds -gt 20) {
                    Write-Log -Level WARN -Message "SteamVR still not running; presenting streaming assistant UI again."
                    if (Start-AssistantUi) {
                        $script:UiPresentations++
                        $script:LastUiPresentedAt = $now
                    }
                    $script:PhaseDeadline = $now.AddSeconds(30)
                }
                else {
                    Fail-StartAttempt -Reason "SteamVR did not start within ${SteamVrWaitSeconds}s" -Observation $Observation
                }
            }
        }

        "Settle" {
            if (-not (Test-ProcessRunning -Names @($SteamVrProcessName))) {
                Write-Log -Level WARN -Message "SteamVR exited during settle; returning to SteamVR wait."
                Set-StartPhase -Phase "WaitSteamVr" -DeadlineSeconds $SteamVrWaitSeconds
            }
            elseif ($now -ge $script:PhaseDeadline) {
                Set-StartPhase -Phase "LaunchApp" -DeadlineSeconds $AppWaitSeconds
            }
        }

        "LaunchApp" {
            if (Test-ProcessRunning -Names @($AppProcessName)) {
                if (-not $script:AppLaunchAt) { $script:AppLaunchAt = $now }
                Set-StartPhase -Phase "VerifyApp" -DeadlineSeconds $AppWaitSeconds
            }
            elseif (Start-KioskApp) {
                $script:AppLaunchCount++
                $script:AppLaunchAt = $now
                Set-StartPhase -Phase "VerifyApp" -DeadlineSeconds $AppWaitSeconds
            }
            else {
                Fail-StartAttempt -Reason "kiosk app launch command failed" -Observation $Observation
            }
        }

        "VerifyApp" {
            $appRunning = Test-ProcessRunning -Names @($AppProcessName)
            $steamVrRunning = Test-ProcessRunning -Names @($SteamVrProcessName)
            $sinceLaunch = ($now - $script:AppLaunchAt).TotalSeconds

            if ($appRunning -and $steamVrRunning -and $sinceLaunch -ge 5) {
                $script:SessionStartedAt = $now
                $script:DegradedCycles = 0
                $script:AppExitTimes = @()
                $script:SteamVrMissingSince = $null
                if ($script:WakeDetectedAt) {
                    $elapsed = [Math]::Round(($now - $script:WakeDetectedAt).TotalSeconds)
                    Write-Log -Message "Session ready ${elapsed}s after wake was detected."
                    $script:WakeDetectedAt = $null
                }
                Set-State -NewState "Awake" -Reason "kiosk app and SteamVR verified running"
            }
            elseif ($appRunning -and -not $steamVrRunning -and $sinceLaunch -gt 10) {
                Stop-Processes -Names @($AppProcessName) -Reason "SteamVR lost during app launch" -GraceSeconds 3 | Out-Null
                Fail-StartAttempt -Reason "SteamVR exited during kiosk app launch" -Observation $Observation
            }
            elseif (-not $appRunning -and $sinceLaunch -gt 10) {
                if ($script:AppLaunchCount -lt 3) {
                    $backoff = 5 * $script:AppLaunchCount
                    Write-Log -Level WARN -Message "Kiosk app exited within 10s of launch (launch $($script:AppLaunchCount)/3); retrying in ${backoff}s."
                    $script:NextActionAt = $now.AddSeconds($backoff)
                    Set-StartPhase -Phase "LaunchApp" -DeadlineSeconds $AppWaitSeconds
                }
                else {
                    Fail-StartAttempt -Reason "kiosk app exited immediately after launch three times" -Observation $Observation
                }
            }
            elseif ($now -gt $script:PhaseDeadline) {
                Fail-StartAttempt -Reason "kiosk app did not verify within ${AppWaitSeconds}s" -Observation $Observation
            }
        }

        default {
            Write-Log -Level WARN -Message "Unknown start phase '$($script:StartPhase)'; restarting start sequence."
            Set-StartPhase -Phase "WaitPcStreaming" -DeadlineSeconds $PcStreamingWaitSeconds
        }
    }
}

function Invoke-AwakeWatchdogs {
    param($Observation)

    $now = Get-Date
    if ($script:LastWatchdogAt -and ($now - $script:LastWatchdogAt).TotalSeconds -lt 5) { return }
    $script:LastWatchdogAt = $now

    $appRunning = Test-ProcessRunning -Names @($AppProcessName)
    $steamVrRunning = Test-ProcessRunning -Names @($SteamVrProcessName)
    $pcStreamingRunning = Test-ProcessRunning -Names $PcStreamingProcessNames
    $script:LastAssistantPid = Get-AssistantPid

    if (-not $appRunning) {
        $script:AppExitTimes = @($script:AppExitTimes | Where-Object { $_ -gt $now.AddMinutes(-10) })
        $script:AppExitTimes += $now
        if ($script:AppExitTimes.Count -ge 3) {
            Enter-Degraded -Reason "kiosk app exited three times in 10 minutes (crash loop guard)" -Observation $Observation
            return
        }
        Write-Log -Level WARN -Message "Kiosk app is not running while headset is awake (exit $($script:AppExitTimes.Count)/3 in 10 minutes); relaunching."
        $script:WakeDetectedAt = $now
        if ($steamVrRunning) {
            Begin-Starting -Reason "kiosk app watchdog relaunch" -InitialPhase "LaunchApp"
        }
        else {
            Begin-Starting -Reason "kiosk app watchdog relaunch" -CleanSlate $false
        }
        return
    }

    if (-not $steamVrRunning) {
        if (-not $script:SteamVrMissingSince) {
            $script:SteamVrMissingSince = $now
            Write-Log -Level WARN -Message "SteamVR exited while kiosk app is running; allowing 10s grace for a SteamVR restart."
        }
        elseif (($now - $script:SteamVrMissingSince).TotalSeconds -gt 10) {
            Write-Log -Level WARN -Message "SteamVR still down after grace period; stopping kiosk app and restarting the start sequence."
            Stop-Processes -Names @($AppProcessName) -Reason "SteamVR lost during session" -GraceSeconds 3 | Out-Null
            $script:SteamVrMissingSince = $null
            $script:WakeDetectedAt = $now
            Begin-Starting -Reason "SteamVR watchdog recovery" -CleanSlate $false
            return
        }
    }
    else {
        $script:SteamVrMissingSince = $null
    }

    # Assistant and PC streaming loss during a live session is logged, not
    # acted on. The stream may still be healthy, and interrupting four
    # students who just connected to each other is worse than a stale PID.
    if (-not $script:LastAssistantPid) {
        if (-not $script:AssistantMissingLogged) {
            Write-Log -Level WARN -Message "Streaming assistant PID not found during live session; leaving session untouched."
            $script:AssistantMissingLogged = $true
        }
    }
    else {
        $script:AssistantMissingLogged = $false
    }

    if (-not $pcStreamingRunning) {
        if (-not $script:PcStreamingMissingAwakeLogged) {
            Write-Log -Level WARN -Message "PC Business Streaming process not found during live session; leaving session untouched."
            $script:PcStreamingMissingAwakeLogged = $true
        }
    }
    else {
        $script:PcStreamingMissingAwakeLogged = $false
    }
}

function Invoke-StateTick {
    param($Observation)

    if ($Observation.DeviceStatus -ne $script:LastDeviceStatus) {
        if ($Observation.DeviceStatus -eq "Ready") {
            Write-Log -Message "Headset ADB ready."
        }
        elseif ($Observation.DeviceStatus -eq "Unauthorized") {
            Write-Log -Level ERROR -Message "Headset is ADB unauthorized. Put the headset on and choose Always allow from this computer. Any live session is left untouched."
        }
        elseif ($Observation.Detail) {
            Write-Log -Level WARN -Message "Headset ADB status: $($Observation.DeviceStatus). $($Observation.Detail)"
        }
        $script:LastDeviceStatus = $Observation.DeviceStatus
    }

    switch ($script:State) {

        "Unknown" {
            if ($Observation.Value -eq "Awake") {
                $script:WakeCount++
                $script:SleepCount = 0
                if ($script:WakeCount -ge $WakeDebouncePolls) {
                    $appRunning = Test-ProcessRunning -Names @($AppProcessName)
                    $steamVrRunning = Test-ProcessRunning -Names @($SteamVrProcessName)
                    if (-not $script:StartupAdoptionChecked -and -not $CleanSlateOnStartup -and $appRunning -and $steamVrRunning) {
                        $script:StartupAdoptionChecked = $true
                        $script:SessionStartedAt = Get-Date
                        Set-State -NewState "Awake" -Reason "adopted existing healthy session after script restart"
                    }
                    else {
                        $script:StartupAdoptionChecked = $true
                        $script:WakeDetectedAt = Get-Date
                        Begin-Starting -Reason "headset awake from unknown state" -CleanSlate ($appRunning -or $CleanSlateOnStartup)
                    }
                }
            }
            elseif ($Observation.Value -eq "Asleep") {
                $script:SleepCount++
                $script:WakeCount = 0
                if ($script:SleepCount -ge $SleepDebouncePolls) {
                    Teardown-Session -Reason "headset asleep at startup"
                }
            }
            else {
                $script:WakeCount = 0
                $script:SleepCount = 0
            }
        }

        "Asleep" {
            if (-not $script:AsleepCleanupDone) {
                if (Test-ProcessRunning -Names @($AppProcessName)) {
                    Stop-KioskAppAndEdge -Reason "residual app while headset asleep"
                }
                $script:AsleepCleanupDone = $true
            }
            if ($Observation.Value -eq "Awake") {
                $script:WakeCount++
                if ($script:WakeCount -ge $WakeDebouncePolls) {
                    $script:WakeDetectedAt = Get-Date
                    $appRunning = Test-ProcessRunning -Names @($AppProcessName)
                    Begin-Starting -Reason "headset woke" -CleanSlate $appRunning
                }
            }
            else {
                $script:WakeCount = 0
            }
        }

        "Starting" {
            if ($Observation.Value -eq "Asleep") {
                $script:SleepCount++
                if ($script:SleepCount -ge $SleepDebouncePolls) {
                    Teardown-Session -Reason "headset went back to sleep during startup"
                }
            }
            elseif ($Observation.Value -eq "Awake") {
                $script:SleepCount = 0
                Invoke-StartingTick -Observation $Observation
            }
            else {
                # ADB outage pauses startup deadlines instead of burning
                # attempts against a headset we cannot see.
                if ($script:PhaseDeadline) {
                    $script:PhaseDeadline = $script:PhaseDeadline.AddSeconds($PollSeconds)
                }
            }
        }

        "Awake" {
            if ($Observation.Value -eq "Asleep") {
                $script:SleepCount = 1
                Set-State -NewState "SleepPending" -Reason "headset sleep observed, debouncing"
            }
            elseif ($Observation.Value -eq "Awake") {
                if ($script:UnknownSince -and ((Get-Date) - $script:UnknownSince).TotalSeconds -ge 20) {
                    # Long ADB outage during a session means the headset
                    # rebooted or was unplugged (field finding 2026-12-21
                    # pod02-02: HMD reboot mid-session left the student in
                    # Pico OS with PVR still running on the PC, and the
                    # engine never re-presented Business Streaming).
                    # Restart the start sequence with a clean slate.
                    $script:UnknownSince = $null
                    $script:WakeDetectedAt = Get-Date
                    Begin-Starting -Reason "headset returned after long ADB outage (reboot or replug)" -CleanSlate $true
                }
                else {
                    $script:UnknownSince = $null
                    Invoke-AwakeWatchdogs -Observation $Observation
                }
            }
            else {
                # Unknown observation during a session: preserve the session
                # for short outages. ADB is the control plane, not the
                # streaming plane. Long outages are handled on return.
                if (-not $script:UnknownSince) { $script:UnknownSince = Get-Date }
                if (((Get-Date) - $script:UnknownSince).TotalSeconds -ge $UnknownTeardownSeconds) {
                    # Headset powered off or unplugged for good (field
                    # finding 2026-12-21 pod02-02: power-off left PVR
                    # running and state Awake forever). Tear down so the
                    # next student starts clean. A reboot returns well
                    # inside this window and takes the restart path above.
                    $script:UnknownSince = $null
                    Teardown-Session -Reason "headset ADB gone ${UnknownTeardownSeconds}s (powered off or unplugged)"
                }
                else {
                    Write-Log -Level DEBUG -Message "ADB observation unknown during session; preserving session."
                }
            }
        }

        "SleepPending" {
            if ($Observation.Value -eq "Awake") {
                $script:SleepCount = 0
                Set-State -NewState "Awake" -Reason "sleep aborted, headset awake again"
            }
            elseif ($Observation.Value -eq "Asleep") {
                $script:SleepCount++
                if ($script:SleepCount -ge $SleepDebouncePolls) {
                    Teardown-Session -Reason "headset asleep"
                }
            }
            else {
                Write-Log -Level DEBUG -Message "ADB observation unknown during sleep debounce; pausing debounce."
            }
        }

        "Degraded" {
            if ($Observation.Value -eq "Asleep") {
                $script:SleepCount++
                if ($script:SleepCount -ge $SleepDebouncePolls) {
                    Teardown-Session -Reason "headset asleep while degraded"
                }
            }
            elseif ($Observation.Value -eq "Awake") {
                $script:SleepCount = 0
                if ($script:NextDegradedRetryAt -and (Get-Date) -ge $script:NextDegradedRetryAt) {
                    $script:WakeDetectedAt = Get-Date
                    $appRunning = Test-ProcessRunning -Names @($AppProcessName)
                    Begin-Starting -Reason "degraded retry timer" -CleanSlate $appRunning
                }
            }
            else {
                if ($script:NextDegradedRetryAt) {
                    $script:NextDegradedRetryAt = $script:NextDegradedRetryAt.AddSeconds($PollSeconds)
                }
            }
        }
    }
}

# -----------------------------
# Main
# -----------------------------

Initialize-Logging
Rotate-LogIfNeeded
$script:ResolvedAdbPath = Resolve-AdbPath

if ($Diagnose) {
    Show-Diagnosis
    return
}

$script:Mutex = $null
$script:MutexAcquired = $false

try {
    if (-not $DryRun) {
        # Task Scheduler IgnoreNew already prevents duplicate task instances,
        # but a manual launch beside the task would create two state
        # machines fighting over the same headset. The mutex closes that gap.
        $mutexUser = ($env:USERNAME -replace '[^A-Za-z0-9_.-]', '_')
        $mutexName = "Local\PCVR_Kiosk_Pico_PS_$mutexUser"
        $createdNew = $false
        $script:Mutex = New-Object System.Threading.Mutex($false, $mutexName, [ref]$createdNew)
        try {
            $script:MutexAcquired = $script:Mutex.WaitOne(0)
        }
        catch [System.Threading.AbandonedMutexException] {
            $script:MutexAcquired = $true
            Write-Log -Level WARN -Message "Recovered an abandoned kiosk mutex from a previous crashed instance."
        }
        if (-not $script:MutexAcquired) {
            Write-Log -Level WARN -Message "Another PCVR_Kiosk_Pico.ps1 instance is already running for this user; exiting."
            return
        }
    }

    Disable-ConsoleQuickEdit

    Write-Log -Message "Starting Pico kiosk engine v$script:Version on $StationName (PID $PID)."
    if ($script:ResolvedAdbPath) {
        Write-Log -Message "ADB: $script:ResolvedAdbPath"
    }
    else {
        Write-Log -Level ERROR -Message "ADB not found. Install platform-tools or pass -AdbPath. The engine will keep retrying observation."
    }
    Write-Log -Message "App: $AppProcessName via $AppPath"
    Write-Log -Message "Poll ${PollSeconds}s, wake debounce $WakeDebouncePolls polls, sleep debounce $SleepDebouncePolls polls, max start attempts $MaxStartAttempts."
    if ($DryRun) { Write-Log -Level WARN -Message "DryRun mode: no processes will be launched or stopped, and no mutating ADB commands will run." }
    if ($CleanSlateOnStartup) { Write-Log -Message "CleanSlateOnStartup is set: an existing session will not be adopted." }
    if ($AllowHeadsetReboot) { Write-Log -Level WARN -Message "AllowHeadsetReboot is set: headset reboot is enabled as last-resort recovery." }
    if ($script:LogFile) { Write-Log -Message "Log file: $script:LogFile" }
    if ($script:StatusFile) { Write-Log -Message "Status file: $script:StatusFile" }

    if ($StartupSettleSeconds -gt 0) {
        Write-Log -Message "Waiting ${StartupSettleSeconds}s for startup to settle."
        Start-Sleep -Seconds $StartupSettleSeconds
    }

    while ($true) {
        $observation = $null
        try {
            $observation = Get-HeadsetObservation
            Write-Log -Level DEBUG -Message "Observation=$($observation.Value) device=$($observation.DeviceStatus) wakefulness=$($observation.Wakefulness) state=$($script:State) phase=$($script:StartPhase)"
            Invoke-StateTick -Observation $observation
            if ($script:State -eq "Asleep" -or $script:State -eq "SleepPending") {
                Close-SteamVrInitDialog
            }
        }
        catch {
            # A transient ADB or process error must never kill the engine.
            # The next poll re-observes from scratch.
            Write-Log -Level ERROR -Message "State tick failed: $($_.Exception.Message)"
        }

        $now = Get-Date
        if (-not $script:LastHeartbeatAt -or ($now - $script:LastHeartbeatAt).TotalSeconds -ge 60) {
            $script:LastHeartbeatAt = $now
            $obsValue = "Unknown"
            $deviceStatus = "Unknown"
            if ($observation) {
                $obsValue = $observation.Value
                $deviceStatus = $observation.DeviceStatus
            }
            Write-Log -Message ("Heartbeat: state={0} phase={1} observation={2} device={3} assistantPid={4} pcStreaming={5} steamVr={6} kioskApp={7} battery={8}" -f `
                $script:State, $script:StartPhase, $obsValue, $deviceStatus, $script:LastAssistantPid, `
                (Test-ProcessRunning -Names $PcStreamingProcessNames), `
                (Test-ProcessRunning -Names @($SteamVrProcessName)), `
                (Test-ProcessRunning -Names @($AppProcessName)), `
                $script:BatteryLevel)
        }

        Publish-Status -Observation $observation
        Start-Sleep -Seconds $PollSeconds
    }
}
finally {
    if ($script:MutexAcquired -and $script:Mutex) {
        try { $script:Mutex.ReleaseMutex() } catch { }
    }
    if ($script:Mutex) { $script:Mutex.Dispose() }
}
