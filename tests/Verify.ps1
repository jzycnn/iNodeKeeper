[CmdletBinding()]
param([string]$MutexProbe)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'AutoKeepAlive.ps1')
if ($MutexProbe) {
    $contender = Enter-KeeperMutex $MutexProbe
    if ($null -eq $contender) { exit 0 }
    Exit-KeeperMutex $contender
    exit 1
}
. (Join-Path $root 'Manage-iNodeKeeper.ps1')

function Assert-Equal {
    param($Actual, $Expected, [string]$Context)
    if ($Actual -cne $Expected) { throw "$Context - expected [$Expected], got [$Actual]" }
}

Assert-Equal $PSVersionTable.PSEdition 'Desktop' 'PowerShell edition'
Assert-Equal $PSVersionTable.PSVersion.ToString(2) '5.1' 'PowerShell version'
foreach ($path in @('AutoKeepAlive.ps1', 'Manage-iNodeKeeper.ps1', 'tests/Verify.ps1', 'Build-Release.ps1')) {
    $tokens = $parseErrors = $null
    $null = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root $path), [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count) { throw ($parseErrors | Out-String) }
}
foreach ($name in @('Install.cmd', 'Uninstall.cmd')) {
    $bytes = [IO.File]::ReadAllBytes((Join-Path $root $name))
    if ($bytes | Where-Object { $_ -gt 127 }) { throw "$name must be ASCII." }
    $content = [Text.Encoding]::ASCII.GetString($bytes)
    if ($content -match '(?<!\r)\n|\r(?!\n)' -or -not $content.EndsWith("`r`n")) {
        throw "$name must use CRLF for every line."
    }
}
Initialize-KeeperDesktop
Write-Host 'PASS: PowerShell 5.1 parsing, Win32 interop compilation, ASCII and CRLF'

$transport = 'Transport:Timeout'
$miss = 'NoReply:TimedOut'
Assert-Equal (Get-NetworkAssessment 'Expected' 'Portal:302' 'Portal:200' 'Skipped' 'Skipped') 'InternetReachable' 'Valid HTTPS'
Assert-Equal (Get-NetworkAssessment $transport 'Expected' 'Unexpected:403' 'Skipped' 'Skipped') 'InternetReachable' 'Independent HTTP success'
Assert-Equal (Get-NetworkAssessment $transport 'Portal:302' 'Portal:200' 'Reply' 'Reply') 'PortalSuspected' 'Corroborated portal indications'
Assert-Equal (Get-NetworkAssessment $transport 'Portal:511' $transport 'Reply' 'Reply') 'PortalSuspected' 'Explicit portal status'
Assert-Equal (Get-NetworkAssessment $transport 'Portal:302' $transport $miss $miss) 'ProbeFailure' 'Uncorroborated redirect'
Assert-Equal (Get-NetworkAssessment $transport $transport $transport $miss $miss) 'NetworkUnreachable' 'Transport and ICMP failures'
Assert-Equal (Get-NetworkAssessment $transport $transport $transport 'Reply' $miss) 'WebUnreachable' 'ICMP cannot clear failed web probes'
Assert-Equal (Get-NetworkAssessment $transport $transport $transport 'Error' $miss) 'ProbeFailure' 'Incomplete ICMP evidence'
Assert-Equal (Get-NetworkAssessment 'Error:TrustFailure' 'Unexpected:403' $transport 'Reply' 'Reply') 'ProbeFailure' 'TLS and endpoint errors'

