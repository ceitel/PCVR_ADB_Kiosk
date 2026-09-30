<#
    Perspectus VR Lab – Transition-Based Kiosk Automation
    Author: Chad Eitel | GPL-3.0
    Version: 3.3.0 (Three-State Engine + Debounce + Lightweight Polling + Clean-Slate Wake)
#>

[CmdletBinding()]
param(
    [switch]$Skip6DoFCheck
)

# Add this snippet to the top of your script file
$Kernel32 = Add-Type -MemberDefinition @"
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr GetStdHandle(int nStdHandle);
"@ -Name "Kernel32Utils" -Namespace "Win32" -PassThru

# Get the standard input handle (-10)
$hConsole = $Kernel32::GetStdHandle(-10)
$mode = 0

# Retrieve current mode and strip out QuickEdit Mode (0x0040)
if ($Kernel32::GetConsoleMode($hConsole, [ref]$mode)) {
    $mode = $mode -band -not 0x0040 # Disable QuickEdit
    $mode = $mode -bor 0x0080        # Ensure Extended flags are active
    [void]$Kernel32::SetConsoleMode($hConsole, $mode)
}

# -----------------------------
# Variables
# -----------------------------

$adbPath   = "C:\Users\Public\Documents\Perspectus\platform-tools\adb.exe"
$appProc   = "bv"
$edgeProc  = "msedge"
$appPath   = "shell:appsfolder\Perspectus.VR.edu.release_5r2c0dmngbwzj!PerspectusViewer"

# Determine Meta Link process name
if (Test-Path "C:\Program Files\Meta Horizon\Support\oculus-client\Client.exe") {
    $metaLinkProc = "Client"
}
elseif (Test-Path "C:\Program Files\Oculus\Support\oculus-client\Client.exe") {
    $metaLinkProc = "Client"
}
else {
    $metaLinkProc = "OculusClient"
}

$lastState        = "Unknown"
$awakeTimestamp   = $null
$metaLinkMinimized = $true   # no minimize pending until a wake transition starts one

# Debounce variables
$asleepDebounceCounter    = 0
$asleepDebounceThreshold  = 10   # 10 polls = 10 seconds

#heartbeat Variables
$heartbeatCounter = 0
$heartbeatPrintInterval = 10   # seconds

# Streaming recovery variables
$streamingFailureCounter = 0
$streamingFailureThreshold = 3


# -----------------------------
# Helper Functions
# -----------------------------

# One-time P/Invoke declaration. Re-adding this type on every wake cycle
# throws ("type already exists"), which used to silently abort minimizing
# on every wake after the first, so guard it.
if (-not ("Win32ShowWindow" -as [type])) {
    Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public class Win32ShowWindow {
    public struct WindowInfo {
        public IntPtr HWnd;
        public string Title;
    }

    public static List<WindowInfo> GetWindowsForProcess(int processId) {
        List<WindowInfo> results = new List<WindowInfo>();

        EnumWindows(new EnumWindowsProc((hWnd, lParam) => {
            if (!IsWindowVisible(hWnd)) {
                return true;
            }

            uint pid = 0;
            GetWindowThreadProcessId(hWnd, out pid);
            if (pid != processId) {
                return true;
            }

            int textLength = GetWindowTextLength(hWnd);
            if (textLength <= 0) {
                return true;
            }

            StringBuilder titleBuilder = new StringBuilder(textLength + 1);
            GetWindowText(hWnd, titleBuilder, titleBuilder.Capacity);
            string title = titleBuilder.ToString();

            if (!string.IsNullOrWhiteSpace(title)) {
                results.Add(new WindowInfo { HWnd = hWnd, Title = title });
            }

            return true;
        }), IntPtr.Zero);

        return results;
    }

    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern int GetWindowTextLength(IntPtr hWnd);

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMax);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
}
"@
}

$SW_MINIMIZE = 6

function Get-MetaLinkCandidateWindows {
    param([int]$ProcessId)

    $candidates = New-Object System.Collections.Generic.List[object]
    foreach ($info in [Win32ShowWindow]::GetWindowsForProcess($ProcessId)) {
        $candidates.Add([pscustomobject]@{
            HWnd = $info.HWnd
            Title = $info.Title
            Visible = $true
        })
    }

    return $candidates
}

