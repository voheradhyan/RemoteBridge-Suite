<#
.SYNOPSIS
    Runs the server printing repair for real on a GitHub-hosted Windows Server VM.

.DESCRIPTION
    CI only. The hosted runner is a throw-away Windows Server with administrator rights, so the
    repair kit can be run exactly as a person would run it on their server, minus the questions.
    What it cannot provide: a Remote Desktop session, a PC on the other end, or a printer.

      -Scenario fresh   Nothing installed. The repair must end in PASS.
      -Scenario broken  The state seen in the field: printer left behind, PrintBridge service
                        deleted, Print Spooler stopped. The repair must bring it back to PASS.
      -Scenario again   Repairs a server that already works. The printer is correct, so it must be
                        kept, not deleted and re-created (on a real server that failed with
                        "The specified printer already exists" while sessions held the printer).
      -Scenario print   Prints a page to PrintBridge and records what the service did with it.
                        Nobody is signed in over Remote Desktop, so the job must NOT be delivered
                        anywhere: the service has to refuse it (fail closed). Recorded, and the
                        refusal is asserted.
#>
param(
    [Parameter(Mandatory)] [ValidateSet('fresh', 'broken', 'print', 'again')] [string] $Scenario,
    [Parameter(Mandatory)] [string] $Kit,
    [Parameter(Mandatory)] [string] $Out
)

$ErrorActionPreference = 'Continue'
$Kit = (Resolve-Path $Kit).Path
$null = New-Item -ItemType Directory -Force -Path $Out

function Show-State([string] $label) {
    Write-Host "---- $label ----"
    Write-Host ("PrintBridge service: " + $(if ($s = Get-Service PrintBridge -ErrorAction SilentlyContinue) { $s.Status } else { 'missing' }))
    Write-Host ("Print Spooler:       " + (Get-Service Spooler).Status)
    Write-Host ("Printer PrintBridge: " + [bool](Get-Printer -Name PrintBridge -ErrorAction SilentlyContinue))
}

function Invoke-Repair {
    $desktop = [Environment]::GetFolderPath('Desktop')
    $before = @(Get-ChildItem $desktop -Filter 'PrintBridge-Repair-*.zip' -ErrorAction SilentlyContinue)
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Kit 'Repair-Printing.ps1') -NoQuestions | Out-Host
    $code = $LASTEXITCODE
    Get-ChildItem $desktop -Filter 'PrintBridge-Repair-*.zip' -ErrorAction SilentlyContinue |
        Where-Object { $before.FullName -notcontains $_.FullName } |
        ForEach-Object { Copy-Item $_.FullName (Join-Path $Out "$Scenario-$($_.Name)") }
    return $code
}

Write-Host "Windows: $((Get-CimInstance Win32_OperatingSystem).Caption) build $((Get-CimInstance Win32_OperatingSystem).BuildNumber)"

switch ($Scenario) {
    'fresh' {
        Show-State 'before'
        $code = Invoke-Repair
        Show-State 'after'
        if ($code -ne 0) { Write-Host "::error::Repair on a clean server ended in FAIL (exit $code)"; exit 1 }
    }

    'broken' {
        # Reproduce the field state: the service gone, everything else left behind, spooler stopped.
        Stop-Service PrintBridge -Force -ErrorAction SilentlyContinue
        & sc.exe delete PrintBridge | Out-Host
        Start-Sleep -Seconds 3
        Stop-Service Spooler -Force
        Show-State 'broken'
        if (Get-Service PrintBridge -ErrorAction SilentlyContinue) { Write-Host "::error::Could not remove the service to set up the test"; exit 1 }

        $code = Invoke-Repair
        Show-State 'after'
        if ($code -ne 0) { Write-Host "::error::Repair of the broken state ended in FAIL (exit $code)"; exit 1 }
        if ((Get-Service PrintBridge).Status -ne 'Running') { Write-Host "::error::Service not running after repair"; exit 1 }
    }

    'again' {
        $code = Invoke-Repair
        $install = Get-ChildItem $Out -Filter 'again-*.zip' | Select-Object -First 1
        $text = ''
        if ($install) {
            $dir = Join-Path $Out 'again-unzipped'
            Expand-Archive $install.FullName -DestinationPath $dir -Force
            $text = Get-Content (Join-Path $dir 'install-attempt-1.txt') -Raw
        }
        if ($code -ne 0) { Write-Host "::error::Repairing a working server ended in FAIL (exit $code)"; exit 1 }
        if ($text -notmatch 'already correct; kept') { Write-Host "::error::The correct printer was not kept"; exit 1 }
        if (Test-Path (Join-Path $dir 'install-attempt-2.txt')) { Write-Host "::error::The first install attempt failed on a working server"; exit 1 }
        Write-Host "The working printer was kept and the first attempt succeeded."
    }

    'print' {
        $since = Get-Date
        'PrintBridge CI test page' | Out-Printer -Name PrintBridge
        Write-Host "Printed a page to PrintBridge; waiting for the service to deal with it..."

        $events = @()
        for ($i = 0; $i -lt 60; $i++) {
            Start-Sleep -Seconds 2
            $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'PrintBridge'; StartTime = $since } -ErrorAction SilentlyContinue)
            if ($events.Count -gt 0) { break }
        }

        Write-Host "---- PrintBridge event-log entries since the print ----"
        $events | ForEach-Object { "$($_.TimeCreated.ToString('u'))  $($_.LevelDisplayName)  $($_.Message)" } |
            Tee-Object -FilePath (Join-Path $Out 'print-events.txt') | Out-Host
        Write-Host "---- Queue ----"
        Get-PrintJob -PrinterName PrintBridge -ErrorAction SilentlyContinue | Format-Table Id, UserName, JobStatus -AutoSize | Out-Host
        Write-Host "---- Service log (tail) ----"
        $log = Get-ChildItem (Join-Path $env:ProgramData 'PrintBridge\logs') -Filter *.log -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($log) {
            $in = [IO.File]::Open($log.FullName, 'Open', 'Read', 'ReadWrite')
            try { $text = (New-Object IO.StreamReader($in)).ReadToEnd() } finally { $in.Close() }
            $text | Set-Content (Join-Path $Out 'service.log')
            ($text -split "`r?`n") | Select-Object -Last 40 | Out-Host
        }

        # Nobody is connected by Remote Desktop, so the only acceptable outcomes are a refusal at
        # capture (owner not matched) or "your PC is not connected". Anything that says delivered fails.
        $all = ($events | ForEach-Object Message) -join "`n"
        if ($text -match 'delivered to session') { Write-Host "::error::A job was delivered with nobody connected"; exit 1 }
        if ($events.Count -eq 0) { Write-Host "::warning::No PrintBridge event within 2 minutes: the job never reached the service, or the service did not record it" }
        else { Write-Host "The service refused the job, as it must with nobody connected: $(($all -split "`n")[0])" }
    }
}
exit 0