$server = Start-Job -ScriptBlock {
    $ErrorActionPreference = 'Stop'
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $listener.LocalEndpoint.Port
    try {
        $responses = @(
            @{ Status = '204 No Content'; Body = '' }
            @{ Status = '302 Found'; Headers = "Location: /portal`r`n"; Body = '' }
            @{ Status = '511 Network Authentication Required'; Body = '' }
            @{ Status = '200 OK'; Body = 'Microsoft Connect Test' }
            @{ Status = '200 OK'; Body = 'Sign in to connect' }
        )
        foreach ($reply in $responses) {
            $client = $listener.AcceptTcpClient()
            try {
                $stream = $client.GetStream()
                $reader = [IO.StreamReader]::new($stream)
                do { $line = $reader.ReadLine() } while ($line)
                $wire = "HTTP/1.1 $($reply.Status)`r`n$($reply.Headers)Content-Length: $($reply.Body.Length)`r`nConnection: close`r`n`r`n$($reply.Body)"
                $bytes = [Text.Encoding]::ASCII.GetBytes($wire)
                $stream.Write($bytes, 0, $bytes.Length)
            } finally {
                $client.Dispose()
            }
        }
    } finally {
        $listener.Stop()
    }
}
try {
    $port = $null
    for ($wait = 0; $wait -lt 50 -and -not $port; $wait++) {
        $port = Receive-Job $server
        if (-not $port) { Start-Sleep -Milliseconds 200 }
    }
    if (-not $port) { throw 'Loopback HTTP test server did not start.' }
    $url = "http://127.0.0.1:$port/"
    Assert-Equal (Get-WebProbe $url 204) 'Expected' 'HTTP 204'
    Assert-Equal (Get-WebProbe $url 204) 'Portal:302' 'HTTP 302 without following redirect'
    Assert-Equal (Get-WebProbe $url 204) 'Portal:511' 'HTTP 511'
    Assert-Equal (Get-WebProbe $url 200 'Microsoft Connect Test') 'Expected' 'Expected HTTP body'
    Assert-Equal (Get-WebProbe $url 200 'Microsoft Connect Test') 'Portal:200' 'Portal HTTP body'
} finally {
    Remove-Job $server -Force -ErrorAction SilentlyContinue
}
Write-Host 'PASS: real loopback HTTP responses and simulated portal, probe error and ICMP assessments'

$now = [datetime]'2026-01-01T00:00:00Z'
$state = New-KeeperState
Assert-Equal (Get-KeeperDecision $state 'NetworkUnreachable' $now) 'Confirming' 'First failed check'
Assert-Equal (Get-KeeperDecision $state 'NetworkUnreachable' $now.AddSeconds(15)) 'Confirming' 'Second failed check'
Assert-Equal (Get-KeeperDecision $state 'InternetReachable' $now.AddSeconds(30)) 'Recovered' 'Transient failure recovery'
Assert-Equal $state.Failures 0 'Recovery clears failures'
Assert-Equal $state.RestartTimes.Count 0 'No restart after transient failure'

foreach ($blocker in @('ProbeFailure', 'DesktopUnavailable')) {
    $null = Get-KeeperDecision $state 'PortalSuspected' $now
    Assert-Equal (Get-KeeperDecision $state $blocker $now) 'Observe' $blocker
    Assert-Equal $state.Failures 0 "$blocker interrupts confirmation"
}

for ($attempt = 0; $attempt -lt 4; $attempt++) {
    $start = $now.AddMinutes($attempt * 2)
    Assert-Equal (Get-KeeperDecision $state 'PortalSuspected' $start) 'Confirming' 'Portal round 1'
    Assert-Equal (Get-KeeperDecision $state 'PortalSuspected' $start.AddSeconds(15)) 'Confirming' 'Portal round 2'
    if ($attempt -lt 3) {
        Assert-Equal (Get-KeeperDecision $state 'PortalSuspected' $start.AddSeconds(30)) 'Restart' 'Portal round 3'
        $state.ProtectedUntil = $start.AddMinutes(2)
        Assert-Equal (Get-KeeperDecision $state 'PortalSuspected' $start.AddSeconds(45)) 'Protected' '90-second protection'
    } else {
        Assert-Equal (Get-KeeperDecision $state 'PortalSuspected' $start.AddSeconds(30)) 'RateLimited' 'Fourth restart blocked'
    }
}
Assert-Equal $state.RestartTimes.Count 3 'Rolling rate limit retains three attempts'
Assert-Equal (Get-KeeperDecision $state 'InternetReachable' $now.AddMinutes(7)) 'CoolingDown' 'Recovery does not shorten cooldown'
Assert-Equal (Get-KeeperDecision $state 'NetworkUnreachable' $now.AddMinutes(11)) 'CoolingDown' 'Cooldown continues'
Assert-Equal (Get-KeeperDecision $state 'NetworkUnreachable' $now.AddMinutes(11.5)) 'Confirming' 'Cooldown expires without stale failures'
Assert-Equal (Get-KeeperDecision $state 'NetworkUnreachable' $now.AddMinutes(12)) 'Confirming' 'Reconfirm 2'
Assert-Equal (Get-KeeperDecision $state 'NetworkUnreachable' $now.AddMinutes(12.5)) 'Restart' 'Old attempts expire at rolling-window boundary'
Assert-Equal $state.RestartTimes.Count 2 'Exact 10-minute timestamps were discarded'