# Attempts one minimize pass using only the actual Meta Horizon Link window,
# not the transient loading splash that sometimes appears first.
function Minimize-MetaLinkWindow {
    $procs = Get-Process -Name $metaLinkProc -ErrorAction SilentlyContinue
    if (-not $procs) {
        Write-Host "[$(TS)] Meta Link not running; no window candidate to minimize."
        return $false
    }

    $debugCandidates = @()
    foreach ($p in $procs) {
        if ($p.Id -le 0) { continue }
        $candidates = Get-MetaLinkCandidateWindows -ProcessId $p.Id
        $debugCandidates += $candidates

        $target = $candidates |
            Where-Object { $_.Title -match 'Meta Horizon Link' } |
            Sort-Object { $_.Title.Length } -Descending |
            Select-Object -First 1

        if ($target) {
            Write-Host "[$(TS)] Meta Link window candidate selected: '$($target.Title)' hwnd=$($target.HWnd)"
            [Win32ShowWindow]::ShowWindowAsync($target.HWnd, $SW_MINIMIZE) | Out-Null
            return $true
        }
    }

    if ($debugCandidates.Count -gt 0) {
        $titles = ($debugCandidates | Select-Object -ExpandProperty Title) -join '; '
        Write-Host "[$(TS)] Meta Link windows observed, but none matched 'Meta Horizon Link': $titles"
    }
    else {
        Write-Host "[$(TS)] Meta Link process exists but no visible window titles were discovered yet."
    }

    return $false
}

# Polls until the real Meta Horizon Link app window appears. We intentionally
# do not minimize the first visible splash/loading window because it may be a
# transient boot UI that disappears briefly after the real app window appears.
function Wait-And-MinimizeMetaLink {
    param([int]$TimeoutSec = 30)

    $start = Get-Date
    while (((Get-Date) - $start).TotalSeconds -lt $TimeoutSec) {
        if (Minimize-MetaLinkWindow) {
            Write-Host "[$(TS)] Meta Link window minimized."
            return $true
        }
        Start-Sleep -Milliseconds 500
    }
    Write-Host "[$(TS)] TIMEOUT waiting for Meta Horizon Link window to become available for minimize."
    return $false
}

function TS { (Get-Date).ToString("yyyy-MM-dd HH:mm:ss") }

function ADB($command) {
    $parts = $command -split ' '
    $null = & $adbPath $parts 2>$null
}

function ADBOut($command) {
    $parts = $command -split ' '
    & $adbPath $parts 2>$null
}

function ForceHeadsetToSleep {
    Write-Host "[$(TS)] Forcing headset to sleep..."
    ADB "shell input keyevent KEYCODE_SLEEP"
    Start-Sleep -Seconds 1
}

function IsRunning($proc) {
    $p = Get-Process -Name $proc -ErrorAction SilentlyContinue
    return ($p.Count -gt 0)
}

function KillIfRunning($proc) {
    if (IsRunning $proc) {
        Stop-Process -Name $proc -Force -ErrorAction SilentlyContinue
    }
}

function WaitUntil($label, $condition, $timeoutSec) {
    $start = Get-Date
    while (-not (& $condition)) {
        if ((Get-Date) - $start -gt (New-TimeSpan -Seconds $timeoutSec)) {
            Write-Host "[$(TS)] TIMEOUT waiting for $label"
            return $false
        }
        Start-Sleep -Seconds 1
    }
    Write-Host "[$(TS)] $label ready"
    return $true
}

# NEW: wait until a process is not running
function WaitUntilNotRunning($proc, $timeoutSec) {
    $start = Get-Date
    while (IsRunning $proc) {
        if ((Get-Date) - $start -gt (New-TimeSpan -Seconds $timeoutSec)) {
            Write-Host "[$(TS)] TIMEOUT waiting for $proc to exit"
            return $false
        }
        Start-Sleep -Seconds 1
    }
    return $true
}

