# Installs the Blypso agent on a 64-bit Windows machine.
#
# In a PowerShell window opened with "Run as administrator":
#   & ([scriptblock]::Create((irm https://raw.githubusercontent.com/Seafinai/blypso-install/main/agent.ps1))) -Server https://HOST:8443 -CaSha256 FINGERPRINT -Token TOKEN
#
# Blypso shows the whole line, with your server's values, under Install agent. Without a
# token, the script asks for one. A machine that is already paired stays paired
# and doesn't use the token, so the line can run on many machines.
#
# What it does: downloads one archive and checks it against the SHA-256 written
# below, makes two services that run without admin rights (one reads
# counters, service states and the event log, one renews the certificate and
# downloads updates), and pairs with your server. Updates come from your server.
# A third service installs them, only if Blypso's signature is right, and goes
# back if one doesn't work.
# To remove everything again, use Installed apps in Settings, or run uninstall.ps1.
[CmdletBinding()]
param(
    [string]$Server,
    [string]$CaSha256,
    [string]$Token,
    # Unattended install: read the token from this file, then delete it.
    [string]$TokenFile,
    # Pair again even if this machine is already paired.
    [switch]$PairAgain,
    # Never update by itself. -AutoUpdate turns that on again.
    [switch]$NoUpdate,
    [switch]$AutoUpdate,
    # Download from a mirror. The checksum still applies.
    [string]$BaseUrl = 'https://github.com/Seafinai/blypso-install/releases/download/test',
    # Take the archive from this file instead: the setup file brings it along. The checksum still applies.
    [string]$Archive
)

& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'

    $version = '0.2.14'
    $sha256 = '3c9377946d2de8cf225759111e793f9eca89e08409b3bd45e5875a67b45c0e9f'
    $app = Join-Path $env:ProgramFiles 'Blypso Agent'
    $identity = Join-Path $app 'identity'
    $queue = Join-Path $app 'queue'
    $update = Join-Path $app 'update'
    $helper = Join-Path $app 'bin\blypso-agent-helper.exe'
    $listed = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\BlypsoAgent'
    $eventSource = 'HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\BlypsoAgent'
    $jobSource = 'HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\BlypsoJob'
    $jobFolder = Join-Path $env:ProgramFiles 'Blypso Job'
    $counterReaders = 'S-1-5-32-558' # Performance Monitor Users
    $services = [ordered]@{
        BlypsoAgent      = @{
            Title = 'Blypso Agent'
            About = 'Reads counters, service states and the event log, and sends them to your Blypso server.'
            Run   = "`"$app\bin\blypso-agent.exe`" --config `"file:$app\agent.yaml`""
        }
        BlypsoAgentRenew = @{
            Title = 'Blypso Agent Certificate Renewal'
            About = 'Renews the certificate that the Blypso agent signs in with, and downloads updates of the agent.'
            Run   = "`"$helper`" service --dir `"$identity`""
        }
    }

    # Runs only while there is something to install, and once when Windows starts.
    $installer = @{
        Name           = 'BlypsoAgentUpdate'
        DisplayName    = 'Blypso Agent Update'
        Description    = "Installs a downloaded update of the Blypso agent if it has Blypso's signature, and goes back if it doesn't work."
        BinaryPathName = "`"$helper`" update-service --dir `"$identity`""
        StartupType    = 'Automatic'
    }

    # Windows PowerShell 5.1 turns redirected error text of a program into an
    # exception under 'Stop'. Programs are judged by their exit code instead.
    function Get-Said([string]$Program, [string[]]$Arguments) {
        $ErrorActionPreference = 'Continue'
        & $Program @Arguments 2>&1 | ForEach-Object { "$_" }
    }

    function Invoke-Tool([string]$Program, [string[]]$Arguments) {
        $said = Get-Said $Program $Arguments
        if ($LASTEXITCODE -ne 0) { throw "$Program $($Arguments[0]) $($Arguments[1]) failed: $said" }
    }

    # Replaces whatever the folder inherited: administrators, Windows, and the accounts named here.
    function Set-Access([string]$Folder, [string[]]$Grants) {
        $rules = @('*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F') + $Grants
        Invoke-Tool 'icacls.exe' (@($Folder, '/inheritance:r', '/grant:r') + $rules)
    }

    $me = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Blypso agent: open PowerShell with "Run as administrator" and run the command again.'
    }
    if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
        throw 'Blypso agent: needs 64-bit PowerShell on 64-bit Windows (x64). There is no build for other processors yet.'
    }
    # The address goes into a settings file, so only a plain one gets through.
    if ($Server -notmatch '\Ahttps://[A-Za-z0-9.-]+(:[0-9]{1,5})?/?\z' -or -not $CaSha256) {
        throw 'Blypso agent: -Server and -CaSha256 are needed. Copy the whole command from Install agent in Blypso.'
    }
    $Server = $Server.TrimEnd('/').ToLowerInvariant()
    if ($Server -notmatch ':[0-9]+\z') { $Server += ':8443' }
    if ($TokenFile) { $TokenFile = (Resolve-Path -LiteralPath $TokenFile).ProviderPath }

    $first = -not (Test-Path $app)
    $work = Join-Path $app 'download'
    $newHelper = Join-Path $work 'files\bin\blypso-agent-helper.exe'
    $stopped = @()
    try {
        # Under Program Files, so that nothing without admin rights can swap the file after the check.
        New-Item $work -ItemType Directory -Force | Out-Null
        $zip = Join-Path $work 'agent.zip'
        if ($Archive) { Copy-Item -LiteralPath $Archive $zip -Force }
        else {
            Write-Host "Downloading the Blypso agent $version"
            # 0 is what Windows itself allows, TLS 1.3 included. Adding 1.2 to that would leave only 1.2.
            if ([int][Net.ServicePointManager]::SecurityProtocol -ne 0) {
                [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            }
            Invoke-WebRequest "$BaseUrl/blypso-agent-$version-windows-amd64.zip" -OutFile $zip -UseBasicParsing
        }
        if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne $sha256) {
            throw 'the download is not the file this script expects, so nothing was installed.'
        }
        # Not Expand-Archive: its progress bar ignores the setting above and fails without a console window.
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        if (Test-Path "$work\files") { Remove-Item "$work\files" -Recurse -Force }
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, "$work\files")

        New-Item "$app\bin", $identity, $queue, $update -ItemType Directory -Force | Out-Null
        $running = Get-Service $installer.Name -ErrorAction SilentlyContinue

        # An uninstall may have left this for the next restart. It would take the new accounts' profiles.
        Get-ScheduledTask 'BlypsoAgentCleanup' -ErrorAction SilentlyContinue | Unregister-ScheduledTask -Confirm:$false
        foreach ($name in $services.Keys) {
            $service = $services[$name]
            if (-not (Get-Service $name -ErrorAction SilentlyContinue)) {
                New-Service $name -BinaryPathName $service.Run -DisplayName $service.Title -Description $service.About -StartupType Automatic | Out-Null
            }
            # An account of its own, without a password or admin rights, and only the one privilege every program has.
            Invoke-Tool 'sc.exe' 'config', $name, 'obj=', "NT SERVICE\$name", 'start=', 'delayed-auto'
            Invoke-Tool 'sc.exe' 'sidtype', $name, 'unrestricted'
            Invoke-Tool 'sc.exe' 'privs', $name, 'SeChangeNotifyPrivilege'
            Invoke-Tool 'sc.exe' 'failure', $name, 'reset=', '86400', 'actions=', 'restart/10000/restart/60000/restart/300000'
        }
        if (-not $running) { New-Service @installer | Out-Null }
        # The account that downloads may start it, and nothing else. It decides for itself what it installs.
        $sid = (New-Object Security.Principal.NTAccount 'NT SERVICE\BlypsoAgentRenew').Translate([Security.Principal.SecurityIdentifier]).Value
        Invoke-Tool 'sc.exe' 'sdset', $installer.Name, "D:(A;;CCLCSWRPWPDTLOCRRC;;;SY)(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)(A;;CCLCSWLOCRRC;;;IU)(A;;CCLCSWLOCRRC;;;SU)(A;;RP;;;$sid)"
        Set-Access $update 'NT SERVICE\BlypsoAgentRenew:(OI)(CI)M'
        if ($NoUpdate) { New-Item "$app\no-update" -ItemType File -Force | Out-Null }
        if ($AutoUpdate -and (Test-Path "$app\no-update")) { Remove-Item "$app\no-update" -Force }
        Set-Access $identity 'NT SERVICE\BlypsoAgentRenew:(OI)(CI)M', 'NT SERVICE\BlypsoAgent:(OI)(CI)R'
        Set-Access $queue 'NT SERVICE\BlypsoAgent:(OI)(CI)M'
        $group = (New-Object Security.Principal.SecurityIdentifier $counterReaders).Translate([Security.Principal.NTAccount]).Value.Split('\')[-1]
        # Error 1378: it is in the group already.
        $said = Get-Said 'net.exe' 'localgroup', $group, 'NT SERVICE\BlypsoAgent', '/add'
        if ($LASTEXITCODE -ne 0 -and "$said" -notmatch '1378') { throw "can't let the agent read counters: $said" }

        # Before anything of an agent that is already here is stopped or replaced: when
        # this fails, that agent keeps running, with its own settings and certificate.
        $status = @(Get-Said $newHelper 'status', '--dir', $identity)
        $paired = -not $PairAgain -and $LASTEXITCODE -eq 0 -and ($status -match "^Server\s+$([regex]::Escape($Server))$")
        if ($paired -and ($Token -or $TokenFile)) {
            # Only if the server still knows this machine: it may have been removed there.
            Get-Said $newHelper 'renew', '--dir', $identity, '--force' | Out-Null
            $paired = $LASTEXITCODE -eq 0
        }
        if ($paired) {
            Write-Host "This machine is already paired with $Server"
        }
        else {
            $pair = 'pair', '--dir', $identity, '--server', $Server, '--ca-sha256', $CaSha256
            if ($Token) { $Token | & $newHelper @pair --token-stdin }
            elseif ($TokenFile) { Get-Content -LiteralPath $TokenFile -Raw | & $newHelper @pair --token-stdin }
            else { & $newHelper @pair }
            if ($LASTEXITCODE -ne 0) { throw 'pairing failed.' }
        }
        if ($TokenFile) { Remove-Item -LiteralPath $TokenFile -Force }

        # An update that is on its way ends by itself, one way or the other.
        if ($running) { $running.WaitForStatus('Stopped', [TimeSpan]::FromMinutes(15)) }
        foreach ($name in $services.Keys) {
            if ((Get-Service $name).Status -ne 'Stopped') {
                $stopped += $name
                # Stop-Service gives up after two seconds on one that is busy.
                Stop-Service $name -Force -ErrorAction SilentlyContinue
                (Get-Service $name).WaitForStatus('Stopped', '00:01:30')
            }
        }
        foreach ($file in 'bin\blypso-agent.exe', 'bin\blypso-agent-helper.exe', 'uninstall.ps1') {
            foreach ($try in 1..20) {
                try { Copy-Item "$work\files\$file" "$app\$file" -Force; break }
                catch { if ($try -eq 20) { throw }; Start-Sleep -Milliseconds 500 }
            }
        }
        # In a folder of its own: scheduled jobs start through it. One that is running keeps the old file open.
        New-Item $jobFolder -ItemType Directory -Force | Out-Null
        Remove-Item "$jobFolder\*.old" -Force -ErrorAction SilentlyContinue
        if (Test-Path "$jobFolder\blypso-job.exe") {
            Move-Item "$jobFolder\blypso-job.exe" "$jobFolder\$([guid]::NewGuid()).old"
        }
        Copy-Item "$work\files\bin\blypso-job.exe" "$jobFolder\blypso-job.exe"
        Copy-Item "$work\files\LICENSE.txt", "$work\files\NOTICE.txt" $app -Force
        $settings = [IO.File]::ReadAllText("$work\files\agent.yaml").Replace('__SERVER__', $Server).Replace('C:\Program Files\Blypso Agent', $app)
        [IO.File]::WriteAllText("$app\agent.yaml", $settings)

        # So that Event Viewer shows what the agent and scheduled jobs write there.
        foreach ($source in $eventSource, $jobSource) {
            New-Item $source -Force | Out-Null
            Set-ItemProperty $source EventMessageFile '%SystemRoot%\System32\EventCreate.exe' -Type ExpandString
            Set-ItemProperty $source TypesSupported 7 -Type DWord
        }

        New-Item $listed -Force | Out-Null
        $entry = @{
            DisplayName     = 'Blypso Agent'
            DisplayVersion  = $version
            Publisher       = 'Seafin'
            InstallLocation = $app
            DisplayIcon     = "$app\bin\blypso-agent-helper.exe"
        }
        # Read as text, so that a policy on script files can't stop it. -Ask: with windows, and the administrator prompt.
        $remove = "powershell.exe -NoProfile -WindowStyle Hidden -Command `"& ([scriptblock]::Create([IO.File]::ReadAllText('$app\uninstall.ps1')))"
        $entry.UninstallString = "$remove -Ask`""
        $entry.QuietUninstallString = "$remove`""
        foreach ($name in $entry.Keys) { Set-ItemProperty $listed $name $entry[$name] }
        foreach ($name in 'NoModify', 'NoRepair') { Set-ItemProperty $listed $name 1 -Type DWord }

        Start-Service BlypsoAgent
        Start-Sleep -Seconds 3
        if ((Get-Service BlypsoAgent).Status -ne 'Running') { throw 'the service BlypsoAgent did not start. The Application event log says why.' }
        # Last, because it can find a newer version at once, and that update stops both services.
        Start-Service BlypsoAgentRenew
        $stopped = @()
        Write-Host 'Done. This machine shows up in Blypso within two minutes.'
        Write-Host "To remove it: Settings > Apps, or $app\uninstall.ps1"
    }
    catch {
        $why = $_.Exception.Message
        if ($first) {
            Write-Host 'The install did not finish. Taking it out again.'
            $undo = Join-Path $work 'files\uninstall.ps1'
            if (Test-Path $undo) { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $undo | Out-Null }
            if (Test-Path $app) { Remove-Item $app -Recurse -Force -ErrorAction SilentlyContinue }
        }
        throw "Blypso agent: $why"
    }
    finally {
        # A failed or interrupted update must not leave the machine unwatched.
        if ($stopped -and -not $first) { Start-Service $stopped -ErrorAction Continue }
        if (Test-Path $work) { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