$state = New-KeeperState
for ($round = 0; $round -lt 5; $round++) {
    Assert-Equal (Get-KeeperDecision $state 'WebUnreachable' $now.AddSeconds($round * 15)) 'Confirming' 'Longer confirmation with ICMP replies'
}
Assert-Equal (Get-KeeperDecision $state 'WebUnreachable' $now.AddSeconds(75)) 'Restart' 'ICMP does not suppress restart indefinitely'
Write-Host 'PASS: simulated transient failure, recovery, sustained failure, cooldown and rate limit'

& {
    # Model the desktop becoming unavailable after the client was stopped.
    $iNodePath = 'C:\mock\iNodeClient.exe'
    $launches = [Collections.Generic.List[string]]::new()
    function Start-Process {
        param($FilePath, $WorkingDirectory, $ErrorAction)
        $launches.Add($FilePath)
    }
    function Start-Sleep { param($Seconds) }
    function Test-KeeperDesktop { $false }
    function Test-Network { throw 'The connection attempt should be skipped.' }
    function Write-KeeperLog { param($Message) }

    Start-iNodeAndConnect
    Assert-Equal $launches.Count 1 'Relaunch when the desktop locks during a restart'
    Assert-Equal $launches[0] $iNodePath 'Relaunch the configured client'
}
Write-Host 'PASS: simulated desktop lock between client stop and relaunch'

$mutexName = "Global\iNodeKeeper-Test-$([guid]::NewGuid())"
$mutex = Enter-KeeperMutex $mutexName
try {
    Assert-Equal ($null -eq $mutex) $false 'First process owns mutex'
    $contender = Start-Process (Join-Path $PSHOME 'powershell.exe') -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -MutexProbe `"$mutexName`"" -PassThru -WindowStyle Hidden
    try {
        if (-not $contender.WaitForExit(30000)) { $contender.Kill(); throw 'Mutex test child timed out.' }
        Assert-Equal $contender.ExitCode 0 'Competing PowerShell process must be blocked'
    } finally {
        $contender.Dispose()
    }
} finally {
    Exit-KeeperMutex $mutex
}
$mutex = Enter-KeeperMutex $mutexName
Assert-Equal ($null -eq $mutex) $false 'Mutex is available after release'
Exit-KeeperMutex $mutex
Write-Host 'PASS: real cross-process mutex contention and release'

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
try {
    $taskDefinition = Get-KeeperTaskDefinition $identity.Name $identity.User.Value 'C:\path with spaces\AutoKeepAlive.ps1'
    Assert-Equal ([string]$taskDefinition.Principal.LogonType) 'Interactive' 'Task logon type'
    Assert-Equal ([string]$taskDefinition.Principal.RunLevel) 'Limited' 'Task privilege'
    Assert-Equal ([string]$taskDefinition.Triggers[0].UserId) $identity.Name 'Logon trigger scope'
    Assert-Equal ([string]$taskDefinition.Settings.MultipleInstances) 'IgnoreNew' 'Task overlap policy'
    Assert-Equal ($taskDefinition.Actions[0].Arguments.EndsWith('-File "C:\path with spaces\AutoKeepAlive.ps1"')) $true 'Task script path quoting'
} finally {
    $identity.Dispose()
}
Write-Host 'PASS: real Windows ScheduledTasks definition without registration'