# NEW: hard-kill the entire PCVR stack
function HardKillMetaStack {
    Write-Host "[$(TS)] Hard-killing PCVR stack..."

    # PCVR app
    KillIfRunning $appProc

    # Edge
    KillIfRunning $edgeProc

    # XRStreamingClient
    ADB "shell am force-stop com.oculus.xrstreamingclient"

    # Meta Link runtime (soft then hard)
    if (IsRunning $metaLinkProc) {
        Stop-Process -Name $metaLinkProc -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2

        if (IsRunning $metaLinkProc) {
            $p = Get-Process -Name $metaLinkProc -ErrorAction SilentlyContinue
            if ($p) {
                Write-Host "[$(TS)] Meta Link still alive, using taskkill /F..."
                & taskkill /F /PID $($p.Id) 2>$null
            }
        }
    }
}

function RecoverHeadsetStack {
    Write-Host "[$(TS)] Streaming client repeatedly failed; rebooting the headset and tearing down the PCVR stack."

    # Reset the state machine so the next cycle starts from a clean, unknown baseline.
    $script:lastState = "Unknown"
    $script:awakeTimestamp = $null
    $script:metaLinkMinimized = $true
    $script:streamingFailureCounter = 0

    # Use the headset reboot as a clean recover action when the runtime is unhealthy.
    ADB "reboot"

    # Give the headset time to come back before waiting for the next cycle.
    Start-Sleep -Seconds 20
    return $false
}

# -----------------------------
# Lightweight Sleep/Wake Detection
# -----------------------------

function GetHMDState {
    # MUCH lighter than dumpsys power
    $state = ADBOut "shell dumpsys deviceidle" | Select-String "mScreenOn"
    if ($state -match "true") { return "Awake" }
    return "Asleep"
}

# -----------------------------
# Canonical Start Functions
# -----------------------------

function StartStreamingClient {
    if (-not (ADBOut "shell pidof com.oculus.xrstreamingclient")) {
        ADB "shell am start -S com.oculus.xrstreamingclient/.MainActivity"
        if (-not (WaitUntil "Streaming Client PID" { ADBOut "shell pidof com.oculus.xrstreamingclient" } 30)) {
            return $false
        }
        return $true
    }
    return $true
}

function StartStreamingClientWithRecovery {
    $maxAttempts = 3
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        if (StartStreamingClient) {
            return $true
        }

        Write-Host "[$(TS)] Attempt ${attempt}/${maxAttempts}: streaming client startup failed."
        if ($attempt -lt $maxAttempts) {
            Start-Sleep -Seconds 3
            continue
        }

        RecoverHeadsetStack
        return $false
    }
    return $false
}

function StartMetaLinkRuntime {
    if (-not (IsRunning $metaLinkProc)) {
        if (-not (WaitUntil "Meta Link PC runtime" { IsRunning $metaLinkProc } 60)) {
            return $false
        }
        return $true
    }
    return $true
}

function EnsureStreamingClientReady {
    $streamingPid = ADBOut "shell pidof com.oculus.xrstreamingclient"
    if (-not $streamingPid) {
        Write-Host "[$(TS)] Streaming client PID missing; kiosk launch blocked."
        return $false
    }
    return $true
}

function StartKioskApp {
    if (-not (EnsureStreamingClientReady)) {
        return $false
    }

    Start-Process $appPath
    if (WaitUntil "Kiosk app process" { IsRunning $appProc } 30) {
        return $true
    }
    return $false
}

function StartKioskAppWithRetry {
    for ($i = 1; $i -le 3; $i++) {
        if (StartKioskApp) { return $true }
        if (-not (EnsureStreamingClientReady)) {
            Write-Host "[$(TS)] Kiosk retry aborted because streaming client PID is still missing."
            return $false
        }
        Start-Sleep -Seconds 3
    }
    return $false
}

# -----------------------------
# Transition Handlers
# -----------------------------

