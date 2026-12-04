# iNode AutoKeepAlive for Windows PowerShell 5.1 and H3C iNode PC
[CmdletBinding()]
param([string]$ClientPath)

function Write-KeeperLog {
    param([string]$Message)

    $line = '[{0:yyyy-MM-dd HH:mm:ss}] {1}' -f (Get-Date), $Message
    Write-Host $line
    try {
        if ((Test-Path -LiteralPath $logFile) -and (Get-Item -LiteralPath $logFile).Length -ge 2MB) {
            Move-Item -LiteralPath $logFile -Destination "$logFile.1" -Force
        }
        Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
    } catch {
        Write-Warning 'Could not write the keeper log.'
    }
}

function Resolve-iNodePath {
    param([string]$ConfiguredPath)

    if ($ConfiguredPath) {
        $candidate = [Environment]::ExpandEnvironmentVariables($ConfiguredPath)
        if ($candidate -notmatch '^(?:[A-Za-z]:[\\/]|\\\\)' -or
            [IO.Path]::GetFileName($candidate) -ine 'iNodeClient.exe' -or
            -not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            throw 'ClientPath must point to an existing iNodeClient.exe using an absolute path.'
        }
        return (Get-Item -LiteralPath $candidate).FullName
    }

    foreach ($base in @(${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramFiles)) {
        if ($base) {
            $candidate = Join-Path $base 'iNode\iNode Client\iNodeClient.exe'
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                return (Get-Item -LiteralPath $candidate).FullName
            }
        }
    }
    throw 'iNodeClient.exe was not found. Set ClientPath in config.json or pass -ClientPath.'
}

function Enter-KeeperMutex {
    param([string]$Name)

    $mutex = [Threading.Mutex]::new($false, $Name)
    try {
        if ($mutex.WaitOne(0)) { return $mutex }
    } catch [Threading.AbandonedMutexException] {
        return $mutex
    } catch {
        $mutex.Dispose()
        throw
    }
    $mutex.Dispose()
}

function Exit-KeeperMutex {
    param([Threading.Mutex]$Mutex)

    try { $Mutex.ReleaseMutex() } finally { $Mutex.Dispose() }
}

function Get-WebProbe {
    param([uri]$Uri, [int]$ExpectedStatus, [string]$ExpectedBody)

    $request = [Net.WebRequest]::CreateHttp($Uri)
    $request.AllowAutoRedirect = $false
    $request.Timeout = 5000
    $request.ReadWriteTimeout = 5000

    $response = $null
    try {
        try {
            $response = $request.GetResponse()
        } catch [Net.WebException] {
            $probeError = $_.Exception
            if ($probeError -isnot [Net.WebException]) { $probeError = $probeError.InnerException }
            $response = $probeError.Response
            if (-not $response) {
                $errorStatus = [string]$probeError.Status
                if ($errorStatus -in @('NameResolutionFailure', 'ConnectFailure', 'Timeout', 'ReceiveFailure', 'SendFailure', 'ConnectionClosed')) {
                    return "Transport:$errorStatus"
                }
                return "Error:$errorStatus"
            }
        }

        $status = [int]$response.StatusCode
        if ($status -eq $ExpectedStatus) {
            if (-not $ExpectedBody) { return 'Expected' }
            $buffer = [char[]]::new(257)
            $reader = [IO.StreamReader]::new($response.GetResponseStream())
            try {
                $count = $reader.ReadBlock($buffer, 0, $buffer.Length)
                if ($count -lt $buffer.Length -and [string]::new($buffer, 0, $count).Trim() -ceq $ExpectedBody) {
                    return 'Expected'
                }
            } finally {
                $reader.Dispose()
            }
        }
        if ($status -eq 511) { return 'Portal:511' }
        if ($Uri.Scheme -eq 'http' -and (($status -ge 300 -and $status -lt 400) -or $status -eq 200)) {
            return "Portal:$status"
        }
        return "Unexpected:$status"
    } catch {
        return 'Error:Unknown'
    } finally {
        if ($response) { $response.Close() }
    }
}

function Get-PingProbe {
    param([string]$Target)

    $ping = [Net.NetworkInformation.Ping]::new()
    try {
        $reply = $ping.Send($Target, 1200)
        if ($reply.Status -eq 'Success') { return 'Reply' }
        return "NoReply:$($reply.Status)"
    } catch {
        return 'Error'
    } finally {
        $ping.Dispose()
    }
}

function Get-NetworkAssessment {
    param([string]$Https, [string]$Miui, [string]$Microsoft, [string]$PingAli, [string]$PingTencent)

    $web = @($Https, $Miui, $Microsoft)
    if ($Https -ne 'Expected' -and
        ($web -contains 'Portal:511' -or ($Miui -like 'Portal:*' -and $Microsoft -like 'Portal:*'))) {
        return 'PortalSuspected'
    }
    if ($web -contains 'Expected') { return 'InternetReachable' }

    $transportFailures = @($web | Where-Object { $_ -like 'Transport:*' }).Count
    if ($transportFailures -eq $web.Count) {
        if ($PingAli -like 'NoReply:*' -and $PingTencent -like 'NoReply:*') { return 'NetworkUnreachable' }
        if ($PingAli -eq 'Reply' -or $PingTencent -eq 'Reply') { return 'WebUnreachable' }
    }
    return 'ProbeFailure'
}

