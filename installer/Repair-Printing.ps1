<#
.SYNOPSIS
    Repairs the printing part of RemoteBridge on the server (the machine people connect to), in one run, and writes a report.

.DESCRIPTION
    Started by REPAIR-PRINTING.bat. Windows PowerShell 5.1, run as an administrator on the server. The server
    may be Windows Server or Windows 10/11 accepting Remote Desktop connections (for example with RDP Wrapper).

      1. Stops at once, changing nothing, if this looks like the PC people connect FROM rather than the server.
      2. Records the state of printing AND scanning before changing anything.
      3. Fixes known, safe causes first: a stopped Print Spooler, the XPS Services feature turned off,
         the XPS driver missing, a PrintBridge service left "marked for deletion".
      4. Runs  RemoteBridge-Server.exe --install --print  from this folder. Printing only: the
         ScanBridge service is never touched. Retries once after fixing a known cause.
      5. Checks the service, printer, port, spool pipe and session agents, and that scanning is in the
         same state as before.
      6. Puts everything (installer output, before/after state, service and agent logs, PrintBridge
         event-log entries) into one zip on the Desktop, whatever the result.
      7. Ends with PASS or FAIL and the next step in plain words.

    It never restarts Windows. If Windows needs a restart, it says so.
    No document content is ever collected: the job buffer folder is never read.
#>
[CmdletBinding()]
param(
    # For a run with nobody at the keyboard: no questions, defaults kept.
    [switch] $NoQuestions
)

# Deliberately no StrictMode: on a server nobody here can test on, a strict-mode error in a check
# would end the run before the report is written. Every value is checked explicitly instead.
$ErrorActionPreference = 'Continue'

$ServiceName   = 'PrintBridge'
$ScanService   = 'ScanBridge'
$PrinterName   = 'PrintBridge'
$PortName      = '\\.\pipe\PrintBridge.Spool'
$PipeLeaf      = 'PrintBridge.Spool'
$DriverName    = 'Microsoft XPS Document Writer v4'
$XpsFeature    = 'Printing-XPSServices-Features'
$SettingsKey   = 'HKLM:\SOFTWARE\PrintBridge'
$DefaultValue  = 'SetDefaultPrinter'
$EngineExe     = 'PrintBridge-Server.exe'

$here   = $PSScriptRoot
$setup  = Join-Path $here 'RemoteBridge-Server.exe'
$stamp  = Get-Date -Format 'yyyyMMdd-HHmmss'
$work   = Join-Path $env:TEMP "PrintBridge-Repair-$stamp"
$null   = New-Item -ItemType Directory -Force -Path $work

$script:Fails    = New-Object System.Collections.Generic.List[string]
$script:Warns    = New-Object System.Collections.Generic.List[string]
$script:Restart  = $false
$script:Log      = New-Object System.Collections.Generic.List[string]

# ------------------------------------------------------------------ output helpers

function Say([string] $text, [string] $color = 'Gray') {
    Write-Host "  $text" -ForegroundColor $color
    $script:Log.Add("  $text")
}
function Head([string] $text) {
    Write-Host ""
    Say $text 'Cyan'
    Say ('-' * 60) 'DarkGray'
}
function Ok([string] $label, [string] $detail = '')   { Say ("[ OK ]  {0}  {1}" -f $label, $detail) 'Green' }
function Note([string] $label, [string] $detail = '') { Say ("[NOTE]  {0}  {1}" -f $label, $detail) 'Yellow'; $script:Warns.Add("$label $detail") }
function Bad([string] $label, [string] $detail = '')  { Say ("[FAIL]  {0}  {1}" -f $label, $detail) 'Red'; $script:Fails.Add("$label $detail") }

function Save([string] $name, $lines) {
    $lines | Out-File -FilePath (Join-Path $work $name) -Encoding UTF8 -Width 400
}

# ------------------------------------------------------------------ state readers

