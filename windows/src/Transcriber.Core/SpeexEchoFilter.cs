using System.Runtime.InteropServices;

namespace Transcriber.Core;

/// <summary>SpeexDSP AEC plus residual suppression, operating on temporary 16 kHz PCM.</summary>
internal static class SpeexEchoFilter
{
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate IntPtr Init(int frame, int size);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate void Destroy(IntPtr state);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int Control(IntPtr state, int request, ref int value);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int Associate(IntPtr state, int request, IntPtr echo);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate void Cancel(IntPtr state, short[] mic, short[] reference, [Out] short[] output);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int Process(IntPtr state, [In, Out] short[] output);

    public static float[] Apply(string libraryPath, float[] mic, float[] reference, int delayMilliseconds, CancellationToken token)
    {
        const int frame = 320;
        var library = NativeLibrary.Load(libraryPath);
        IntPtr echo = IntPtr.Zero, pre = IntPtr.Zero;
        T Function<T>(string name) where T : Delegate => Marshal.GetDelegateForFunctionPointer<T>(NativeLibrary.GetExport(library, name));
        try
        {
            echo = Function<Init>("speex_echo_state_init")(frame, 3200);
            pre = Function<Init>("speex_preprocess_state_init")(frame, 16000);
            if (echo == IntPtr.Zero || pre == IntPtr.Zero) throw new InvalidDataException("Could not initialize echo filter.");
            var rate = 16000;
            if (Function<Control>("speex_echo_ctl")(echo, 24, ref rate) != 0) throw new InvalidDataException("Could not set echo sample rate.");
            if (Function<Associate>("speex_preprocess_ctl")(pre, 24, echo) != 0) throw new InvalidDataException("Could not associate echo filter.");
            var control = Function<Control>("speex_preprocess_ctl");
            foreach (var (request, setting) in new[] { (20, -50), (22, -10), (18, -15) })
            {
                var value = setting;
                if (control(pre, request, ref value) != 0) throw new InvalidDataException("Could not configure echo filter.");
            }
            var cancel = Function<Cancel>("speex_echo_cancellation");
            var process = Function<Process>("speex_preprocess_run");
            var near = new short[frame]; var far = new short[frame]; var output = new short[frame];
            var result = new float[mic.Length];
            // Keep the echo inside the adaptive filter's history, without shifting local speech.
            var shift = delayMilliseconds is >= 0 and <= 80 ? 0 : (delayMilliseconds - 40) * 16;
            // The preprocessor adds one frame. Flush its tail and remove exactly that latency.
            for (var start = 0; start < mic.Length + frame; start += frame)
            {
                token.ThrowIfCancellationRequested();
                for (var j = 0; j < frame; j++)
                {
                    var i = start + j;
                    near[j] = ToPcm(i < mic.Length ? mic[i] : 0);
                    var source = i - shift;
                    far[j] = ToPcm(source >= 0 && source < reference.Length ? reference[source] : 0);
                }
                cancel(echo, near, far, output);
                process(pre, output);
                for (var j = 0; j < frame; j++)
                {
                    var destination = start + j - frame;
                    if (destination >= 0 && destination < result.Length) result[destination] = output[j] / 32768f;
                }
            }
            return result;
        }
        finally
        {
            if (pre != IntPtr.Zero) Function<Destroy>("speex_preprocess_state_destroy")(pre);
            if (echo != IntPtr.Zero) Function<Destroy>("speex_echo_state_destroy")(echo);
            NativeLibrary.Free(library);
        }
    }

    private static short ToPcm(float value) => (short)Math.Clamp((int)Math.Round(value * 32768), short.MinValue, short.MaxValue);
}