function Test-Network {
    $https = Get-WebProbe -Uri 'https://www.baidu.com/' -ExpectedStatus 200
    $miui = Get-WebProbe -Uri 'http://connect.rom.miui.com/generate_204' -ExpectedStatus 204
    $microsoft = Get-WebProbe -Uri 'http://www.msftconnecttest.com/connecttest.txt' -ExpectedStatus 200 -ExpectedBody 'Microsoft Connect Test'
    $ali = 'Skipped'
    $tencent = 'Skipped'
    if ('Expected' -notin @($https, $miui, $microsoft)) {
        $ali = Get-PingProbe -Target '223.5.5.5'
        $tencent = Get-PingProbe -Target '119.29.29.29'
    }

    $assessment = Get-NetworkAssessment $https $miui $microsoft $ali $tencent
    Write-KeeperLog "HTTPS=$https MIUI=$miui Microsoft=$microsoft ICMP-Ali=$ali ICMP-Tencent=$tencent Result=$assessment"
    return $assessment
}

function New-KeeperState {
    @{
        Failures = 0
        WebFailures = 0
        RestartTimes = @()
        ProtectedUntil = [datetime]::MinValue
        CooldownUntil = [datetime]::MinValue
    }
}

function Get-KeeperDecision {
    param([hashtable]$State, [string]$Assessment, [datetime]$Now)

    if ($Now -lt $State.ProtectedUntil) { return 'Protected' }
    if ($Now -lt $State.CooldownUntil) { return 'CoolingDown' }

    if ($Assessment -in @('InternetReachable', 'ProbeFailure', 'DesktopUnavailable')) {
        $hadFailures = $State.Failures -gt 0
        $State.Failures = $State.WebFailures = 0
        if ($hadFailures -and $Assessment -eq 'InternetReachable') { return 'Recovered' }
        return 'Observe'
    }

    $State.Failures++
    if ($Assessment -eq 'WebUnreachable') { $State.WebFailures++ }
    $required = 3
    if ($State.WebFailures -gt 0) { $required = 6 }
    if ($State.Failures -lt $required) { return 'Confirming' }

    $cutoff = $Now.AddMinutes(-10)
    $State.RestartTimes = @($State.RestartTimes | Where-Object { $_ -gt $cutoff })
    $State.Failures = $State.WebFailures = 0
    if ($State.RestartTimes.Count -ge 3) {
        $State.CooldownUntil = $Now.AddMinutes(5)
        return 'RateLimited'
    }
    $State.RestartTimes += $Now
    return 'Restart'
}

function Initialize-KeeperDesktop {
    Add-Type -AssemblyName System.Windows.Forms
    if ('KeeperWindowApi' -as [type]) { return }

    Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Runtime.InteropServices;

public static class KeeperWindowApi
{
    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool CloseDesktop(IntPtr desktop);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool GetUserObjectInformation(
        IntPtr handle, int index, StringBuilder value, uint bytes, out uint needed);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr window);

    [DllImport("user32.dll")]
    public static extern bool ShowWindowAsync(IntPtr window, int command);

    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr window);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);

    [DllImport("wtsapi32.dll", SetLastError = true)]
    private static extern bool WTSQuerySessionInformation(
        IntPtr server, int sessionId, int infoClass, out IntPtr buffer, out int bytes);

    [DllImport("wtsapi32.dll")]
    private static extern void WTSFreeMemory(IntPtr buffer);

    public static bool IsActiveSession(int sessionId)
    {
        IntPtr buffer;
        int bytes;
        if (!WTSQuerySessionInformation(IntPtr.Zero, sessionId, 8, out buffer, out bytes)) return false;
        try { return bytes >= 4 && Marshal.ReadInt32(buffer) == 0; }
        finally { WTSFreeMemory(buffer); }
    }

    public static bool IsDefaultInputDesktop()
    {
        IntPtr desktop = OpenInputDesktop(0, false, 0x0001);
        if (desktop == IntPtr.Zero) return false;
        try
        {
            var name = new StringBuilder(256);
            uint needed;
            return GetUserObjectInformation(desktop, 2, name, 512, out needed) &&
                String.Equals(name.ToString(), "Default", StringComparison.OrdinalIgnoreCase);
        }
        finally { CloseDesktop(desktop); }
    }
}
"@
}

function Test-KeeperDesktop {
    if ($sessionId -eq 0 -or -not [Environment]::UserInteractive) { return $false }
    return [KeeperWindowApi]::IsActiveSession($sessionId) -and [KeeperWindowApi]::IsDefaultInputDesktop()
}

function Get-iNodeProcess {
    foreach ($process in Get-Process -Name 'iNodeClient' -ErrorAction SilentlyContinue) {
        try {
            if ($process.SessionId -eq $sessionId -and $process.Path -ieq $iNodePath) {
                $process
                continue
            }
        } catch {
            # An inaccessible or exited process cannot be verified.
        }
        $process.Dispose()
    }
}