function OnTransition-AsleepToAwake {
    Write-Host "[$(TS)] === Transition: ASLEEP -> AWAKE ==="

    $script:metaLinkMinimized = $false

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        Write-Host "[$(TS)] Wake startup attempt $attempt/3"

        # Gate wake on a clean slate: no residual processes from previous session
        if (IsRunning $appProc -or IsRunning $metaLinkProc) {
            Write-Host "[$(TS)] Residual processes detected on wake, hard-killing..."
            HardKillMetaStack
            WaitUntilNotRunning $appProc 30 | Out-Null
            WaitUntilNotRunning $metaLinkProc 30 | Out-Null
        }

        $awakeTimestamp = Get-Date

        if (-not (StartStreamingClientWithRecovery)) {
            Write-Host "[$(TS)] Attempt ${attempt}: streaming client failed to start after recovery; retrying wake startup sequence."
            if ($attempt -lt 3) { Start-Sleep -Seconds 5 }
            continue
        }
		
        Start-Sleep -Seconds 1

        if (-not (IsRunning $appProc)) {

            if ($Skip6DoFCheck) {
                Write-Host "[$(TS)] --Skip6DoFCheck set; assuming 6DOF is ready and proceeding without the 10s validation window."
            }
            else {
                $ready = $false
                $start = Get-Date

                Write-Host "[$(TS)] Checking for 6DOF tracking (10s window)..."

                while (((Get-Date) - $start).TotalSeconds -lt 10) {

                    # Pull tracking dump safely
                    $dump = ADBOut "shell dumpsys tracking"

                    if ($dump | Select-String 'Tracking Level: 6DOF') {
                        Write-Host "[$(TS)] 6DOF found. Starting kiosk app..."
                        $ready = $true
                        break
                    }

                    Start-Sleep -Seconds 2
                }

                if (-not $ready) {
                    Write-Host "[$(TS)] 6DOF not detected within timeout. Proceeding anyway..."
                }
            }
			
			# NEW: small delay to allow streaming client/OpenXR to settle before launching PVR
			Write-Host "[$(TS)] Pausing 5s to allow streaming client/OpenXR to settle before launching kiosk app..."
			Start-Sleep -Seconds 5

            if (-not (StartKioskAppWithRetry)) {
                Write-Host "[$(TS)] Attempt ${attempt}: kiosk app failed to start; retrying wake startup sequence."
                if ($attempt -lt 3) { Start-Sleep -Seconds 5 }
                continue
            }
        }

        Write-Host "[$(TS)] Waiting for Meta Link window to appear so it can be minimized..."
        $script:metaLinkMinimized = Wait-And-MinimizeMetaLink -TimeoutSec 30
        if (-not $script:metaLinkMinimized) {
            Write-Host "[$(TS)] Meta Link window not available yet; watchdog will keep retrying."
        }
        Write-Host "[$(TS)] === Awake startup sequence complete ==="
        return
    }

    Write-Host "[$(TS)] Wake startup sequence failed after 3 attempts; leaving system in current state."
}

function OnTransition-AwakeToAsleep {
    Write-Host "[$(TS)] === Transition: AWAKE -> ASLEEP ==="

    # Use hard-kill to ensure the stack is truly dead before sleep completes
    HardKillMetaStack

    $ok = $true
    $ok = $ok -and (WaitUntilNotRunning $appProc 30)
    $ok = $ok -and (WaitUntilNotRunning $metaLinkProc 30)

    if (-not $ok) {
        Write-Host "[$(TS)] WARNING: stack did not fully exit before sleep"
    }

    Write-Host "[$(TS)] === Sleep shutdown sequence complete ==="
}

# -----------------------------
# Watchdogs
# -----------------------------

function KioskWatchdog {
    param([string]$currentState)
    if ($currentState -ne "Awake") { return }

    if ($awakeTimestamp -ne $null -and ((Get-Date) - $awakeTimestamp).TotalSeconds -lt 5) {
        return
    }

    if (-not (IsRunning $appProc)) {
        if (-not (EnsureStreamingClientReady)) {
            Write-Host "[$(TS)] Kiosk watchdog skipped launch because streaming client PID is missing."
            return
        }

        StartKioskAppWithRetry | Out-Null
    }
}

function StreamingClientWatchdog {
    param([string]$currentState)
    if ($currentState -ne "Awake") { return }

    $streamingPid = ADBOut "shell pidof com.oculus.xrstreamingclient"
    if ($streamingPid) {
        $script:streamingFailureCounter = 0
        return
    }

    $script:streamingFailureCounter++
    Write-Host "[$(TS)] Streaming client PID missing; consecutive failures=$($script:streamingFailureCounter)/$($script:streamingFailureThreshold)"

    if ($script:streamingFailureCounter -ge $script:streamingFailureThreshold) {
        Write-Host "[$(TS)] Streaming client watchdog hit recovery threshold; rebooting headset."
        RecoverHeadsetStack | Out-Null
        $script:streamingFailureCounter = 0
    }
    else {
        StartStreamingClient | Out-Null
    }
}

