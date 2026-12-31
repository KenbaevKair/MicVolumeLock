using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;

// Объявления COM-интерфейсов Windows Core Audio.
// Порядок методов обязан совпадать с порядком в заголовках Windows SDK
// (mmdeviceapi.h, endpointvolume.h): вызов идёт по номеру метода в таблице.

[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
class MMDeviceEnumeratorCom { }

[ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDeviceEnumerator
{
    [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);
    [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
}

[ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDevice
{
    [PreserveSig] int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object instance);
    [PreserveSig] int OpenPropertyStore(int access, out IntPtr store);
    [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
}

[ComImport, Guid("657804FA-D6AD-4496-8A60-352752AF4F89"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioEndpointVolumeCallback
{
    [PreserveSig] int OnNotify(IntPtr notificationData);
}

[ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioEndpointVolume
{
    [PreserveSig] int RegisterControlChangeNotify(IAudioEndpointVolumeCallback callback);
    [PreserveSig] int UnregisterControlChangeNotify(IAudioEndpointVolumeCallback callback);
    [PreserveSig] int GetChannelCount(out int count);
    [PreserveSig] int SetMasterVolumeLevel(float levelDb, ref Guid eventContext);
    [PreserveSig] int SetMasterVolumeLevelScalar(float level, ref Guid eventContext);
    [PreserveSig] int GetMasterVolumeLevel(out float levelDb);
    [PreserveSig] int GetMasterVolumeLevelScalar(out float level);
}

/// <summary>Следит за громкостью одного микрофона и поднимает её, если она упала ниже заданной.</summary>
sealed class MicrophoneGuard : IAudioEndpointVolumeCallback, IDisposable
{
    // Допуск на округление: драйвер хранит громкость с конечным шагом.
    const float Tolerance = 0.005f;

    readonly IAudioEndpointVolume volume;
    readonly AutoResetEvent wake;

    /// <summary>Сохраняет ссылки; подписку оформляет TryCreate.</summary>
    MicrophoneGuard(IAudioEndpointVolume volume, AutoResetEvent wake)
    {
        this.volume = volume;
        this.wake = wake;
    }

    /// <summary>Подписывается на изменения громкости устройства. null — устройство недоступно.</summary>
    public static MicrophoneGuard TryCreate(IAudioEndpointVolume volume, AutoResetEvent wake)
    {
        var guard = new MicrophoneGuard(volume, wake);
        if (volume.RegisterControlChangeNotify(guard) >= 0) return guard;

        Marshal.ReleaseComObject(volume);
        return null;
    }

    /// <summary>Вызывается Windows при изменении громкости любой программой.</summary>
    public int OnNotify(IntPtr notificationData)
    {
        // Только будим основной поток: обработчик аудиосистемы нельзя задерживать.
        wake.Set();
        return 0; // S_OK
    }

    /// <summary>Возвращает громкость к минимуму. false — устройство больше недоступно.</summary>
    public bool Enforce(float minimum)
    {
        float current;
        if (volume.GetMasterVolumeLevelScalar(out current) < 0) return false;

        // Громкость на уровне минимума или выше не трогаем.
        if (current >= minimum - Tolerance) return true;

        Guid context = Guid.Empty;
        return volume.SetMasterVolumeLevelScalar(minimum, ref context) >= 0;
    }

    /// <summary>Снимает подписку до освобождения COM-объекта, как требует документация.</summary>
    public void Dispose()
    {
        volume.UnregisterControlChangeNotify(this);
        Marshal.ReleaseComObject(volume);
    }
}

static class Program
{
    const int CaptureFlow = 1;         // eCapture: устройства записи
    const int ClsCtxAll = 23;          // CLSCTX_ALL
    const int RescanIntervalMs = 5000; // как часто проверять, не сменился ли микрофон
    const int CoalesceDelayMs = 20;    // пауза, чтобы серия событий не грузила процессор

    // eConsole и eCommunications: «по умолчанию» и «для связи» могут быть разными микрофонами.
    static readonly int[] Roles = { 0, 2 };

    /// <summary>Точка входа. Аргумент — минимальная громкость в процентах (1–100), без него 100.</summary>
    [MTAThread]
    static int Main(string[] args)
    {
        int percent = 100;
        if (args.Length > 0 &&
            (!int.TryParse(args[0], NumberStyles.None, CultureInfo.InvariantCulture, out percent) || percent < 1 || percent > 100))
            return 2; // неверный аргумент

        // Второй экземпляр в том же сеансе не нужен.
        bool isFirst;
        using (new Mutex(true, @"Local\MicVolumeLock", out isFirst))
        {
            if (!isFirst) return 1;
            Run(percent / 100f);
        }
        return 0;
    }

    /// <summary>Бесконечный цикл: обновить список микрофонов, вернуть громкость, ждать события.</summary>
    static void Run(float minimum)
    {
        var wake = new AutoResetEvent(false);
        var guards = new Dictionary<string, MicrophoneGuard>();

        while (true)
        {
            try { RefreshGuards(guards, wake); }
            // Аудиослужба недоступна или перезапускается: повторим на следующем проходе.
            // InvalidCastException .NET выдаёт, когда COM-объект не отдаёт нужный интерфейс.
            catch (COMException) { }
            catch (InvalidCastException) { }

            foreach (string id in guards.Keys.ToList())
                if (!guards[id].Enforce(minimum)) Remove(guards, id);

            wake.WaitOne(RescanIntervalMs); // без событий поток спит
            Thread.Sleep(CoalesceDelayMs);
        }
    }

    /// <summary>Приводит набор подписок в соответствие с текущими микрофонами по умолчанию.</summary>
    static void RefreshGuards(Dictionary<string, MicrophoneGuard> guards, AutoResetEvent wake)
    {
        var activeIds = new HashSet<string>();
        var enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorCom();
        try
        {
            foreach (int role in Roles)
            {
                IMMDevice device;
                // Ошибка здесь означает, что микрофон не подключён.
                if (enumerator.GetDefaultAudioEndpoint(CaptureFlow, role, out device) < 0) continue;
                try
                {
                    string id;
                    if (device.GetId(out id) < 0) continue;
                    // Для обеих ролей обычно выбран один микрофон: второй раз не подписываемся.
                    if (!activeIds.Add(id) || guards.ContainsKey(id)) continue;

                    Guid iid = typeof(IAudioEndpointVolume).GUID;
                    object instance;
                    if (device.Activate(ref iid, ClsCtxAll, IntPtr.Zero, out instance) < 0) continue;
                    MicrophoneGuard guard = MicrophoneGuard.TryCreate((IAudioEndpointVolume)instance, wake);
                    if (guard != null) guards[id] = guard;
                }
                finally { Marshal.ReleaseComObject(device); }
            }
        }
        finally { Marshal.ReleaseComObject(enumerator); }

        // Микрофоны, которые больше не выбраны по умолчанию, перестаём контролировать.
        foreach (string id in guards.Keys.Where(k => !activeIds.Contains(k)).ToList())
            Remove(guards, id);
    }

    /// <summary>Удаляет подписку и освобождает её ресурсы.</summary>
    static void Remove(Dictionary<string, MicrophoneGuard> guards, string id)
    {
        MicrophoneGuard guard = guards[id];
        guards.Remove(id);
        guard.Dispose();
    }
}