function Stop-iNode {
    foreach ($process in Get-iNodeProcess) {
        try {
            # Resolve the process handle before stopping so an exited PID cannot be reused.
            if (-not $process.HasExited) {
                $process.Kill()
                if (-not $process.WaitForExit(5000)) { throw 'Client exit timed out.' }
            }
            Write-KeeperLog 'Stopped the iNode client in this session.'
        } finally {
            $process.Dispose()
        }
    }
}

function Start-iNodeAndConnect {
    # Relaunch even if the desktop locked after the caller stopped the client.
    Start-Process -FilePath $iNodePath -WorkingDirectory (Split-Path -Parent $iNodePath) -ErrorAction Stop
    Write-KeeperLog 'Started the iNode client.'
    Start-Sleep -Seconds 15

    if (-not (Test-KeeperDesktop)) {
        Write-KeeperLog 'Skipped connection attempt because the desktop is unavailable.'
        return
    }

    if ((Test-Network) -eq 'InternetReachable') {
        Write-KeeperLog 'Internet probe responded after restart.'
        return
    }

    for ($attempt = 0; $attempt -lt 10; $attempt++) {
        if (-not (Test-KeeperDesktop)) { break }

        $processes = @(Get-iNodeProcess)
        try {
            foreach ($process in $processes) {
                $window = $process.MainWindowHandle
                if ($window -eq [IntPtr]::Zero -or -not [KeeperWindowApi]::IsWindowVisible($window)) { continue }

                [KeeperWindowApi]::ShowWindowAsync($window, 9) | Out-Null
                [KeeperWindowApi]::SetForegroundWindow($window) | Out-Null
                Start-Sleep -Milliseconds 700

                [uint32]$windowProcessId = 0
                [KeeperWindowApi]::GetWindowThreadProcessId($window, [ref]$windowProcessId) | Out-Null
                if ($windowProcessId -eq $process.Id -and (Test-KeeperDesktop) -and
                    [KeeperWindowApi]::GetForegroundWindow() -eq $window) {
                    [Windows.Forms.SendKeys]::SendWait('{ENTER}')
                    Write-KeeperLog 'Sent Enter while the verified iNode window was in the foreground.'
                    return
                }
            }
        } finally {
            foreach ($process in $processes) { $process.Dispose() }
        }
        Start-Sleep -Seconds 2
    }
    Write-KeeperLog 'Skipped Enter because the iNode foreground window could not be verified.'
}

function Start-Keeper {
    param([string]$ConfiguredPath)

    $ErrorActionPreference = 'Stop'
    $sessionId = (Get-Process -Id $PID).SessionId
    if ($sessionId -eq 0 -or -not [Environment]::UserInteractive) {
        throw 'Run iNodeKeeper in a signed-in interactive Windows session.'
    }

    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $mutex = Enter-KeeperMutex "Global\iNodeKeeper-Monitor-$sid"
    if ($null -eq $mutex) {
        Write-Host 'iNodeKeeper is already running for this user.'
        return
    }
    try {
        $logDir = Join-Path $env:USERPROFILE 'iNodeKeeper'
        $logFile = Join-Path $logDir 'keeper_log.txt'
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        $configFile = Join-Path $logDir 'config.json'
        if (-not $ConfiguredPath -and (Test-Path -LiteralPath $configFile -PathType Leaf)) {
            $ConfiguredPath = (Get-Content -LiteralPath $configFile -Raw -Encoding UTF8 | ConvertFrom-Json).ClientPath
        }
        $iNodePath = Resolve-iNodePath $ConfiguredPath
        Initialize-KeeperDesktop

        Write-KeeperLog 'iNodeKeeper started. Interval=15s, restart protection=90s, rate limit=3/10min, cooldown=5min.'
        $state = New-KeeperState
        while ($true) {
            $assessment = Test-Network
            if (-not (Test-KeeperDesktop)) { $assessment = 'DesktopUnavailable' }
            $decision = Get-KeeperDecision $state $assessment ([datetime]::UtcNow)
            if ($decision -ne 'Observe' -or $assessment -eq 'DesktopUnavailable') {
                Write-KeeperLog "Decision=$decision Assessment=$assessment Confirmations=$($state.Failures)"
            }
            if ($decision -eq 'Restart') {
                try {
                    if (Test-KeeperDesktop) {
                        Stop-iNode
                        Start-Sleep -Seconds 3
                        Start-iNodeAndConnect
                    }
                } catch {
                    Write-KeeperLog 'iNode restart or connection attempt failed. Check the client and user permissions.'
                } finally {
                    $state.ProtectedUntil = [datetime]::UtcNow.AddSeconds(90)
                }
            }
            Start-Sleep -Seconds 15
        }
    } catch {
        if ($logFile) { Write-KeeperLog 'Keeper stopped due to a startup or runtime error.' }
        throw
    } finally {
        Exit-KeeperMutex $mutex
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Start-Keeper -ConfiguredPath $ClientPath
}
