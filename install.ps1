# Installs the Blypso server on 64-bit Windows 10, 11 or Windows Server 2019 and newer.
#
# In a PowerShell window opened with "Run as administrator":
#   irm https://raw.githubusercontent.com/Seafinai/blypso-install/main/install.ps1 | iex
#
# With your own settings:
#   & ([scriptblock]::Create((irm https://raw.githubusercontent.com/Seafinai/blypso-install/main/install.ps1))) -Address monitor.example.com
#
# What it does: downloads the setup file, checks it against the SHA-256 written
# below, and runs it without questions. Run it again to update; your data stays.
# To remove Blypso, use Installed apps in Settings.
[CmdletBinding()]
param(
    # Name or IP address that other computers reach this one by. Empty: its own IP address.
    [ValidatePattern('\A[A-Za-z0-9.-]*\z')][string]$Address = '',
    # More names or IP addresses that this computer is reached by, for the certificates.
    [ValidatePattern('\A[A-Za-z0-9.-]+\z')][string[]]$Names = @(),
    # Port for browsers (HTTPS). 0: the one in use, or 8440.
    [ValidateRange(0, 65535)][int]$WebPort = 0,
    # Port that agents report to. 0: the one in use, or 8443.
    [ValidateRange(0, 65535)][int]$GatewayPort = 0,
    # Don't open the two ports in Windows Firewall. An update leaves the firewall as it is.
    [switch]$NoFirewall,
    # Don't install the agent on this computer, or don't update it. An update never adds one.
    [switch]$NoAgent,
    # Download from a mirror. The checksum still applies.
    [string]$BaseUrl = 'https://github.com/Seafinai/blypso-install/releases/download/v0.2.13'
)

& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $version = '0.2.13'
    $sha256 = '2660b7dd94d5d2cd30acfa0f92fd99dee54a80b5c6a098209a6d6acf838593ab'

    $me = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Blypso: open PowerShell with "Run as administrator" and run the command again.'
    }
    if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
        throw 'Blypso: needs 64-bit PowerShell on 64-bit Windows (x64).'
    }
    if ([Environment]::OSVersion.Version.Build -lt 17763) {
        throw 'Blypso: needs Windows 10 version 1809, Windows Server 2019, or newer.'
    }
    # The setup checks this too, but only after the download.
    $first = -not (Get-Service BlypsoService -ErrorAction SilentlyContinue)
    if ($first -and (Get-NetTCPConnection -LocalPort 8080 -State Listen -ErrorAction SilentlyContinue)) {
        throw 'Blypso: another program on this computer uses port 8080, which Blypso needs. Close it and run the command again.'
    }

    # Under Program Files, so that nothing without admin rights can swap the file after the check.
    $work = Join-Path $env:ProgramFiles "Blypso Setup $([guid]::NewGuid().ToString('N'))"
    $log = Join-Path $env:SystemRoot 'Temp\blypso-setup.log'
    try {
        New-Item $work -ItemType Directory | Out-Null
        Write-Host "Downloading Blypso $version"
        # 0 is what Windows itself allows, TLS 1.3 included. Adding 1.2 to that would leave only 1.2.
        if ([int][Net.ServicePointManager]::SecurityProtocol -ne 0) {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        }
        $setup = Join-Path $work 'blypso-setup.exe'
        Invoke-WebRequest "$BaseUrl/blypso-server-$version-windows-x64.exe" -OutFile $setup -UseBasicParsing
        if ((Get-FileHash $setup -Algorithm SHA256).Hash -ne $sha256) {
            throw 'the download is not the file this script expects, so nothing was installed.'
        }
        Write-Host 'Installing. This takes a few minutes.'
        $options = @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$log`"")
        if ($Address) { $options += "/ADDRESS=$Address" }
        if ($Names) { $options += "/NAMES=$($Names -join ',')" }
        if ($WebPort) { $options += "/WEBPORT=$WebPort" }
        if ($GatewayPort) { $options += "/GATEWAYPORT=$GatewayPort" }
        if ($NoFirewall) { $options += '/NOFIREWALL' }
        if ($NoAgent) { $options += '/NOAGENT' }
        $run = Start-Process $setup -ArgumentList $options -Wait -PassThru
        if ($run.ExitCode -ne 0) {
            $why = Select-String -LiteralPath $log -Pattern 'Not done: (.+)$' -ErrorAction SilentlyContinue | Select-Object -Last 1
            if ($why) { throw ($why.Matches[0].Groups[1].Value -replace '/WEBPORT=', '-WebPort ' -replace '/GATEWAYPORT=', '-GatewayPort ') }
            throw "the setup ended with code $($run.ExitCode)."
        }
        Write-Host 'Blypso is running.'
        $why = Select-String -LiteralPath $log -Pattern 'The agent was not installed on this computer: .+$' -ErrorAction SilentlyContinue | Select-Object -Last 1
        if ($why) { Write-Host "$($why.Matches[0].Value) To try again, use Install agent in Blypso." }
        $why = Select-String -LiteralPath $log -Pattern "Agent update failed: .+" -ErrorAction SilentlyContinue | Select-Object -Last 1
        if ($why) { Write-Host $why.Matches[0].Value }
        $result = Join-Path $env:ProgramData 'Blypso\setup-result.txt'
        $link, $fingerprint, $key = Get-Content -LiteralPath $result
        Remove-Item -LiteralPath $result -Force
        Write-Host ''
        if ($link -match '/setup#') { Write-Host 'Setup link, from any computer. Works once, for 1 hour:' }
        else { Write-Host 'Address, from any computer:' }
        Write-Host "  $link"
        $port = ([uri]$link).Port
        if ($first -and -not $WebPort -and $port -ne 8440 -and (Get-NetTCPConnection -LocalPort 8440 -State Listen -ErrorAction SilentlyContinue)) {
            Write-Host "Port 8440 is used by another program, so Blypso uses $port."
        }
        Write-Host ''
        Write-Host 'Certificate SHA-256. The browser warns on the first visit: stop if it shows another one:'
        Write-Host "  $fingerprint"
        if ($key -eq 'new key') {
            Write-Host ''
            Write-Host "Recovery key. Save it outside this server: backups can't be restored on another one without it:"
            & (Join-Path $env:ProgramFiles 'Blypso\blypso.cmd') recovery-key
            if ($LASTEXITCODE -ne 0) { Write-Host '  Run "C:\Program Files\Blypso\blypso.cmd" recovery-key to see it.' }
        }
        Write-Host ''
        Write-Host 'Free and open source (Apache License 2.0). Provided as is, without warranty.'
    }
    catch {
        throw "Blypso: $($_.Exception.Message) The log is $log"
    }
    finally {
        if (Test-Path $work) { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
