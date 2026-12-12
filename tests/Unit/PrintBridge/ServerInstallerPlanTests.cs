using PrintBridge.Server;
using PrintBridge.SessionAgent;
using ScanBridge.Protocol;
using Xunit;

namespace ScanBridge.Tests.Unit.PrintBridge;

public sealed class ServerInstallerPlanTests
{
    private static InstallOptions Options(bool xpsEnabled = false, bool setDefault = true) =>
        new(Path.Combine("C", "Program Files", "PrintBridge"),
            Path.Combine("C", "ProgramData", "PrintBridge"),
            Path.Combine("C", "ProgramData", "PrintBridge", "spool"),
            xpsEnabled, setDefault);

    [Fact]
    public void Install_plan_order_is_folders_feature_port_printer_old_service_service_eventlog_setting()
    {
        var steps = ServerInstallPlan.ForInstall(Options());

        Assert.Collection(steps,
            s => Assert.Equal(Options().DataDirectory, Assert.IsType<EnsureProtectedDirectory>(s).Path),
            s => Assert.Equal(Options().BufferDirectory, Assert.IsType<EnsureProtectedDirectory>(s).Path),
            s => Assert.Equal(Path.Combine(Options().DataDirectory, "logs"), Assert.IsType<EnsureProtectedDirectory>(s).Path),
            s => Assert.Equal("Printing-XPSServices-Features", Assert.IsType<EnableXpsFeature>(s).FeatureName),
            s => Assert.Equal(@"\\.\pipe\PrintBridge.Spool", Assert.IsType<AddSpoolPort>(s).PortName),
            s =>
            {
                var printer = Assert.IsType<AddPrinter>(s);
                Assert.Equal("PrintBridge", printer.PrinterName);
                Assert.Equal("Microsoft XPS Document Writer v4", printer.DriverName);
                Assert.Equal(@"\\.\pipe\PrintBridge.Spool", printer.PortName);
                Assert.False(printer.Shared); // ruling R15: sessions see local printers without sharing
            },
            s => Assert.Equal("PrintBridge", Assert.IsType<ReplaceOldService>(s).ServiceName),
            s =>
            {
                var service = Assert.IsType<InstallService>(s);
                Assert.Equal("PrintBridge", service.ServiceName);
                Assert.EndsWith("PrintBridge-Server.exe", service.ExecutablePath);
            },
            s => Assert.Equal("PrintBridge", Assert.IsType<RegisterEventSource>(s).Source),
            s =>
            {
                var setting = Assert.IsType<EnsureDword>(s);
                Assert.Equal(@"SOFTWARE\PrintBridge", setting.KeyPath);
                Assert.Equal("SetDefaultPrinter", setting.ValueName);
                Assert.Equal(1, setting.DefaultValue);
            },
            s =>
            {
                var entry = Assert.IsType<RegisterUninstallEntry>(s);
                Assert.Equal("PrintBridge Server", entry.DisplayName);
                Assert.EndsWith("PrintBridge-Server.exe", entry.ExecutablePath);
            });
    }

