# Manage the per-user iNodeKeeper Scheduled Task.
[CmdletBinding()]
param(
    [ValidateSet('Install', 'Start', 'Stop', 'Uninstall')]
    [string]$Action = 'Install'
)

. (Join-Path $PSScriptRoot 'AutoKeepAlive.ps1')

function Get-KeeperTaskDefinition {
    param([string]$UserName, [string]$UserSid, [string]$ScriptPath)

    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = '-NoProfile -NonInteractive -STA -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "{0}"' -f $ScriptPath
    $taskAction = New-ScheduledTaskAction -Execute $powershell -Argument $arguments
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $UserName
    $principal = New-ScheduledTaskPrincipal -UserId $UserSid -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([timespan]::Zero)
    New-ScheduledTask -Action $taskAction -Principal $principal -Trigger $trigger -Settings $settings -Description 'iNodeKeeper per-user network monitor'
}

function Invoke-KeeperManagement {
    param([string]$Operation, [string]$UserName, [string]$UserSid, [string]$InstallDir, [string]$SourceScript)

    $ErrorActionPreference = 'Stop'
    $taskName = "iNodeKeeper-$UserSid"
    $task = Get-ScheduledTask -TaskPath '\' | Where-Object TaskName -eq $taskName
    $installedScript = Join-Path $InstallDir 'AutoKeepAlive.ps1'

    switch ($Operation) {
        'Start' {
            if (-not $task) { throw 'Install iNodeKeeper first.' }
            if ($task.State -ne 'Running') { Start-ScheduledTask -InputObject $task }
            Write-Host 'iNodeKeeper task start requested.'
        }
        'Stop' {
            if ($task) { Stop-ScheduledTask -InputObject $task }
            Write-Host 'iNodeKeeper task stopped. Logon trigger remains enabled.'
        }
        'Uninstall' {
            if ($task) {
                Stop-ScheduledTask -InputObject $task
                Unregister-ScheduledTask -InputObject $task -Confirm:$false
            }
            if (Test-Path -LiteralPath $installedScript -PathType Leaf) {
                Remove-Item -LiteralPath $installedScript
            }
            Write-Host 'iNodeKeeper removed. User configuration and logs were kept.'
        }
        'Install' {
            $definition = Get-KeeperTaskDefinition $UserName $UserSid $installedScript
            New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
            $stagedScript = Join-Path $InstallDir ("AutoKeepAlive-{0}.tmp" -f [guid]::NewGuid())
            $backupScript = "$stagedScript.bak"
            $hadScript = Test-Path -LiteralPath $installedScript -PathType Leaf
            $wasRunning = $task -and $task.State -eq 'Running'
            $updated = $false
            try {
                # Copy the script content into a newly created local file.
                [IO.File]::WriteAllBytes($stagedScript, [IO.File]::ReadAllBytes($SourceScript))
                if ($task) { Stop-ScheduledTask -InputObject $task }
                if ($hadScript) {
                    [IO.File]::Replace($stagedScript, $installedScript, $backupScript)
                } else {
                    [IO.File]::Move($stagedScript, $installedScript)
                }
                $updated = $true

                $registered = Register-ScheduledTask -TaskName $taskName -TaskPath '\' -InputObject $definition -Force
            } catch {
                if ($updated) {
                    if ($hadScript) {
                        [IO.File]::Replace($backupScript, $installedScript, $stagedScript)
                    } else {
                        Remove-Item -LiteralPath $installedScript
                    }
                }
                if ($wasRunning) { Start-ScheduledTask -InputObject $task }
                throw
            } finally {
                if (Test-Path -LiteralPath $stagedScript) { Remove-Item -LiteralPath $stagedScript }
            }
            if (Test-Path -LiteralPath $backupScript) { Remove-Item -LiteralPath $backupScript }
            Start-ScheduledTask -InputObject $registered
            Write-Host 'iNodeKeeper installed and start requested. It will also run at this user''s next logon.'
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $sid = $identity.User.Value
    $mutex = Enter-KeeperMutex "Global\iNodeKeeper-Management-$sid"
    if ($null -eq $mutex) { throw 'Another iNodeKeeper management operation is running.' }
    try {
        Invoke-KeeperManagement -Operation $Action -UserName $identity.Name -UserSid $sid `
            -InstallDir (Join-Path $env:LOCALAPPDATA 'iNodeKeeper') -SourceScript (Join-Path $PSScriptRoot 'AutoKeepAlive.ps1')
    } finally {
        Exit-KeeperMutex $mutex
        $identity.Dispose()
    }
}
