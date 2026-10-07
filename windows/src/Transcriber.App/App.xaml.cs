using Microsoft.UI.Xaml;

namespace Transcriber.App;

public partial class App : Application
{
    public static Window? MainWindow { get; private set; }

    public App()
    {
        UnhandledException += (_, e) => LogStartupError(e.Exception);
        try { InitializeComponent(); }
        catch (Exception error) { LogStartupError(error); throw; }
    }

    private static void LogStartupError(Exception error)
    {
        try
        {
            var details = string.Join("\n", error.Data.Keys.Cast<object>().Select(key => $"{key}: {error.Data[key]}"));
            File.AppendAllText(Path.Combine(AppContext.BaseDirectory, "startup-error.log"), $"{DateTimeOffset.Now:o}\n{error}\n{details}\n");
        }
        catch { /* Preserve the original startup exception. */ }
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        try
        {
            MainWindow = new MainWindow();
            MainWindow.Activate();
        }
        catch (Exception error) { LogStartupError(error); throw; }
    }
}