function MetaLinkWatchdog {
    param([string]$currentState)
    if ($currentState -ne "Awake") { return }

    if (-not (IsRunning $metaLinkProc)) {
        StartMetaLinkRuntime | Out-Null
    }
}

# Catches the case where the Meta Link window appears later than the
# initial poll timeout in OnTransition-AsleepToAwake allows for.
function MetaLinkMinimizeWatchdog {
    param([string]$currentState)
    if ($currentState -ne "Awake") { return }
    if ($script:metaLinkMinimized) { return }

    if (Minimize-MetaLinkWindow) {
        Write-Host "[$(TS)] Meta Link window minimized (watchdog)."
        $script:metaLinkMinimized = $true
    }
}

function Heartbeat {
    param([string]$currentState, [string]$lastState)

    if ($heartbeatCounter % $heartbeatPrintInterval -ne 0) {
        return
    }

    $kioskRunning     = IsRunning $appProc
    $metaLinkRunning  = IsRunning $metaLinkProc
    $streamingPid     = ADBOut "shell pidof com.oculus.xrstreamingclient"

    Write-Host "[$(TS)] Heartbeat: state=$currentState, engine=$lastState, kioskRunning=$kioskRunning, metaLinkRunning=$metaLinkRunning, streamingPid=$streamingPid"
}

# -----------------------------
# Main Loop (Three-State Engine)
# -----------------------------

Write-Host "[$(TS)] Starting transition-based kiosk engine..."

Write-Host "[$(TS)] Hard-killing stack  on startup to enter base-state..."
HardKillMetaStack
Start-Sleep -Seconds 2
ForceHeadsetToSleep
Start-Sleep -Seconds 2
$lastState = "SleepPending"

while ($true) {

    $currentState = GetHMDState

    switch ($lastState) {

        # -----------------------------------------
        # STATE: Awake
        # -----------------------------------------
        "Awake" {
            if ($currentState -eq "Asleep") {
                Write-Host "[$(TS)] Transition: Awake -> SleepPending"
                $lastState = "SleepPending"
                $asleepDebounceCounter = 1
            }
        }

        # -----------------------------------------
        # STATE: SleepPending
        # -----------------------------------------
        "SleepPending" {

            if ($currentState -eq "Awake") {
                Write-Host "[$(TS)] Sleep aborted, returning to Awake"
                $lastState = "Awake"
                $asleepDebounceCounter = 0
            }
            else {
                $asleepDebounceCounter++

                if ($asleepDebounceCounter -ge $asleepDebounceThreshold) {
                    Write-Host "[$(TS)] Sleep stable, transitioning SleepPending -> Asleep"
                    OnTransition-AwakeToAsleep
                    $lastState = "Asleep"
                    $asleepDebounceCounter = 0
                }
            }
        }

        # -----------------------------------------
        # STATE: Asleep
        # -----------------------------------------
        "Asleep" {
            if ($currentState -eq "Awake") {
                Write-Host "[$(TS)] Transition: Asleep -> Awake"
                $awakeTimestamp = Get-Date
                OnTransition-AsleepToAwake
                $lastState = "Awake"
            }
        }
        
        # -----------------------------------------
        # STATE: Unknown
        # -----------------------------------------
        "Unknown" {
            if ($currentState -eq "Awake") {
                Write-Host "[$(TS)] Transition: Unknown -> Awake; Hard-killing stack to enter base-state..."

                # Use hard-kill to ensure the stack is truly dead before sleep completes
                HardKillMetaStack

                $lastState = "SleepPending"
                $asleepDebounceCounter = 1
            }
            elseif ($currentState -eq "Asleep") {
                Write-Host "[$(TS)] Transition: Unknown -> SleepPending"
                $lastState = "SleepPending"
                $asleepDebounceCounter = 1
            }
        }
    }
    
    $heartbeatCounter++
    Heartbeat -currentState $currentState -lastState $lastState

    # -------------------------
    # Watchdogs (Awake only)
    # -------------------------

    if ($lastState -eq "Awake") {
        KioskWatchdog -currentState $currentState
        StreamingClientWatchdog -currentState $currentState
        MetaLinkWatchdog -currentState $currentState
        MetaLinkMinimizeWatchdog -currentState $currentState
    }

    Start-Sleep -Seconds 1
}
```