& {
    $fake = @{ Task = $null; FailRegistration = $false }
    function Get-KeeperTaskDefinition { 'simulated definition' }
    function Get-ScheduledTask { param($TaskPath) $fake.Task }
    function Register-ScheduledTask {
        param($TaskName, $TaskPath, $InputObject, [switch]$Force)
        if ($fake.FailRegistration) { throw 'Simulated registration rejection' }
        Assert-Equal $TaskName 'iNodeKeeper-test-user' 'Stable task name'
        Assert-Equal $Force.IsPresent $true 'Upgrade replaces same task'
        $fake.Task = [pscustomobject]@{ TaskName = $TaskName; State = 'Ready' }
        $fake.Task
    }
    function Start-ScheduledTask { param($InputObject) $InputObject.State = 'Running' }
    function Stop-ScheduledTask { param($InputObject) $InputObject.State = 'Ready' }
    function Unregister-ScheduledTask { param($InputObject, [switch]$Confirm) $fake.Task = $null }

    $sandbox = Join-Path ([IO.Path]::GetTempPath()) "iNodeKeeper Verify $([guid]::NewGuid())"
    New-Item -ItemType Directory -Path $sandbox | Out-Null
    $source = Join-Path $sandbox 'source.ps1'
    $installDir = Join-Path $sandbox 'installed'
    $installed = Join-Path $installDir 'AutoKeepAlive.ps1'
    $dataDir = Join-Path $sandbox 'data'
    $config = Join-Path $dataDir 'config.json'
    $testLog = Join-Path $dataDir 'keeper_log.txt'
    $params = @{ UserName = 'test'; UserSid = 'test-user'; InstallDir = $installDir; SourceScript = $source }
    try {
        New-Item -ItemType Directory -Path $dataDir | Out-Null
        Set-Content -LiteralPath $config -Value '{}'
        Set-Content -LiteralPath $testLog -Value 'retained log'
        Set-Content -LiteralPath $source -Value '# version 1'
        Invoke-KeeperManagement Install @params
        Assert-Equal (Get-Content -LiteralPath $installed) '# version 1' 'First install'
        Assert-Equal $fake.Task.State 'Running' 'First start'
        Invoke-KeeperManagement Stop @params
        Assert-Equal $fake.Task.State 'Ready' 'Stop preserves registration'
        Invoke-KeeperManagement Start @params
        Assert-Equal $fake.Task.State 'Running' 'Manual start'
        Set-Content -LiteralPath $source -Value '# version 2'
        Invoke-KeeperManagement Install @params
        Assert-Equal (Get-Content -LiteralPath $installed) '# version 2' 'Upgrade'
        $fake.FailRegistration = $true
        Set-Content -LiteralPath $source -Value '# version 3'
        try {
            Invoke-KeeperManagement Install @params
            throw 'Expected registration to fail.'
        } catch {
            Assert-Equal $_.Exception.Message 'Simulated registration rejection' 'Registration error propagated'
        }
        Assert-Equal (Get-Content -LiteralPath $installed) '# version 2' 'Failed upgrade keeps old script'
        Assert-Equal $fake.Task.State 'Running' 'Failed upgrade resumes old task'
        Invoke-KeeperManagement Uninstall @params
        Invoke-KeeperManagement Uninstall @params
        Assert-Equal ($null -eq $fake.Task) $true 'Uninstall removes task'
        Assert-Equal (Test-Path -LiteralPath $installed) $false 'Uninstall removes installed script'
        Assert-Equal (Get-Content -LiteralPath $config) '{}' 'Uninstall retains configuration'
        Assert-Equal (Get-Content -LiteralPath $testLog) 'retained log' 'Uninstall retains logs'
        Assert-Equal @(Get-ChildItem -LiteralPath $installDir -Force).Count 0 'No staging files remain'
    } finally {
        Remove-Item -LiteralPath $installed, $source, $config, $testLog -ErrorAction SilentlyContinue
        foreach ($dir in @($dataDir, $installDir, $sandbox)) {
            if ((Test-Path -LiteralPath $dir) -and -not (Get-ChildItem -LiteralPath $dir -Force)) {
                Remove-Item -LiteralPath $dir
            }
        }
    }
}
Write-Host 'PASS: isolated files and simulated task install, start, stop, upgrade, rollback and uninstall'