function Get-ServiceState([string] $name) {
    $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
    $wmi = Get-CimInstance Win32_Service -Filter "Name='$name'" -ErrorAction SilentlyContinue
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$name"
    $deleteFlag = $null
    if (Test-Path $key) { $deleteFlag = (Get-ItemProperty $key -Name DeleteFlag -ErrorAction SilentlyContinue).DeleteFlag }
    [pscustomobject]@{
        Name        = $name
        Exists      = [bool]$svc
        Status      = if ($svc) { [string]$svc.Status } else { 'missing' }
        StartMode   = if ($wmi) { [string]$wmi.StartMode } else { '' }
        Account     = if ($wmi) { [string]$wmi.StartName } else { '' }
        Path        = if ($wmi) { [string]$wmi.PathName } else { '' }
        MarkedForDeletion = ($deleteFlag -eq 1)
    }
}

function Get-XpsFeatureState {
    try { [string](Get-WindowsOptionalFeature -Online -FeatureName $XpsFeature -ErrorAction Stop).State }
    catch { 'unknown' }
}

function Test-Pipe([string] $leaf) {
    try { return [bool]([IO.Directory]::GetFiles('\\.\pipe\') | Where-Object { $_ -ieq "\\.\pipe\$leaf" }) }
    catch { return $false }
}

function Get-Agents {
    @(Get-CimInstance Win32_Process -Filter "Name='$EngineExe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*--session-agent*' })
}

function Get-ActiveRdpSessions {
    # query session marks remote sessions as rdp-tcp#N. The state column is localised, so only the
    # session id is taken; WTS state is read from the agents' point of view below.
    $ids = @()
    try {
        foreach ($line in (& query.exe session 2>$null)) {
            if ($line -match 'rdp-tcp#\d+\s+\S*\s*(\d+)\s+(\S+)') { $ids += [int]$Matches[1] }
        }
    } catch { }
    return $ids
}

function Get-State {
    $printer = Get-Printer -Name $PrinterName -ErrorAction SilentlyContinue
    $port    = Get-PrinterPort -Name $PortName -ErrorAction SilentlyContinue
    $driver  = Get-PrinterDriver -Name $DriverName -ErrorAction SilentlyContinue
    $setting = (Get-ItemProperty $SettingsKey -Name $DefaultValue -ErrorAction SilentlyContinue)
    [pscustomobject]@{
        Print          = Get-ServiceState $ServiceName
        Scan           = Get-ServiceState $ScanService
        Spooler        = Get-ServiceState 'Spooler'
        XpsFeature     = Get-XpsFeatureState
        DriverPresent  = [bool]$driver
        PrinterExists  = [bool]$printer
        PrinterDriver  = if ($printer) { [string]$printer.DriverName } else { '' }
        PrinterPort    = if ($printer) { [string]$printer.PortName } else { '' }
        PrinterShared  = if ($printer) { [bool]$printer.Shared } else { $false }
        PortExists     = [bool]$port
        SpoolPipe      = Test-Pipe $PipeLeaf
        Agents         = (Get-Agents).Count
        RdpSessions    = @(Get-ActiveRdpSessions).Count
        SetDefault     = if ($setting) { [string]$setting.$DefaultValue } else { '(not set: on)' }
        EventSource    = [bool](Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\PrintBridge' -ErrorAction SilentlyContinue)
    }
}

function Format-State($s) {
    @(
        "PrintBridge service : $($s.Print.Status)  start=$($s.Print.StartMode)  account=$($s.Print.Account)  markedForDeletion=$($s.Print.MarkedForDeletion)"
        "  image             : $($s.Print.Path)"
        "ScanBridge service  : $($s.Scan.Status)  start=$($s.Scan.StartMode)"
        "Print Spooler       : $($s.Spooler.Status)  start=$($s.Spooler.StartMode)"
        "XPS Services        : $($s.XpsFeature)"
        "XPS v4 driver       : $($s.DriverPresent)"
        "Printer PrintBridge : exists=$($s.PrinterExists)  driver=[$($s.PrinterDriver)]  port=[$($s.PrinterPort)]  shared=$($s.PrinterShared)"
        "Port                : exists=$($s.PortExists)"
        "Spool pipe served   : $($s.SpoolPipe)"
        "Session agents      : $($s.Agents)   Remote Desktop sessions: $($s.RdpSessions)"
        "SetDefaultPrinter   : $($s.SetDefault)"
        "Event source        : $($s.EventSource)"
    )
}

function Test-RestartPending {
    (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
    (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
}

# ------------------------------------------------------------------ which machine is this?

function Get-MachineRole($os) {
    # "The server" is the machine people connect TO by Remote Desktop. That is often Windows Server,
    # but it can as well be Windows 10/11 Pro with RDP Wrapper or similar; the edition decides nothing.
    # What separates it from the PC (the machine people connect FROM) is how Remote Desktop is used.
    $inRdp = $false
    try {
        foreach ($line in (& query.exe session 2>$null)) {
            if ($line -match '^>\s*rdp-tcp#') { $inRdp = $true }
        }
    } catch { }
    if (-not $inRdp -and $env:SESSIONNAME -like 'RDP-Tcp*') { $inRdp = $true }

    $deny     = (Get-ItemProperty 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -ErrorAction SilentlyContinue)
    $rdpOn    = [bool]($deny -and $deny.fDenyTSConnections -eq 0)
    $dll      = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\TermService\Parameters' -Name ServiceDll -ErrorAction SilentlyContinue)
    $wrapper  = [bool]($dll -and ([string]$dll.ServiceDll) -match 'rdpwrap')
    $others   = @(Get-ActiveRdpSessions).Count
    # The PC half of RemoteBridge registers its Remote Desktop add-in for the user who installed it.
    $pcClient = Test-Path 'HKCU:\Software\Microsoft\Terminal Server Client\Default\AddIns\PrintBridge'

    $edition = if ($os.ProductType -eq 1) { 'Windows (not a Server edition)' } else { 'Windows Server' }
    $facts = "$edition; Remote Desktop " + $(if ($rdpOn) { 'on' } else { 'off' }) +
             $(if ($wrapper) { '; RDP Wrapper' } else { '' }) +
             $(if ($inRdp) { '; you are connected to it by Remote Desktop' } else { '; you are at its own screen' }) +
             $(if ($others -gt 0) { "; $others Remote Desktop session(s)" } else { '' }) +
             $(if ($pcClient) { '; the RemoteBridge PC app is installed for you here' } else { '' })

    $isServer =
        ($os.ProductType -ne 1) -or                 # a Server edition
        $inRdp -or                                  # this run is inside a Remote Desktop session to it
        ($rdpOn -and -not $pcClient)                # accepts connections, and is not where the PC app lives

    [pscustomobject]@{ IsServer = [bool]$isServer; Why = $facts }
}

# ------------------------------------------------------------------ safe fixes

function Repair-Spooler {
    $sp = Get-ServiceState 'Spooler'
    if ($sp.Status -eq 'Running') { return $true }

    if ($sp.StartMode -eq 'Disabled') {
        # Some servers turn the spooler off on purpose (print-spooler hardening). Not ours to undo silently.
        Say "The Print Spooler is turned off (Disabled). Printing cannot work without it." 'Yellow'
        $answer = 'n'
        if (-not $NoQuestions) { $answer = Read-Host "  Turn the Print Spooler on (Automatic) and start it? Type Y then Enter, or just Enter for no" }
        if ($answer -notmatch '^\s*y') {
            Bad "Print Spooler" "is Disabled and was left that way"
            return $false
        }
        Set-Service -Name Spooler -StartupType Automatic
        Say "Print Spooler set to Automatic." 'Green'
    }

    Say "Starting the Print Spooler..."
    try { Start-Service -Name Spooler -ErrorAction Stop } catch { Say "  $($_.Exception.Message)" 'DarkYellow' }
    Start-Sleep -Seconds 2
    if ((Get-Service Spooler).Status -eq 'Running') { Ok "Print Spooler" "started"; return $true }
    Bad "Print Spooler" "would not start (see the System event log)"
    return $false
}

function Repair-Xps {
    $state = Get-XpsFeatureState
    if ($state -eq 'EnablePending') {
        $script:Restart = $true
        Bad "XPS Services" "is waiting for a Windows restart"
        return $false
    }
    if ($state -ne 'Enabled' -and $state -ne 'unknown') {
        Say "Turning on the Windows feature XPS Services (this can take a minute)..."
        try {
            $r = Enable-WindowsOptionalFeature -Online -FeatureName $XpsFeature -All -NoRestart -ErrorAction Stop
            if ($r -and $r.RestartNeeded) { $script:Restart = $true }
        } catch {
            Say "  $($_.Exception.Message)" 'DarkYellow'
        }
        $state = Get-XpsFeatureState
        if ($state -eq 'Enabled') { Ok "XPS Services" "turned on" }
        elseif ($state -eq 'EnablePending' -or $script:Restart) {
            $script:Restart = $true
            Bad "XPS Services" "turned on, but Windows needs a restart to finish"
            return $false
        } else {
            Bad "XPS Services" "could not be turned on (state: $state)"
            return $false
        }
    }

    if (-not (Get-PrinterDriver -Name $DriverName -ErrorAction SilentlyContinue)) {
        Say "Adding the in-box printer driver '$DriverName'..."
        try { Add-PrinterDriver -Name $DriverName -ErrorAction Stop } catch { Say "  $($_.Exception.Message)" 'DarkYellow' }
        if (Get-PrinterDriver -Name $DriverName -ErrorAction SilentlyContinue) { Ok "XPS driver" "added" }
        else { Bad "XPS driver" "missing and could not be added"; return $false }
    }
    return $true
}

function Wait-ServiceGone {
    for ($i = 0; $i -lt 3; $i++) {
        if (-not (Get-ServiceState $ServiceName).MarkedForDeletion) { return $true }
        Say "The old PrintBridge service is 'marked for deletion'. Windows removes it once nothing has it open." 'Yellow'
        Say "Close these windows if they are open: Services, Event Viewer, Task Manager, Computer Management." 'Yellow'
        if ($NoQuestions) { Start-Sleep -Seconds 20 }
        else { $null = Read-Host "  Then press Enter to carry on" }
        Start-Sleep -Seconds 3
    }
    if ((Get-ServiceState $ServiceName).MarkedForDeletion) {
        $script:Restart = $true
        Bad "Old PrintBridge service" "is still marked for deletion"
        return $false
    }
    return $true
}

# ------------------------------------------------------------------ the installer

function Invoke-Install([int] $attempt) {
    Say "Running: RemoteBridge-Server.exe --install --print   (attempt $attempt)"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $setup
    $psi.Arguments = '--install --print'
    $psi.WorkingDirectory = $here
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $p = [System.Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $out = $p.StandardOutput.ReadToEnd()
    $p.WaitForExit()
    $err = $errTask.Result
    $code = $p.ExitCode

    $text = @($out -split "`r?`n") + @($err -split "`r?`n") | Where-Object { $_ -ne '' }
    foreach ($line in $text) { Say "    $line" 'DarkGray' }
    Save "install-attempt-$attempt.txt" (@("exit code: $code", '--- stdout ---', $out, '--- stderr ---', $err))
    Say "Installer exit code: $code"
    return [pscustomobject]@{ Code = $code; Text = ($out + "`n" + $err) }
}

# ------------------------------------------------------------------ the report

function Copy-Shared([string] $source, [string] $target) {
    try {
        $in = [IO.File]::Open($source, 'Open', 'Read', 'ReadWrite')
        try {
            $out = [IO.File]::Create($target)
            try { $in.CopyTo($out) } finally { $out.Close() }
        } finally { $in.Close() }
    } catch {
        Add-Content -Path (Join-Path $work 'not-copied.txt') -Value "${source}: $($_.Exception.Message)"
    }
}

function Write-Report {
    # Service log (machine-wide).
    $machineLogs = Join-Path $env:ProgramData 'PrintBridge\logs'
    if (Test-Path $machineLogs) {
        $dest = Join-Path $work 'logs-service'
        $null = New-Item -ItemType Directory -Force -Path $dest
        Get-ChildItem $machineLogs -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 20 |
            ForEach-Object { Copy-Shared $_.FullName (Join-Path $dest $_.Name) }
    }

    # Session-agent logs, one folder per user profile, numbered so no user name is in a path.
    $n = 0
    foreach ($userDir in (Get-ChildItem (Join-Path $env:SystemDrive 'Users') -Directory -ErrorAction SilentlyContinue)) {
        $logs = Join-Path $userDir.FullName 'AppData\Local\PrintBridge\logs'
        if (-not (Test-Path $logs)) { continue }
        $n++
        $dest = Join-Path $work "logs-agent-user$n"
        $null = New-Item -ItemType Directory -Force -Path $dest
        Get-ChildItem $logs -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 5 |
            ForEach-Object { Copy-Shared $_.FullName (Join-Path $dest $_.Name) }
    }

    # PrintBridge entries in the Application log, and what Windows said about the service.
    try {
        Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'PrintBridge' } -MaxEvents 200 -ErrorAction Stop |
            ForEach-Object { "$($_.TimeCreated.ToString('u'))  $($_.LevelDisplayName)  $($_.Message -replace '\r?\n', ' ')" } |
            Out-File (Join-Path $work 'events-printbridge.txt') -Encoding UTF8 -Width 400
    } catch { Save 'events-printbridge.txt' "No PrintBridge entries: $($_.Exception.Message)" }
    try {
        Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager' } -MaxEvents 2000 -ErrorAction Stop |
            Where-Object { $_.Message -match 'PrintBridge|ScanBridge|Spooler|Print Spooler' } |
            Select-Object -First 100 |
            ForEach-Object { "$($_.TimeCreated.ToString('u'))  $($_.Id)  $($_.Message -replace '\r?\n', ' ')" } |
            Out-File (Join-Path $work 'events-services.txt') -Encoding UTF8 -Width 400
    } catch { }
    try {
        Get-WinEvent -LogName 'Microsoft-Windows-PrintService/Admin' -MaxEvents 50 -ErrorAction Stop |
            ForEach-Object { "$($_.TimeCreated.ToString('u'))  $($_.Id)  $($_.LevelDisplayName)  $($_.Message -replace '\r?\n', ' ')" } |
            Out-File (Join-Path $work 'events-printservice-admin.txt') -Encoding UTF8 -Width 400
    } catch { }

    Save 'repair-screen.txt' $script:Log

    $desktop = [Environment]::GetFolderPath('Desktop')
    if (-not $desktop -or -not (Test-Path $desktop)) { $desktop = $here }
    $zip = Join-Path $desktop "PrintBridge-Repair-$stamp.zip"
    try {
        Compress-Archive -Path (Join-Path $work '*') -DestinationPath $zip -Force -ErrorAction Stop
        Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
        return $zip
    } catch {
        Say "Could not make the zip ($($_.Exception.Message)). The report is in $work" 'Yellow'
        return $work
    }
}

# ================================================================== run

Write-Host ""
Say "==========================================================" 'White'
Say "  REMOTEBRIDGE - REPAIR PRINTING ON THIS SERVER" 'White'
Say "==========================================================" 'White'
Say "Started $(Get-Date -Format 'u')"

# --- 0. Right machine, right rights, right files -----------------------------------------------

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Say "This must run as an administrator. Double-click REPAIR-PRINTING.bat and click Yes." 'Red'
    exit 5
}

$os = Get-CimInstance Win32_OperatingSystem
Say "Windows: $($os.Caption) build $($os.BuildNumber)"
$role = Get-MachineRole $os
Say "This machine: $($role.Why)"
if (-not $role.IsServer) {
    Write-Host ""
    Say "STOPPED: this looks like a PC that connects OUT to the server, not the server itself." 'Red'
    Say "Nothing was changed here." 'Red'
    Say "Connect to the server with Remote Desktop, copy this folder onto ITS Desktop, and run it there." 'Red'
    exit 2
}

if (-not (Test-Path $setup)) {
    Say "STOPPED: RemoteBridge-Server.exe is not in this folder ($here)." 'Red'
    Say "Copy the WHOLE folder to the server, then double-click REPAIR-PRINTING.bat again." 'Red'
    exit 3
}
# Files from a download carry a 'came from the internet' mark that can block them from running.
# Only the kit's own three files: nothing else that happens to be in the folder is vouched for.
foreach ($f in @('RemoteBridge-Server.exe', 'REPAIR-PRINTING.bat', 'Repair-Printing.ps1')) {
    $p = Join-Path $here $f
    if (Test-Path $p) { Unblock-File -Path $p -ErrorAction SilentlyContinue }
}
try { Say "RemoteBridge-Server.exe version $((Get-Item $setup).VersionInfo.ProductVersion)" } catch { }

# --- 1. Before --------------------------------------------------------------------------------

Head "1. State before any change"
$before = Get-State
$beforeText = Format-State $before
foreach ($l in $beforeText) { Say $l 'DarkGray' }
Save 'state-before.txt' $beforeText
if (Test-RestartPending) { Note "Windows" "already has a restart pending from earlier updates" }

# --- 2. Known causes, fixed before the install --------------------------------------------------

Head "2. Fixing known causes"
$canInstall = $true
if (-not (Repair-Spooler)) { $canInstall = $false }
if ($canInstall -and -not (Repair-Xps)) { $canInstall = $false }
if ($canInstall -and -not (Wait-ServiceGone)) { $canInstall = $false }
if ($canInstall) { Ok "Prerequisites" "Print Spooler running, XPS Services and driver present" }

# --- 3. Install, printing only ------------------------------------------------------------------

Head "3. Installing printing (scanning is not touched)"
$result = $null
if ($canInstall) {
    $result = Invoke-Install 1
    if ($result.Code -ne 0) {
        Say "The first attempt failed. Checking for a known cause and trying once more." 'Yellow'
        $fixed = (Repair-Spooler) -and (Repair-Xps) -and (Wait-ServiceGone)
        if ($fixed -and -not $script:Restart) {
            Start-Sleep -Seconds 3
            $result = Invoke-Install 2
        }
    }
    if ($result.Code -eq 0) { Ok "Installer" "finished" } else { Bad "Installer" "failed (exit code $($result.Code)); its own words are above" }
} else {
    Say "Skipped: a cause above has to be dealt with first." 'Yellow'
}

# --- 4. Verify ------------------------------------------------------------------------------

Head "4. Checking the result"

$svc = Get-ServiceState $ServiceName
if ($svc.Exists -and $svc.Status -ne 'Running') {
    Say "The service exists but is $($svc.Status); starting it..." 'Yellow'
    try { Start-Service $ServiceName -ErrorAction Stop } catch { Say "  $($_.Exception.Message)" 'DarkYellow' }
    Start-Sleep -Seconds 3
    $svc = Get-ServiceState $ServiceName
}

# The service makes the pipe and starts the agents a moment after it starts.
for ($i = 0; $i -lt 15; $i++) {
    $after = Get-State
    if ($after.SpoolPipe -and ($after.Agents -ge $after.RdpSessions)) { break }
    Start-Sleep -Seconds 1
}
$after = Get-State
$afterText = Format-State $after
Save 'state-after.txt' $afterText

if (-not $after.Print.Exists)              { Bad "PrintBridge service" "is not installed" }
elseif ($after.Print.Status -ne 'Running') { Bad "PrintBridge service" "is $($after.Print.Status)" }
else                                       { Ok  "PrintBridge service" "running" }
if ($after.Print.Exists) {
    if ($after.Print.StartMode -ne 'Auto')          { Bad "Service start" "$($after.Print.StartMode), should be Automatic" }
    if ($after.Print.Account -notmatch 'LocalSystem') { Bad "Service account" "$($after.Print.Account), should be LocalSystem" }
}

if (-not $after.PrinterExists) { Bad "Printer PrintBridge" "missing" }
else {
    if ($after.PrinterDriver -ne $DriverName) { Bad "Printer driver" "[$($after.PrinterDriver)], should be $DriverName" }
    elseif ($after.PrinterPort -ne $PortName) { Bad "Printer port" "[$($after.PrinterPort)], should be $PortName" }
    elseif ($after.PrinterShared)             { Bad "Printer" "is shared; it must not be" }
    else                                      { Ok  "Printer PrintBridge" "driver and port correct, not shared" }
}
if ($after.PortExists) { Ok "Port" $PortName } else { Bad "Port" "$PortName missing" }
if ($after.SpoolPipe)  { Ok "Spool pipe" "served by the service" } else { Bad "Spool pipe" "not being served" }

if ($after.RdpSessions -eq 0) {
    Note "Session agents" "nobody is connected by Remote Desktop right now, so none are expected"
} elseif ($after.Agents -ge $after.RdpSessions) {
    Ok "Session agents" "$($after.Agents) for $($after.RdpSessions) Remote Desktop session(s)"
} else {
    Note "Session agents" "$($after.Agents) for $($after.RdpSessions) Remote Desktop session(s); users without one should sign out and back in"
}
if (-not $after.EventSource) { Note "Event-log source" "PrintBridge is not registered" }

# Scanning must be exactly as it was.
if ($before.Scan.Exists -eq $after.Scan.Exists -and $before.Scan.Status -eq $after.Scan.Status) {
    Ok "Scanning" "unchanged (ScanBridge service: $($after.Scan.Status))"
} else {
    Bad "Scanning" "ScanBridge service was $($before.Scan.Status), is now $($after.Scan.Status)"
}

if ($script:Restart -or (Test-RestartPending)) { $script:Restart = $true }

# --- 5. Default printer --------------------------------------------------------------------

Head "5. Default printer"
if ($after.Print.Exists) {
    $current = (Get-ItemProperty $SettingsKey -Name $DefaultValue -ErrorAction SilentlyContinue)
    $on = (-not $current) -or ($current.$DefaultValue -ne 0)
    if ($on) {
        Say "PrintBridge becomes each user's DEFAULT printer when they sign in. (Recommended.)"
        $answer = ''
        if (-not $NoQuestions) { $answer = Read-Host "  To turn that off, type N then Enter. To keep it, just press Enter" }
        if ($answer -match '^\s*n') {
            $null = New-Item -Path $SettingsKey -Force -ErrorAction SilentlyContinue
            Set-ItemProperty -Path $SettingsKey -Name $DefaultValue -Value 0 -Type DWord
            Ok "Default printer" "turned OFF: PrintBridge will no longer be made the default"
        } else {
            Ok "Default printer" "kept ON"
        }
    } else {
        Say "PrintBridge is NOT made the default printer at sign-in (setting is 0)."
    }
    Say "Change it any time: HKLM\SOFTWARE\PrintBridge\SetDefaultPrinter  (1 = on, 0 = off)." 'DarkGray'
}

# --- 6. Verdict, then the report (so the saved screen includes the verdict) --------------------

Save 'state-after.txt' (Format-State (Get-State))

Write-Host ""
Say "==========================================================" 'White'
if ($script:Fails.Count -eq 0) {
    Say "  PASS - printing is installed and running on this server." 'Green'
    Say "==========================================================" 'White'
    Say "Next step:" 'White'
    Say "  1. Each user: sign out of Remote Desktop and sign back in (with mstsc)." 'White'
    Say "  2. Print one page to the printer 'PrintBridge'. It should come out on the PC's printer." 'White'
    Say "  3. If it does not, send the report file named below." 'White'
} else {
    Say "  FAIL - printing is NOT working yet." 'Red'
    Say "==========================================================" 'White'
    foreach ($f in $script:Fails) { Say "  - $f" 'Red' }
    Say "Next step:" 'White'
    if ($script:Restart) {
        Say "  Windows needs a RESTART to finish. This tool does not restart the server." 'Yellow'
        Say "  Restart the server when it suits you, then double-click REPAIR-PRINTING.bat again." 'Yellow'
    } else {
        Say "  Send the report file named below. Nothing else needs to be done on the server now." 'White'
    }
}
Say "Scanning was not changed by this tool." 'DarkGray'

$zip = Write-Report
Write-Host ""
Write-Host "  Report: $zip" -ForegroundColor Cyan

if ($script:Fails.Count -eq 0) { exit 0 } else { exit 1 }
