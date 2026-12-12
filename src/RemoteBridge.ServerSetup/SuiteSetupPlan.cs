namespace RemoteBridge.ServerSetup;

/// <summary>
/// Which engine executables the suite server setup runs, in order, with what arguments.
///
/// Pure on purpose: no files, no registry, no process. The setup window and the command line both
/// reduce to three booleans, and this decides what that means, so it can be tested anywhere.
///
/// Uninstall always names both engines. The suite is removed as a whole; the executor skips an
/// engine that is not installed, so naming one that was never installed is harmless.
/// </summary>
public static class SuiteSetupPlan
{
    public const string ScanEngine = "ScanBridge-Server.exe";
    public const string PrintEngine = "PrintBridge-Server.exe";

    public static IReadOnlyList<(string Exe, string Args)> For(bool scan, bool print, bool uninstall)
    {
        var steps = new List<(string Exe, string Args)>();

        if (uninstall)
        {
            steps.Add((ScanEngine, "--uninstall"));
            steps.Add((PrintEngine, "--uninstall"));
            return steps;
        }

        if (scan) steps.Add((ScanEngine, "--install"));
        if (print) steps.Add((PrintEngine, "--install"));
        return steps;
    }

    /// <summary>
    /// The plain-words line shown at the very end of a run when one engine failed, so a failure is the
    /// last thing on screen rather than one line among many. The two products are independent: scanning
    /// installing fine says nothing about printing, which is exactly how a server ended up scanning but
    /// not printing with nobody noticing.
    /// </summary>
    public static string? FailureNotice(string exe, bool uninstall)
    {
        if (uninstall)
            return $"{exe} reported a problem: that part was not fully removed. Read the lines above, then run the uninstall again.";

        return exe switch
        {
            PrintEngine =>
                "PRINTING IS NOT INSTALLED on this server. Read the lines above for why. " +
                "Run REPAIR-PRINTING.bat from the same folder: it fixes the usual causes and writes a report to the Desktop.",
            ScanEngine =>
                "SCANNING IS NOT INSTALLED on this server. Read the lines above for why, then run the setup again.",
            _ => $"{exe} failed. Read the lines above for why.",
        };
    }
}
