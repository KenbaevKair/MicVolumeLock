# Установка:  .\setup.ps1 -Level 100
# Удаление:   .\setup.ps1 -Uninstall
param(
    [ValidateRange(1, 100)][int]$Level = 100, # минимальная громкость микрофона, %
    [switch]$Uninstall
)
$ErrorActionPreference = 'Stop'

$taskName = 'MicVolumeLock'
$target   = Join-Path $env:USERPROFILE 'MicVolumeLock'
$exe      = Join-Path $target 'MicVolumeLock.exe'

# Останавливает только экземпляр из папки установки: иначе exe занят и не перезапишется.
function Stop-MicLock {
    Get-Process -Name 'MicVolumeLock' -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -eq $exe } |
        ForEach-Object { Stop-Process -Id $_.Id -Force; $_.WaitForExit(5000) | Out-Null }
}

# Удаляет задание автозапуска, если оно есть.
function Remove-MicLockTask {
    if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    }
}

if ($Uninstall) {
    Remove-MicLockTask
    Stop-MicLock
    "Автозапуск удалён, программа остановлена. Папку $target можно удалить вручную."
    return
}

# Исходник и скрипт хранятся рядом с exe, чтобы изменить уровень или удалить программу позже.
New-Item -ItemType Directory -Force $target | Out-Null
Stop-MicLock
if ($PSScriptRoot -ne $target) {
    Copy-Item (Join-Path $PSScriptRoot 'MicVolumeLock.cs'), (Join-Path $PSScriptRoot 'setup.ps1') $target -Force
}

# csc.exe входит в .NET Framework 4.x, который поставляется с Windows. winexe — без окна консоли.
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
& $csc /nologo /optimize+ /codepage:65001 /target:winexe "/out:$exe" (Join-Path $target 'MicVolumeLock.cs')
if ($LASTEXITCODE -ne 0) { throw "Ошибка компиляции, код $LASTEXITCODE" }

# Задание запускается при входе текущего пользователя, с обычными правами.
$user      = "$env:USERDOMAIN\$env:USERNAME"
$action    = New-ScheduledTaskAction -Execute $exe -Argument $Level
$trigger   = New-ScheduledTaskTrigger -AtLogOn -User $user
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
# ExecutionTimeLimit 0 снимает лимит в 3 дня; батарея не должна останавливать программу.
# Priority 5 — обычный приоритет процесса. Со стандартным для заданий 7 (ниже обычного)
# громкость возвращалась бы с задержкой, когда процессор занят игрой.
$settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 5 `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal `
    -Settings $settings -Description "Не даёт программам опускать громкость микрофона ниже $Level%" -Force | Out-Null
Start-ScheduledTask -TaskName $taskName
"Установлено: $exe, минимальная громкость $Level%"
