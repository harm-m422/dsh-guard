using System;
using System.Diagnostics;
using System.IO;
using System.Text;

/// Windows entry point for dsh-guard-panel: accepts the same contract as the
/// Linux `dsh-guard backup ...` script (a leading "backup" token), then runs
/// dsh-guard-backup.ps1 directly - no cmd.exe layer, so argv arrives intact.
///
/// stdout/stderr of the child are forwarded byte-for-byte: the panel parses the
/// child's stdout as a single JSON line, so nothing may be added or reordered.
public static class DshGuardCli
{
    static string Quote(string s)
    {
        if (s.Length == 0) return "\"\"";
        bool safe = true;
        foreach (char c in s)
        {
            if (!(char.IsLetterOrDigit(c) || c == '_' || c == '-' || c == '.' || c == '/' || c == ':' || c == '\\' || c == '+'))
            { safe = false; break; }
        }
        if (safe) return s;
        // MSVCRT command-line rules: backslashes are literal unless they precede a quote.
        var sb = new StringBuilder("\"");
        int backslashes = 0;
        foreach (char c in s)
        {
            if (c == '\\') { backslashes++; continue; }
            if (c == '"') { sb.Append('\\', backslashes * 2 + 1); sb.Append('"'); backslashes = 0; continue; }
            sb.Append('\\', backslashes); backslashes = 0; sb.Append(c);
        }
        sb.Append('\\', backslashes * 2);
        sb.Append('"');
        return sb.ToString();
    }

    public static int Main(string[] argv)
    {
        int start = (argv.Length > 0 && argv[0] == "backup") ? 1 : 0;

        string exeDir = AppDomain.CurrentDomain.BaseDirectory;
        string[] candidates = new string[]
        {
            Path.Combine(exeDir, "dsh-guard-backup.ps1"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
                          ".dsh", "guard", "windows", "dsh-guard-backup.ps1")
        };
        string ps1 = null;
        foreach (string c in candidates)
        {
            if (File.Exists(c)) { ps1 = c; break; }
        }
        if (ps1 == null)
        {
            Console.Error.WriteLine("dsh-guard: cannot find dsh-guard-backup.ps1");
            return 127;
        }

        var args = new StringBuilder();
        args.Append("-NoProfile -ExecutionPolicy Bypass -File ").Append(Quote(ps1));
        for (int i = start; i < argv.Length; i++)
        {
            args.Append(' ').Append(Quote(argv[i]));
        }

        var psi = new ProcessStartInfo
        {
            FileName = "powershell.exe",
            Arguments = args.ToString(),
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        using (var p = Process.Start(psi))
        {
            // Read both streams concurrently: a full pipe buffer on either side
            // would deadlock the child if we waited for one before the other.
            var stdoutTask = p.StandardOutput.ReadToEndAsync();
            var stderrTask = p.StandardError.ReadToEndAsync();
            p.WaitForExit();
            Console.Out.Write(stdoutTask.Result);
            Console.Error.Write(stderrTask.Result);
            Console.Out.Flush();
            Console.Error.Flush();
            return p.ExitCode;
        }
    }
}
