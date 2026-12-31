# Проверка на реальном микрофоне: отдельный процесс снижает громкость, программа должна её вернуть.
# Исходная громкость восстанавливается в любом случае. Установленную копию скрипт
# на время проверки останавливает, а в конце запускает снова.
param([string]$Exe = (Join-Path $env:USERPROFILE 'MicVolumeLock\MicVolumeLock.exe'))
$ErrorActionPreference = 'Stop'


Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] public class TEnumCo {}
[ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface ITEnum { [PreserveSig] int A(int f,int m,out IntPtr c); [PreserveSig] int GetDefault(int flow,int role,out ITDev d); }
[ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface ITDev { [PreserveSig] int Activate(ref Guid iid,int ctx,IntPtr p,[MarshalAs(UnmanagedType.IUnknown)] out object o); }
[ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface ITVol { [PreserveSig] int A(IntPtr n); [PreserveSig] int B(IntPtr n); [PreserveSig] int C(out int c); [PreserveSig] int D(float f,ref Guid g); [PreserveSig] int Set(float f,ref Guid g); [PreserveSig] int E(out float f); [PreserveSig] int Get(out float f); }
public static class Mic {
  static ITVol Open(){ ITDev d; Marshal.ThrowExceptionForHR(((ITEnum)new TEnumCo()).GetDefault(1,0,out d)); Guid i=typeof(ITVol).GUID; object o; Marshal.ThrowExceptionForHR(d.Activate(ref i,23,IntPtr.Zero,out o)); return (ITVol)o; }
  static readonly ITVol V = Open();
  public static int Get(){ float f; Marshal.ThrowExceptionForHR(V.Get(out f)); return (int)Math.Round(f*100); }
  public static void Set(int p){ Guid g=Guid.Empty; Marshal.ThrowExceptionForHR(V.Set(p/100f,ref g)); }
}
'@

$script:failed = 0
# Печатает результат одной проверки и считает неудачи.
function Assert-Equal($name, $expected, $actual) {
    $ok = $expected -eq $actual
    if (-not $ok) { $script:failed++ }
    '{0}  {1}: ожидалось {2}, получено {3}' -f $(if ($ok) { 'OK  ' } else { 'FAIL' }), $name, $expected, $actual
}
# Ждёт нужную громкость до 2 с и возвращает затраченное время в мс, либо -1.
function Wait-Level([int]$want) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 2000) { if ([Mic]::Get() -eq $want) { return $sw.ElapsedMilliseconds }; Start-Sleep -Milliseconds 5 }
    return -1
}

$original = [Mic]::Get()
$guard = $null
$installed = Get-Process -Name 'MicVolumeLock' -ErrorAction SilentlyContinue
try {
    # Работающая копия сама возвращала бы громкость и не дала бы запустить проверяемую.
    # Stop-ScheduledTask не дожидается завершения процесса, поэтому останавливаем его напрямую.
    if ($installed) { $installed | Stop-Process -Force; $installed | Wait-Process -Timeout 10 }

    # Контроль: без программы сниженная громкость остаётся сниженной.
    [Mic]::Set(40); Start-Sleep -Milliseconds 500
    Assert-Equal 'Без защиты громкость остаётся сниженной' 40 ([Mic]::Get())

    $guard = Start-Process $Exe -ArgumentList 80 -PassThru
    Start-Sleep -Milliseconds 1500
    Assert-Equal 'Поднимает громкость при запуске' 80 ([Mic]::Get())

    foreach ($low in 50, 10, 0) {
        [Mic]::Set($low); $ms = Wait-Level 80
        Assert-Equal "Возврат после снижения до $low% (за $ms мс)" 80 ([Mic]::Get())
    }

    # 100 быстрых снижений подряд, как у автоматической регулировки усиления.
    1..100 | ForEach-Object { [Mic]::Set(20) }
    Start-Sleep -Milliseconds 500
    Assert-Equal 'Возврат после 100 снижений подряд' 80 ([Mic]::Get())

    [Mic]::Set(95); Start-Sleep -Milliseconds 500
    Assert-Equal 'Громкость выше минимума не трогает' 95 ([Mic]::Get())

    $second = Start-Process $Exe -ArgumentList 80 -PassThru -Wait
    Assert-Equal 'Второй экземпляр сразу завершается' 1 $second.ExitCode

    $guard.Refresh(); $cpu0 = $guard.TotalProcessorTime.TotalMilliseconds
    Start-Sleep -Seconds 12; $guard.Refresh()
    'INFO  Простой 12 с: процессор {0} мс, память {1:N1} МБ' -f ($guard.TotalProcessorTime.TotalMilliseconds - $cpu0), ($guard.PrivateMemorySize64 / 1MB)
    Assert-Equal 'Процесс продолжает работать' $false $guard.HasExited
}
finally {
    if ($guard -and -not $guard.HasExited) { $guard.Kill(); $guard.WaitForExit() }
    [Mic]::Set($original)
    "Исходная громкость восстановлена: $([Mic]::Get())%"
    if ($installed) { Start-ScheduledTask -TaskName 'MicVolumeLock'; 'Установленная копия запущена снова' }
}
"Неудачных проверок: $script:failed"
exit $script:failed
