using RemoteBridge.ServerSetup;
using Xunit;

namespace ScanBridge.Tests.Unit;

public sealed class SuiteSetupPlanTests
{
    [Fact]
    public void Default_installs_both()
    {
        var plan = SuiteSetupPlan.For(scan: true, print: true, uninstall: false);

        Assert.Equal(
            new[] { ("ScanBridge-Server.exe", "--install"), ("PrintBridge-Server.exe", "--install") },
            plan);
    }

    [Fact]
    public void Scan_only_never_touches_print()
    {
        var plan = SuiteSetupPlan.For(scan: true, print: false, uninstall: false);

        Assert.Equal(new[] { ("ScanBridge-Server.exe", "--install") }, plan);
        Assert.DoesNotContain(plan, s => s.Exe.Contains("PrintBridge"));
    }

    [Fact]
    public void Uninstall_runs_both_uninstalls()
    {
        var plan = SuiteSetupPlan.For(scan: true, print: true, uninstall: true);

        Assert.Equal(
            new[] { ("ScanBridge-Server.exe", "--uninstall"), ("PrintBridge-Server.exe", "--uninstall") },
            plan);
    }

    [Fact]
    public void A_failed_print_install_is_named_plainly_and_says_scanning_is_separate()
    {
        string? text = SuiteSetupPlan.FailureNotice(SuiteSetupPlan.PrintEngine, uninstall: false);

        Assert.NotNull(text);
        Assert.Contains("PRINTING IS NOT INSTALLED", text);
        Assert.Contains("REPAIR-PRINTING.bat", text);
    }

    [Fact]
    public void A_failed_scan_install_is_named_plainly()
    {
        string? text = SuiteSetupPlan.FailureNotice(SuiteSetupPlan.ScanEngine, uninstall: false);

        Assert.NotNull(text);
        Assert.Contains("SCANNING IS NOT INSTALLED", text);
        Assert.DoesNotContain("PRINTING", text);
    }

    [Fact]
    public void A_failed_uninstall_says_what_may_be_left()
    {
        string? text = SuiteSetupPlan.FailureNotice(SuiteSetupPlan.PrintEngine, uninstall: true);

        Assert.NotNull(text);
        Assert.Contains("not fully removed", text);
    }
}
