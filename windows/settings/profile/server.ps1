function Set-ServerMode {
    param([switch]$DryRun)
    $scriptPath = "$HOME\workspace\My_init_setting\windows\settings\Set-ServerMode.ps1"
    if (Test-Path $scriptPath) {
        & $scriptPath @PSBoundParameters
    } else {
        Write-Host "Error: Could not find $scriptPath" -ForegroundColor Red
    }
}

function Enable-TailnetPort {
    param(
        [ValidateRange(1,65535)]
        [int]$Port = 22,

        [ValidateSet('TCP','UDP')]
        [string]$Protocol = 'TCP'
    )

    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        Write-Error "Administrator privileges required. Please reopen PowerShell as Administrator."
        return
    }

    # Auto-detect the tailnet range from this machine's current Tailscale IP
    $tailscaleIp = (tailscale ip -4 2>$null | Select-Object -First 1)
    if (-not $tailscaleIp) {
        Write-Error "Could not retrieve Tailscale IP. Please check that Tailscale is running."
        return
    }

    $octets = $tailscaleIp.Trim() -split '\.'
    $maskedSecondOctet = [int]$octets[1] -band 0xC0
    $tailnetCidr = "{0}.{1}.0.0/10" -f $octets[0], $maskedSecondOctet

    try {
        New-NetFirewallRule -DisplayName "Allow $Protocol $Port (Tailnet only)" -Direction Inbound -Protocol $Protocol -LocalPort $Port -RemoteAddress $tailnetCidr -Action Allow -ErrorAction Stop | Out-Null
    } catch {
        Write-Error "Failed to create firewall rule: $($_.Exception.Message)"
        return
    }

    Write-Host "Firewall rule created: $Protocol $Port allowed from $tailnetCidr (detected via $tailscaleIp)" -ForegroundColor Green
}

function Get-TailnetPorts {
    $rules = Get-NetFirewallRule -DisplayName "Allow * (Tailnet only)" -ErrorAction SilentlyContinue
    if (-not $rules) {
        Write-Host "No tailnet-only firewall rules found." -ForegroundColor DarkGray
        return
    }

    $rules | ForEach-Object {
        $portFilter = $_ | Get-NetFirewallPortFilter
        $addressFilter = $_ | Get-NetFirewallAddressFilter
        [PSCustomObject]@{
            DisplayName   = $_.DisplayName
            Protocol      = $portFilter.Protocol
            LocalPort     = $portFilter.LocalPort
            RemoteAddress = $addressFilter.RemoteAddress -join ','
            Direction     = $_.Direction
            Enabled       = $_.Enabled
        }
    } | Format-Table -AutoSize
}

function Get-ServerMode {
    <#
    .SYNOPSIS
        Show the current state of the 24/7 server settings applied by Set-ServerMode.ps1.
    .DESCRIPTION
        Checks power plan, sleep, lid action, Windows Update, sshd and Tailscale
        against their expected values and prints a checklist. Read-only (no changes).
    #>
    [CmdletBinding()]
    param()

    function Write-Check([string]$Label, [bool]$Ok, [string]$Detail) {
        $mark  = if ($Ok) { '[OK]' } else { '[--]' }
        $color = if ($Ok) { 'Green' } else { 'Yellow' }
        Write-Host ('  {0,-4} {1,-34} {2}' -f $mark, $Label, $Detail) -ForegroundColor $color
    }

    function Get-PowerIndex([string]$SubGroup, [string]$Setting) {
        # powercfg output is localized, so key on the AC/DC token plus the
        # trailing hex value instead of the English "Power Setting Index" label.
        $out = powercfg /query SCHEME_CURRENT $SubGroup $Setting 2>$null
        $r = [pscustomobject]@{ AC = $null; DC = $null }
        foreach ($line in $out) {
            if ($line -match '(0x[0-9a-fA-F]+)\s*$') {
                $val = [Convert]::ToInt64($Matches[1], 16)
                if ($line -match '(?i)(^|\s)AC(\s|$)')     { $r.AC = $val }
                elseif ($line -match '(?i)(^|\s)DC(\s|$)') { $r.DC = $val }
            }
        }
        return $r
    }

    Write-Host ''
    Write-Host '=== Server mode settings status ===' -ForegroundColor Cyan

    # Power plan
    $active     = ((powercfg /getactivescheme) -join ' ').Trim()
    $activeGuid = if ($active -match '([0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})') { $Matches[1] } else { $active }
    Write-Check 'High performance power plan' ($activeGuid -eq '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c') $activeGuid

    # Sleep (STANDBYIDLE)
    $sleep = Get-PowerIndex 'SUB_SLEEP' 'STANDBYIDLE'
    Write-Check 'Sleep disabled (AC/DC)' (($sleep.AC -eq 0) -and ($sleep.DC -eq 0)) "AC=$($sleep.AC) DC=$($sleep.DC) (0=disabled)"

    # Hibernation feature
    $hibOff = -not (Test-Path (Join-Path $env:SystemRoot 'hiberfil.sys'))
    Write-Check 'Hibernation feature OFF' $hibOff $(if ($hibOff) { 'no hiberfil.sys' } else { 'hiberfil.sys present' })

    # Lid close action (LIDACTION)
    $lid = Get-PowerIndex 'SUB_BUTTONS' '5ca83367-6e45-459f-a27b-476b1d01c936'
    Write-Check 'Lid close -> do nothing (AC/DC)' (($lid.AC -eq 0) -and ($lid.DC -eq 0)) "AC=$($lid.AC) DC=$($lid.DC) (0=do nothing)"

    # Windows Update policy
    $auPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
    $noAuto = (Get-ItemProperty -Path $auPath -Name 'NoAutoUpdate' -ErrorAction SilentlyContinue).NoAutoUpdate
    Write-Check 'WU auto-update policy disabled' ($noAuto -eq 1) "NoAutoUpdate=$noAuto"

    foreach ($svcName in 'wuauserv', 'UsoSvc') {
        $s = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if ($s) {
            Write-Check "$svcName disabled" ($s.StartType -eq 'Disabled') "StartType=$($s.StartType) Status=$($s.Status)"
        } else {
            Write-Check "$svcName disabled" $false 'not found'
        }
    }

    # sshd
    $sshd = Get-Service -Name 'sshd' -ErrorAction SilentlyContinue
    if ($sshd) {
        Write-Check 'sshd automatic & running' (($sshd.StartType -eq 'Automatic') -and ($sshd.Status -eq 'Running')) "StartType=$($sshd.StartType) Status=$($sshd.Status)"
    } else {
        Write-Check 'sshd' $false 'not installed'
    }

    # Tailscale
    $ts = Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue
    if ($ts) {
        Write-Check 'Tailscale automatic' ($ts.StartType -eq 'Automatic') "StartType=$($ts.StartType) Status=$($ts.Status)"
    } else {
        Write-Check 'Tailscale' $false 'service not found'
    }

    Write-Host ''
}
Set-Alias -Name servermode -Value Get-ServerMode
