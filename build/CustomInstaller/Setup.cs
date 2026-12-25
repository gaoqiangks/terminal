// Copyright (c) Microsoft Corporation.
// Licensed under the MIT license.
using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Threading.Tasks;
using System.Windows.Forms;

internal static class Setup
{
    [STAThread]
    private static void Main()
    {
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        using (var window = new Form())
        {
            window.Text = "Windows Terminal 安装";
            window.ClientSize = new Size(520, 135);
            window.StartPosition = FormStartPosition.CenterScreen;
            window.FormBorderStyle = FormBorderStyle.FixedDialog;
            window.MaximizeBox = false;
            window.MinimizeBox = false;
            window.Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
            window.Controls.Add(new Label { Text = "正在安装 Windows Terminal…", AutoSize = true, Location = new Point(22, 20) });
            window.Controls.Add(new Label { Text = "将保留原有配置，并设为当前用户的默认终端。", AutoSize = true, Location = new Point(22, 49) });
            window.Controls.Add(new ProgressBar { Style = ProgressBarStyle.Marquee, Location = new Point(22, 89), Size = new Size(476, 20) });
            bool installing = true;
            window.FormClosing += delegate(object sender, FormClosingEventArgs e) { if (installing) e.Cancel = true; };
            window.Shown += async delegate
            {
                try
                {
                    var result = await Task.Run(() => Install());
                    var message = result == 3010 ?
                        "已设为默认终端。请保存工作，关闭现有终端窗口后重新打开，新版本即可生效。" :
                        "安装完成，已设为默认终端。";
                    MessageBox.Show(window, message, "Windows Terminal", MessageBoxButtons.OK, MessageBoxIcon.Information);
                }
                catch (Exception error)
                {
                    MessageBox.Show(window, "安装未完成：\n" + error.Message, "Windows Terminal", MessageBoxButtons.OK, MessageBoxIcon.Error);
                    Environment.ExitCode = 1;
                }
                finally
                {
                    installing = false;
                    window.Close();
                }
            };
            Application.Run(window);
        }
    }

    private static int Install()
    {
        var directory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "WindowsTerminalFork", "Installers", Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        var archivePath = Path.Combine(directory, "payload.zip");
        using (var input = Assembly.GetExecutingAssembly().GetManifestResourceStream("Payload.zip"))
        using (var output = File.Create(archivePath))
        {
            if (input == null) throw new InvalidOperationException("The installer payload is missing.");
            input.CopyTo(output);
        }
        ZipFile.ExtractToDirectory(archivePath, directory);
        var windows = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
        // This x86 bootstrapper also runs on ARM64 Windows. Invoke native PowerShell
        // through Sysnative so AppX deployment always uses the OS architecture.
        var powershell = Path.Combine(windows, "Sysnative", "WindowsPowerShell", "v1.0", "powershell.exe");
        if (!File.Exists(powershell)) powershell = Path.Combine(windows, "System32", "WindowsPowerShell", "v1.0", "powershell.exe");
        var start = new ProcessStartInfo(powershell,
            "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + Path.Combine(directory, "Install-CustomTerminal.ps1") + "\"")
        {
            WorkingDirectory = directory,
            UseShellExecute = false,
            CreateNoWindow = true,
            WindowStyle = ProcessWindowStyle.Hidden,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        using (var process = Process.Start(start))
        {
            var output = process.StandardOutput.ReadToEndAsync();
            var errors = process.StandardError.ReadToEndAsync();
            process.WaitForExit();
            Task.WaitAll(output, errors);
            var log = Path.Combine(directory, "setup.log");
            File.WriteAllText(log, output.Result + Environment.NewLine + errors.Result);
            if (process.ExitCode != 0 && process.ExitCode != 3010)
                throw new InvalidOperationException("请查看安装日志：" + log);
            return process.ExitCode;
        }
    }
}