    [Fact]
    public void Plan_skips_feature_step_when_already_enabled()
    {
        var steps = ServerInstallPlan.ForInstall(Options(xpsEnabled: true));

        Assert.DoesNotContain(steps, s => s is EnableXpsFeature);
        Assert.IsType<AddSpoolPort>(steps[3]);
        Assert.Equal(10, steps.Count);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Old_service_is_removed_only_after_the_feature_port_and_printer_are_in_place(bool xpsEnabled)
    {
        // A reinstall used to delete the working service first. Any failure in the steps that can
        // fail for reasons outside PrintBridge (the XPS feature, the spooler, the driver) then left
        // the server with no PrintBridge service at all, while scanning carried on working.
        var steps = ServerInstallPlan.ForInstall(Options(xpsEnabled)).ToList();

        int replace = steps.FindIndex(s => s is ReplaceOldService);
        Assert.True(replace >= 0, "the plan must say where the old service is removed");
        Assert.Single(steps.OfType<ReplaceOldService>());

        foreach (Type before in new[] { typeof(EnsureProtectedDirectory), typeof(EnableXpsFeature), typeof(AddSpoolPort), typeof(AddPrinter) })
            Assert.All(steps.Select((s, i) => (s, i)).Where(x => x.s.GetType() == before),
                       x => Assert.True(x.i < replace, $"{before.Name} must come before the old service is removed"));

        Assert.Equal(replace + 1, steps.FindIndex(s => s is InstallService));
    }

    private static readonly AddPrinter Wanted =
        new("PrintBridge", "Microsoft XPS Document Writer v4", @"\\.\pipe\PrintBridge.Spool", Shared: false);

    [Fact]
    public void A_printer_that_is_already_right_is_kept_not_recreated()
    {
        // Seen on a real server: Remove-Printer returns while sessions still hold the printer, so it
        // lingers "pending deletion" and the Add-Printer right after fails with "already exists".
        Assert.Equal(PrinterAction.Keep,
            ServerInstallPlan.PrinterActionFor(Wanted, new ExistingPrinter("Microsoft XPS Document Writer v4", @"\\.\pipe\PrintBridge.Spool", Shared: false)));
    }

    [Fact]
    public void A_missing_printer_is_created()
    {
        Assert.Equal(PrinterAction.Create, ServerInstallPlan.PrinterActionFor(Wanted, existing: null));
    }

    [Theory]
    [InlineData("Some Other Driver", @"\\.\pipe\PrintBridge.Spool", false)]
    [InlineData("Microsoft XPS Document Writer v4", "LPT1:", false)]
    [InlineData("Microsoft XPS Document Writer v4", @"\\.\pipe\PrintBridge.Spool", true)] // shared: ruling R15
    public void A_half_matching_printer_is_replaced(string driver, string port, bool shared)
    {
        Assert.Equal(PrinterAction.Replace,
            ServerInstallPlan.PrinterActionFor(Wanted, new ExistingPrinter(driver, port, shared)));
    }

    [Fact]
    public void Printer_names_compare_without_case_as_Windows_does()
    {
        Assert.Equal(PrinterAction.Keep,
            ServerInstallPlan.PrinterActionFor(Wanted, new ExistingPrinter("microsoft xps document writer v4", @"\\.\PIPE\PrintBridge.Spool", false)));
    }

    [Fact]
    public void Default_printer_setting_can_default_to_off()
    {
        var setting = Assert.Single(ServerInstallPlan.ForInstall(Options(setDefault: false)).OfType<EnsureDword>());

        Assert.Equal(0, setting.DefaultValue);
    }

    [Fact]
    public void Uninstall_plan_reverses_the_install()
    {
        var steps = ServerInstallPlan.ForUninstall(Options());

        Assert.Collection(steps,
            s => Assert.IsType<RemoveSetting>(s),
            s => Assert.IsType<RemoveEventSource>(s),
            s => Assert.IsType<RemoveService>(s),
            s => Assert.IsType<RemovePrinter>(s),   // the printer before its port: a port in use cannot be deleted
            s => Assert.IsType<RemovePort>(s),
            s => Assert.Equal(Options().BufferDirectory, Assert.IsType<RemoveDirectory>(s).Path),
            s => Assert.Equal(Path.Combine(Options().InstallDirectory, "PrintBridge-Server.exe"), Assert.IsType<RemoveFile>(s).Path),
            s => Assert.Equal(Options().InstallDirectory, Assert.IsType<RemoveDirectoryIfEmpty>(s).Path),
            s => Assert.Equal("PrintBridge Server", Assert.IsType<RemoveUninstallEntry>(s).Key)); // last, so a failed uninstall can be retried
    }

    [Fact]
    public void Uninstall_plan_mentions_no_ScanBridge_or_foreign_product_names()
    {
        string[] foreign = { "ScanBridge", "RemoteBridge", "RemoteScanner" };

        foreach (InstallStep step in ServerInstallPlan.ForUninstall(Options()))
        {
            Assert.False(string.IsNullOrWhiteSpace(step.Target));
            foreach (string name in foreign)
                Assert.DoesNotContain(name, step.Target, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("PrintBridge", step.Target);
        }

        // The same holds for the install, since an install may also replace what it finds.
        foreach (InstallStep step in ServerInstallPlan.ForInstall(Options()))
        {
            foreach (string name in foreign)
                Assert.DoesNotContain(name, step.Target, StringComparison.OrdinalIgnoreCase);
        }
    }

    [Fact]
    public void Uninstall_plan_never_removes_the_log_folder_or_the_feature()
    {
        var steps = ServerInstallPlan.ForUninstall(Options());

        Assert.DoesNotContain(steps, s => s is EnableXpsFeature);
        Assert.DoesNotContain(steps, s => s.Target.Contains("logs", StringComparison.OrdinalIgnoreCase));
    }

    [Theory]
    [InlineData(PrintStatus.Received, false)]
    [InlineData(PrintStatus.Printed, false)]
    [InlineData(PrintStatus.PrinterNotFound, true)]
    [InlineData(PrintStatus.PrinterError, true)]
    [InlineData(PrintStatus.InvalidDocument, true)]
    [InlineData(PrintStatus.Cancelled, true)]
    [InlineData(PrintStatus.TooLarge, true)]
    public void Only_final_failures_reach_the_event_log(PrintStatus status, bool failure)
    {
        var written = new List<string>();
        var reporter = new FinalResultReporter(Serilog.Core.Logger.None, written.Add);

        reporter.Report(new PrintResultMessage(7, status, 0, "out of paper"));

        Assert.Equal(failure, FinalResultReporter.IsFailure(status));
        Assert.Equal(failure ? 1 : 0, written.Count);
        if (failure) Assert.Contains("out of paper", written[0]);
    }

    private sealed class Capture : Serilog.Core.ILogEventSink
    {
        public List<Serilog.Events.LogEvent> Events { get; } = new();
        public void Emit(Serilog.Events.LogEvent logEvent) => Events.Add(logEvent);
    }

    [Fact]
    public void Event_log_failure_is_survived_and_recorded_in_the_log()
    {
        var sink = new Capture();
        using var log = new Serilog.LoggerConfiguration().MinimumLevel.Debug().WriteTo.Sink(sink).CreateLogger();
        var reporter = new FinalResultReporter(log,
            _ => throw new System.Security.SecurityException("source not registered"));

        reporter.Report(new PrintResultMessage(7, PrintStatus.PrinterError, 0, "offline"));

        Assert.Contains(sink.Events, e => e.Level == Serilog.Events.LogEventLevel.Error);
        Assert.Contains(sink.Events, e => e.Level == Serilog.Events.LogEventLevel.Warning
            && e.RenderMessage().Contains("source not registered"));
    }

    [Theory]
    [InlineData(@"C:\Tools", @"C:\Tools\PrintBridge")]
    [InlineData(@"C:\Tools\", @"C:\Tools\PrintBridge")]
    [InlineData(@"C:\Program Files\PrintBridge", @"C:\Program Files\PrintBridge")]
    [InlineData(@"C:\Program Files\printbridge\", @"C:\Program Files\printbridge")]
    public void Install_folder_always_has_the_PrintBridge_leaf(string chosen, string expected)
    {
        Assert.Equal(expected, ServerInstallPlan.NormalizeInstallDirectory(chosen));
    }

    [Fact]
    public void Plans_act_only_on_the_PrintBridge_folder_for_an_arbitrary_chosen_folder()
    {
        var o = new InstallOptions(@"C:\Tools", "C", Path.Combine("C", "spool"), true);

        var install = Assert.Single(ServerInstallPlan.ForInstall(o).OfType<InstallService>());
        Assert.EndsWith(@"\PrintBridge", install.InstallDirectory);

        var uninstall = ServerInstallPlan.ForUninstall(o);
        Assert.Equal(@"C:\Tools\PrintBridge", Assert.Single(uninstall.OfType<RemoveDirectoryIfEmpty>()).Path);
        // No step removes an install folder recursively, so nothing else in it can be deleted.
        Assert.Single(uninstall.OfType<RemoveDirectory>());
        Assert.Equal(o.BufferDirectory, uninstall.OfType<RemoveDirectory>().Single().Path);
    }

    [Theory]
    [InlineData(null, true)]
    [InlineData(1, true)]
    [InlineData(0, false)]
    public void Default_printer_setting_defaults_to_on(object? value, bool expected) =>
        Assert.Equal(expected, DefaultPrinter.IsEnabled(value));
}
