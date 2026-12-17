using Microsoft.Win32;
using Ferry.Core.Storage;

namespace Ferry.App.Infrastructure;

/**
 * 登录自启动与收件目录设置
 */
public sealed class ApplicationSettings
{
    private const string RunKeyPath =
        @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string RunValueName = "Ferry";
    private const string StartupSettingKey = "start_at_login";
    private readonly FerryDatabase _database;

    public ApplicationSettings(FerryDatabase database)
    {
        _database = database;
    }

    public bool StartAtLogin
    {
        get
        {
            return !string.Equals(
                _database.GetSetting(StartupSettingKey, "true"),
                "false",
                StringComparison.OrdinalIgnoreCase);
        }
        set
        {
            _database.SetSetting(
                StartupSettingKey,
                value ? "true" : "false");
            ApplyStartupRegistration(value);
        }
    }

    public void InitializeStartupRegistration()
    {
        ApplyStartupRegistration(StartAtLogin);
    }

    private void ApplyStartupRegistration(bool enabled)
    {
        using var key = Registry.CurrentUser.CreateSubKey(RunKeyPath);
        if (enabled)
        {
            var executable = Environment.ProcessPath ??
                Path.Combine(AppContext.BaseDirectory, "Ferry.exe");
            key.SetValue(
                RunValueName,
                $"\"{executable}\" --background",
                RegistryValueKind.String);
        }
        else
        {
            key.DeleteValue(RunValueName, throwOnMissingValue: false);
        }
    }
}
