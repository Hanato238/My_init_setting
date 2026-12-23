param([switch]$Update, [switch]$DryRun, [string]$Profile = '', [switch]$IncludeLocalApps,
      [switch]$Prune, [switch]$Force,
      [ValidateSet('winget', 'wingetUser', 'choco', 'npm', 'uv', 'cargo')][string[]]$Only = @(),
      [ValidateSet('private', 'remote', 'lending')][string]$Role = '',
      [string[]]$Tags = @(),
      [ValidateSet('Machine', 'User', 'All')][string]$Scope = 'All')

Set-ExecutionPolicy Bypass -Scope Process -Force

# --- Managed-package manifest ---
# Records the exact package lists applied on the last successful (non-DryRun) run so
# that -Prune can tell which packages this script previously managed but that have
# since been removed from the list files. Lives next to Start-Setup.ps1's
# install-profile.txt.
$manifestFile = "$env:LOCALAPPDATA\MyInitSetting\installed-manifest.json"

# Pure helper (no side effects) so it can be unit-tested: returns, per manager, the
# IDs present in $Previous but absent from $Current.
function Get-PrunePlan {
    param([hashtable]$Previous, [hashtable]$Current)
    $plan = @{}
    foreach ($mgr in 'winget', 'wingetUser', 'choco', 'npm', 'uv', 'cargo') {
        $old = @($Previous[$mgr])
        $new = @($Current[$mgr])
        $plan[$mgr] = @($old | Where-Object { $_ -and ($_ -notin $new) })
    }
    return $plan
}

function Read-InstalledManifest {
    if (-not (Test-Path $manifestFile)) { return $null }
    try {
        return Get-Content $manifestFile -Raw | ConvertFrom-Json
    } catch {
        Write-Warning "Could not parse manifest ${manifestFile}: $_"
        return $null
    }
}

function Save-InstalledManifest {
    param([hashtable]$Lists, [string]$ProfileName)
    if ($DryRun) { return }
    $dir = Split-Path $manifestFile
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $payload = [ordered]@{
        profile   = $ProfileName
        updatedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        winget    = @($Lists.winget)
        wingetUser = @($Lists.wingetUser)
        choco     = @($Lists.choco)
        npm       = @($Lists.npm)
        uv        = @($Lists.uv)
        cargo     = @($Lists.cargo)
    }
    $payload | ConvertTo-Json | Set-Content -Path $manifestFile -Encoding UTF8
}

# --- Package lists (fleet/packages/*.json) ---
# The target set is base.json + <role>.json + tags/<tag>.json (union, first
# occurrence wins the order). Every key is optional in each file. The legacy
# -Profile values map onto roles: Default -> private, Clinic -> lending + bartender.
$fleetPackagesDir = Join-Path $PSScriptRoot '..\..\fleet\packages'
$packageKeys      = 'winget', 'wingetUser', 'choco', 'local', 'npm', 'uv', 'cargo'

# Legacy profile name <-> role/tags. The manifest keeps recording the legacy name
# when the role/tags match one, so -Prune still lines up with existing manifests.
$legacyProfiles = [ordered]@{
    Default = @{ Role = 'private'; Tags = @() }
    Clinic  = @{ Role = 'lending'; Tags = @('bartender') }
}

function Read-PackageFile([string]$Path) {
    if (-not (Test-Path $Path)) { throw "Package list not found: $Path" }
    $json = Get-Content $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    $lists = @{}
    foreach ($key in $packageKeys) {
        # A missing key is $null, and @($null) would be a one-element array. Assigned
        # without an if-expression, which would unroll a one-element array to a scalar.
        $lists[$key] = @()
        if ($null -ne $json.$key) { $lists[$key] = @($json.$key | Where-Object { $_ }) }
    }
    return $lists
}

function Get-PackageLists([string]$RoleName, [string[]]$TagNames) {
    $files = @((Join-Path $fleetPackagesDir 'base.json'), (Join-Path $fleetPackagesDir "$RoleName.json"))
    foreach ($tag in $TagNames) { $files += Join-Path $fleetPackagesDir "tags\$tag.json" }

    $merged = @{}
    foreach ($key in $packageKeys) { $merged[$key] = @() }
    foreach ($file in $files) {
        $lists = Read-PackageFile $file
        foreach ($key in $packageKeys) {
            foreach ($id in $lists[$key]) {
                if ($id -notin $merged[$key]) { $merged[$key] += $id }
            }
        }
    }
    return $merged
}

if (-not $Role) {
    $legacy = if ($Profile -eq 'Clinic') { $legacyProfiles.Clinic } else { $legacyProfiles.Default }
    $Role = $legacy.Role
    $Tags = @($legacy.Tags) + @($Tags)
}
$Tags = @($Tags | Where-Object { $_ } | Select-Object -Unique)

$packageLists   = Get-PackageLists $Role $Tags
$wingetPackages = $packageLists.winget
$wingetUserPackages = $packageLists.wingetUser
$chocoPackages  = $packageLists.choco
$localPackages  = $packageLists.local
$npmPackages    = $packageLists.npm
$uvToolPackages = $packageLists.uv
$cargoPackages  = $packageLists.cargo

$effectiveProfile = (@($Role) + @($Tags | Sort-Object)) -join '+'
foreach ($name in $legacyProfiles.Keys) {
    $p = $legacyProfiles[$name]
    if ($p.Role -eq $Role -and ((@($p.Tags) | Sort-Object) -join '+') -eq ((@($Tags) | Sort-Object) -join '+')) {
        $effectiveProfile = $name
    }
}
Write-Host "Package set: role=$Role tags=$($Tags -join ',') (profile '$effectiveProfile')" -ForegroundColor DarkGray

$currentLists = @{
    winget = @($wingetPackages)
    wingetUser = @($wingetUserPackages)
    choco  = @($chocoPackages)
    npm    = @($npmPackages)
    uv     = @($uvToolPackages)
    cargo  = @($cargoPackages)
}

# When -Only is omitted, every manager runs (unchanged default behavior).
# -Scope splits the run for the auto-update scripts (windows/updater/): Machine is the
# SYSTEM stage (winget, choco and packages\local), User is the per-user logon stage
# (wingetUser, npm, uv, cargo and the PowerShell modules). All (default) runs both, as before.
$allManagers    = 'winget', 'wingetUser', 'choco', 'npm', 'uv', 'cargo'
$scopeManagers  = @{ Machine = @('winget', 'choco'); User = @('wingetUser', 'npm', 'uv', 'cargo'); All = $allManagers }
$activeManagers = if ($Only.Count -gt 0) { $Only } else { $allManagers }
$activeManagers = @($activeManagers | Where-Object { $_ -in $scopeManagers[$Scope] })

function Get-SkipReason([string]$Manager) {
    if ($Only.Count -gt 0 -and $Only -notcontains $Manager) { return 'not in -Only list' }
    return "not in -Scope $Scope"
}

# --- winget ---
if ($activeManagers -contains 'winget') {
    $wingetAction = if ($Update) { "Upgrading" } else { "Installing" }
    Write-Host "$wingetAction apps via Winget..." -ForegroundColor Cyan
    foreach ($pkg in $wingetPackages) {
        if ($DryRun) {
            $dryRunCmd = if ($Update) { "upgrade" } else { "install" }
            Write-Host "[DRY RUN] winget $dryRunCmd -e --id $pkg" -ForegroundColor Yellow
            continue
        }

        # winget upgrade errors out on a package that was never installed, so a
        # newly-added package still needs the install verb even during -Update.
        winget list -e --id $pkg --accept-source-agreements | Out-Null
        $isInstalled = $LASTEXITCODE -eq 0

        if ($isInstalled -and -not $Update) {
            Write-Host "$pkg is already installed, skipping." -ForegroundColor DarkGray
            continue
        }

        $wingetCmd = if ($isInstalled) { "upgrade" } else { "install" }
        $verb      = if ($isInstalled) { "Upgrading" } else { "Installing" }
        Write-Host "$verb $pkg..." -ForegroundColor Cyan
        winget $wingetCmd -e --id $pkg --accept-package-agreements --accept-source-agreements
    }
    Write-Host "$wingetAction via Winget has been finished"
} else {
    Write-Host "Skipping winget ($(Get-SkipReason 'winget'))." -ForegroundColor DarkGray
}

# --- winget, per-user installers ---
# Apps whose installer only installs for the current user (e.g. StablyAI.Orca, an
# electron-builder one-click installer that goes to %LOCALAPPDATA%\Programs). Run as
# SYSTEM they would land in the SYSTEM profile, so they belong to the User scope (the
# logon stage) and are installed with --scope user, without elevation.
if ($activeManagers -contains 'wingetUser') {
    if ($wingetUserPackages.Count -gt 0) {
        $wingetUserAction = if ($Update) { "Upgrading" } else { "Installing" }
        Write-Host "$wingetUserAction per-user apps via Winget..." -ForegroundColor Cyan
        foreach ($pkg in $wingetUserPackages) {
            if ($DryRun) {
                $dryRunCmd = if ($Update) { "upgrade -e --id $pkg (install with --scope user if missing)" } else { "install -e --id $pkg --scope user" }
                Write-Host "[DRY RUN] winget $dryRunCmd" -ForegroundColor Yellow
                continue
            }
            winget list -e --id $pkg --accept-source-agreements | Out-Null
            $isInstalled = $LASTEXITCODE -eq 0
            if ($isInstalled -and -not $Update) {
                Write-Host "$pkg is already installed, skipping." -ForegroundColor DarkGray
                continue
            }
            if ($isInstalled) {
                Write-Host "Upgrading $pkg..." -ForegroundColor Cyan
                winget upgrade -e --id $pkg --accept-package-agreements --accept-source-agreements
            } else {
                Write-Host "Installing $pkg..." -ForegroundColor Cyan
                winget install -e --id $pkg --scope user --accept-package-agreements --accept-source-agreements
                if ($LASTEXITCODE -eq -1978335216) {
                    # Manifest does not declare Scope: user (e.g. msix or single-installer inno); retry without --scope.
                    winget install -e --id $pkg --accept-package-agreements --accept-source-agreements
                }
            }
        }
        Write-Host "$wingetUserAction per-user apps via Winget has been finished"
    }
} else {
    Write-Host "Skipping per-user winget apps ($(Get-SkipReason 'wingetUser'))." -ForegroundColor DarkGray
}

# Refresh PATH and nvm env vars so subsequent commands can find nvm/npm/choco
function Update-SessionPath {
    $machinePath = [System.Environment]::GetEnvironmentVariable("PATH", "Machine")
    $userPath    = [System.Environment]::GetEnvironmentVariable("PATH", "User")
    $env:PATH    = "$machinePath;$userPath"
    foreach ($var in @("NVM_HOME", "NVM_SYMLINK")) {
        $val = [System.Environment]::GetEnvironmentVariable($var, "User")
        if (-not $val) { $val = [System.Environment]::GetEnvironmentVariable($var, "Machine") }
        if ($val) { [System.Environment]::SetEnvironmentVariable($var, $val, "Process") }
    }
    # NVM for Windows v2 installs per-user into %LOCALAPPDATA%\Author Software\nvm (with shims/).
    foreach ($nvmDir in @(
        (Join-Path $env:LOCALAPPDATA 'Author Software\nvm\shims'),
        (Join-Path $env:LOCALAPPDATA 'Author Software\nvm')
    )) {
        if ((Test-Path $nvmDir) -and ($env:PATH -notlike "*$nvmDir*")) {
            $env:PATH = "$nvmDir;$env:PATH"
        }
    }
    # rustup (Rustlang.Rustup) drops cargo here but only adds it to PATH for new shells.
    $cargoBin = "$env:USERPROFILE\.cargo\bin"
    if ((Test-Path $cargoBin) -and ($env:PATH -notlike "*$cargoBin*")) {
        $env:PATH = "$env:PATH;$cargoBin"
    }
}
if (-not $DryRun) { Update-SessionPath }

# --- Chocolatey ---
$chocoAction = if ($Update) { "Upgrading" } else { "Installing" }
$chocoCmd    = if ($Update) { "upgrade" }   else { "install" }

if ($activeManagers -contains 'choco') {
    Write-Host "$chocoAction apps via Chocolatey..." -ForegroundColor Cyan

    $chocoTargets = $chocoPackages
    if (-not $Update -and -not $DryRun) {
        $installedIds = (choco list --local-only -r) | ForEach-Object { ($_ -split '\|')[0] }
        $chocoTargets = $chocoPackages | Where-Object { $_ -notin $installedIds }
        foreach ($pkg in ($chocoPackages | Where-Object { $_ -in $installedIds })) {
            Write-Host "$pkg is already installed, skipping." -ForegroundColor DarkGray
        }
    }

    if ($DryRun) {
        $chocoPackages | ForEach-Object { Write-Host "[DRY RUN] choco $chocoCmd $_" -ForegroundColor Yellow }
    } elseif ($chocoTargets.Count -gt 0) {
        choco $chocoCmd @chocoTargets --ignore-checksums -y
    } else {
        Write-Host "No new Chocolatey packages to install." -ForegroundColor DarkGray
    }
    Write-Host "$chocoAction via Chocolatey has been finished"

    # --- Local (non-community) Chocolatey packages ---
    # Packages under packages\local\<id>\ are internal/custom apps not published to the
    # Chocolatey community repository (proprietary installers, private tools, etc.). Each
    # subfolder holds only a .nuspec + tools\*.ps1 (no bundled binaries - those are downloaded
    # at install time, or looked up in an external asset location; see
    # packages\local\README.md). Which of them to install comes from the "local" key of
    # the package lists. Opt-in via -IncludeLocalApps since some of these packages
    # (e.g. bartender) require assets to be staged on the machine beforehand.
    if ($IncludeLocalApps) {
        $localPackagesDir = Join-Path $PSScriptRoot 'packages\local'

        if ($localPackages.Count -gt 0) {
            Write-Host "$chocoAction local apps via Chocolatey..." -ForegroundColor Cyan
            $localFeedDir = Join-Path $env:TEMP 'choco-local-feed'
            if (-not $DryRun) { New-Item -ItemType Directory -Path $localFeedDir -Force | Out-Null }

            foreach ($localId in $localPackages) {
                $pkgDir = Join-Path $localPackagesDir $localId
                $nuspec = if (Test-Path $pkgDir) { Get-ChildItem -Path $pkgDir -Filter '*.nuspec' | Select-Object -First 1 }
                if (-not $nuspec) {
                    Write-Warning "No .nuspec found in $pkgDir, skipping."
                    continue
                }
                $pkgId = $nuspec.BaseName
                if ($DryRun) {
                    Write-Host "[DRY RUN] choco pack `"$($nuspec.FullName)`" --outputdirectory `"$localFeedDir`"" -ForegroundColor Yellow
                    Write-Host "[DRY RUN] choco $chocoCmd $pkgId -s `"$localFeedDir`" -y --ignore-checksums" -ForegroundColor Yellow
                } else {
                    choco pack "$($nuspec.FullName)" --outputdirectory "$localFeedDir"
                    choco $chocoCmd $pkgId -s "$localFeedDir" -y --ignore-checksums
                }
            }
            Write-Host "$chocoAction local apps via Chocolatey has been finished"
        } else {
            Write-Host "No local apps in the package lists for role '$Role'." -ForegroundColor DarkGray
        }
    } else {
        Write-Host "Skipping local apps (use -IncludeLocalApps to install bartender/orca)." -ForegroundColor DarkGray
    }
} else {
    Write-Host "Skipping choco ($(Get-SkipReason 'choco'))." -ForegroundColor DarkGray
}

# --- PowerShell modules ---
# Not tied to a specific package manager, so it only runs on a full (no -Only) run.
# Installed with -Scope CurrentUser, so it belongs to the User scope.
if ($Only.Count -eq 0 -and $Scope -ne 'Machine') {
    $psModules = @('Microsoft.PowerShell.SecretManagement', 'Microsoft.PowerShell.SecretStore', 'powershell-yaml')
    Write-Host "$(if ($Update) { 'Updating' } else { 'Installing' }) PowerShell modules..." -ForegroundColor Cyan
    if ($DryRun) {
        foreach ($mod in $psModules) {
            $verb = if ($Update) { 'Update-Module' } else { 'Install-Module' }
            Write-Host "[DRY RUN] $verb $mod" -ForegroundColor Yellow
        }
        if (-not $Update) { Write-Host "[DRY RUN] Register-SecretVault -Name LocalStore" -ForegroundColor Yellow }
    } else {
        # Bootstrap NuGet provider non-interactively so -NonInteractive runs never fail on ShouldContinue.
        if (-not (Get-PackageProvider -Name NuGet -ListAvailable -ErrorAction SilentlyContinue | Where-Object { $_.Version -ge [version]'2.8.5.201' })) {
            Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Scope CurrentUser -Force | Out-Null
        }
        foreach ($mod in $psModules) {
            $installed = Get-Module -ListAvailable -Name $mod | Sort-Object Version -Descending | Select-Object -First 1
            if (-not $installed) {
                Install-Module $mod -Scope CurrentUser -Force
            } elseif ($Update) {
                $latest = Find-Module -Name $mod -ErrorAction SilentlyContinue
                if ($latest -and ([version]$latest.Version -gt $installed.Version)) {
                    Update-Module $mod -Force
                }
            }
        }
        if (-not (Get-SecretVault -Name LocalStore -ErrorAction SilentlyContinue)) {
            Register-SecretVault -Name LocalStore -ModuleName Microsoft.PowerShell.SecretStore -DefaultVault
        }
    }
} else {
    $reason = if ($Only.Count -gt 0) { 'only runs on a full, non -Only run' } else { "not in -Scope $Scope" }
    Write-Host "Skipping PowerShell modules ($reason)." -ForegroundColor DarkGray
}

if ($activeManagers -contains 'npm') {
    # --- Node.js via nvm ---
    $nodeVersion = "22"
    Write-Host "$(if ($Update) { 'Restoring' } else { 'Installing' }) Node.js $nodeVersion via nvm..." -ForegroundColor Cyan
    # -Update still installs Node when it is missing: a new PC set up only by the
    # auto-update scripts never ran the first (non -Update) install.
    $hasNvm  = [bool](Get-Command nvm -ErrorAction SilentlyContinue)
    $hasNode = $false
    if ($hasNvm) {
        $hasNode = [bool](nvm list 2>$null | Where-Object { $_ -match "(^|\s|v)$nodeVersion\.\d+\.\d+" })
    }
    if ($DryRun) {
        if (-not $hasNode) { Write-Host "[DRY RUN] nvm install $nodeVersion" -ForegroundColor Yellow }
        Write-Host "[DRY RUN] nvm use $nodeVersion" -ForegroundColor Yellow
    } elseif ($hasNvm) {
        if (-not $hasNode) { nvm install $nodeVersion }
        nvm use $nodeVersion
        Update-SessionPath
    } else {
        Write-Warning "nvm not found on PATH; skipping Node.js $nodeVersion setup via nvm."
    }

    # --- npm global packages ---
    # npm update -g skips packages that were never installed, but plain
    # npm install -g always resolves to the latest version (installing new
    # packages and upgrading existing ones), so it is used for both cases.
    if ($npmPackages.Count -gt 0) {
        $npmAction = if ($Update) { "Upgrading" } else { "Installing" }
        Write-Host "$npmAction global npm packages..." -ForegroundColor Cyan
        if ($DryRun) {
            $npmPackages | ForEach-Object { Write-Host "[DRY RUN] npm install -g $_" -ForegroundColor Yellow }
        } elseif (-not (Get-Command npm -ErrorAction SilentlyContinue)) {
            Write-Error "npm not found on PATH; cannot install global npm packages."
        } else {
            foreach ($pkg in $npmPackages) {
                Write-Host "$npmAction $pkg..." -ForegroundColor Cyan
                npm install -g $pkg
                if ($LASTEXITCODE -ne 0) {
                    Write-Error "npm install -g $pkg failed with exit code $LASTEXITCODE."
                }
            }
            # NVM for Windows v2 shim mode: refresh global CLI shims when supported.
            if (Get-Command nvm -ErrorAction SilentlyContinue) {
                nvm reshim 2>$null | Out-Null
            }
        }
    }
} else {
    Write-Host "Skipping Node.js/npm ($(Get-SkipReason 'npm'))." -ForegroundColor DarkGray
}

# --- uv tool packages ---
# uv tool upgrade errors out on a tool that was never installed, so install
# runs first (a no-op if already present) and upgrade follows only on -Update.
if ($activeManagers -contains 'uv') {
    if ($uvToolPackages.Count -gt 0) {
        $uvAction = if ($Update) { "Upgrading" } else { "Installing" }
        Write-Host "$uvAction uv tools..." -ForegroundColor Cyan
        foreach ($pkg in $uvToolPackages) {
            if ($DryRun) {
                Write-Host "[DRY RUN] uv tool install $pkg" -ForegroundColor Yellow
                if ($Update) { Write-Host "[DRY RUN] uv tool upgrade $pkg" -ForegroundColor Yellow }
                continue
            }
            uv tool install $pkg
            if ($Update) { uv tool upgrade $pkg }
        }
        if (-not $DryRun -and (Get-Command uv -ErrorAction SilentlyContinue)) {
            $uvBin = Join-Path $env:USERPROFILE '.local\bin'
            $userPath = [System.Environment]::GetEnvironmentVariable('PATH', 'User')
            if ($userPath -notlike "*$uvBin*") { uv tool update-shell 2>$null | Out-Null }
        }
    }
} else {
    Write-Host "Skipping uv ($(Get-SkipReason 'uv'))." -ForegroundColor DarkGray
}

# --- cargo packages ---
# `cargo install` always builds the latest published version, so it doubles as
# the install and the upgrade path. Skipped when cargo is not on PATH (rustup
# missing / shell not reopened). Crates compile from source and need the MSVC
# linker in addition to the Rust toolchain. The list is currently empty - bws
# moved to packages\local\bws (prebuilt binary) to avoid that toolchain.
if ($activeManagers -contains 'cargo') {
    if ($cargoPackages.Count -gt 0) {
        $cargoAction = if ($Update) { "Upgrading" } else { "Installing" }
        Write-Host "$cargoAction cargo packages..." -ForegroundColor Cyan
        if ($DryRun) {
            $cargoPackages | ForEach-Object { Write-Host "[DRY RUN] cargo install $_ --locked" -ForegroundColor Yellow }
        } elseif (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
            Write-Warning "cargo not found on PATH; skipping cargo packages. Install Rustlang.Rustup and reopen the shell."
        } else {
            $installedCrates = cargo install --list
            foreach ($pkg in $cargoPackages) {
                $isInstalled = [bool]($installedCrates | Where-Object { $_ -match "^$([regex]::Escape($pkg)) v" })
                if ($isInstalled -and -not $Update) {
                    Write-Host "$pkg is already installed, skipping." -ForegroundColor DarkGray
                    continue
                }
                cargo install $pkg --locked
            }
        }
    }
} else {
    Write-Host "Skipping cargo ($(Get-SkipReason 'cargo'))." -ForegroundColor DarkGray
}

# --- Reconcile: remove packages dropped from the lists ---
# Only touches packages this script previously recorded as managed (in the
# manifest) that are no longer present in the current list files. Manual apps and
# anything not in the manifest are never considered. Opt-in via -Prune.
$pruneResults = @()
function Add-PruneResult([string]$Pkg, [string]$Status, [string]$Message) {
    $script:pruneResults += @{ Pkg = $Pkg; Status = $Status; Message = $Message }
}

function Test-PackageInstalled([string]$Manager, [string]$Id) {
    switch ($Manager) {
        { $_ -in 'winget', 'wingetUser' } {
            winget list -e --id $Id --accept-source-agreements | Out-Null
            return $LASTEXITCODE -eq 0
        }
        'choco' {
            $installedIds = (choco list --local-only -r) | ForEach-Object { ($_ -split '\|')[0] }
            return $Id -in $installedIds
        }
        'npm' {
            npm ls -g --depth=0 $Id 2>&1 | Out-Null
            return $LASTEXITCODE -eq 0
        }
        'uv' {
            $tools = uv tool list 2>$null
            return [bool]($tools | Where-Object { $_ -match "^$([regex]::Escape($Id))(\s|$)" })
        }
        'cargo' {
            if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) { return $false }
            $crates = cargo install --list 2>$null
            return [bool]($crates | Where-Object { $_ -match "^$([regex]::Escape($Id)) v" })
        }
    }
    return $false
}

function Invoke-PackageUninstall([string]$Manager, [string]$Id) {
    switch ($Manager) {
        'winget' { winget uninstall -e --id $Id --accept-source-agreements }
        'wingetUser' { winget uninstall -e --id $Id --accept-source-agreements }
        'choco'  { choco uninstall $Id -y }
        'npm'    { npm uninstall -g $Id }
        'uv'     { uv tool uninstall $Id }
        'cargo'  { cargo uninstall $Id }
    }
}

if ($Prune) {
    Write-Host "`nReconciling installed packages against the lists..." -ForegroundColor Cyan
    $manifest = Read-InstalledManifest

    if ($null -eq $manifest) {
        Write-Host "No manifest found - recording current state, nothing to prune on first run." -ForegroundColor DarkGray
    } elseif ($manifest.profile -and $manifest.profile -ne $effectiveProfile) {
        Write-Warning "Manifest profile '$($manifest.profile)' differs from current '$effectiveProfile'; skipping prune. Re-run -Prune to reconcile against the new profile."
    } else {
        $previousLists = @{
            winget = @($manifest.winget)
            wingetUser = @($manifest.wingetUser)
            choco  = @($manifest.choco)
            npm    = @($manifest.npm)
            uv     = @($manifest.uv)
            cargo  = @($manifest.cargo)
        }
        $plan = Get-PrunePlan -Previous $previousLists -Current $currentLists
        $totalToRemove = @($plan.Values | ForEach-Object { $_ }).Count

        if ($totalToRemove -eq 0) {
            Write-Host "Nothing to prune - installed set already matches the lists." -ForegroundColor DarkGray
        }

        foreach ($mgr in $activeManagers) {
            foreach ($pkg in $plan[$mgr]) {
                if (-not (Test-PackageInstalled $mgr $pkg)) {
                    Write-Host "$pkg ($mgr) already absent, skipping." -ForegroundColor DarkGray
                    Add-PruneResult $pkg 'SKIP' 'already absent'
                    continue
                }
                if ($DryRun) {
                    switch ($mgr) {
                        { $_ -in 'winget', 'wingetUser' } { Write-Host "[DRY RUN] winget uninstall -e --id $pkg" -ForegroundColor Yellow }
                        'choco'  { Write-Host "[DRY RUN] choco uninstall $pkg -y" -ForegroundColor Yellow }
                        'npm'    { Write-Host "[DRY RUN] npm uninstall -g $pkg" -ForegroundColor Yellow }
                        'uv'     { Write-Host "[DRY RUN] uv tool uninstall $pkg" -ForegroundColor Yellow }
                        'cargo'  { Write-Host "[DRY RUN] cargo uninstall $pkg" -ForegroundColor Yellow }
                    }
                    Add-PruneResult $pkg 'DRYRUN' "$mgr"
                    continue
                }
                if (-not $Force) {
                    $answer = Read-Host "Uninstall $pkg ($mgr)? [y/N]"
                    if ($answer -notmatch '^(y|yes)$') {
                        Write-Host "Keeping $pkg." -ForegroundColor DarkGray
                        Add-PruneResult $pkg 'SKIP' 'declined'
                        continue
                    }
                }
                Write-Host "Uninstalling $pkg ($mgr)..." -ForegroundColor Cyan
                try {
                    Invoke-PackageUninstall $mgr $pkg
                    Add-PruneResult $pkg 'OK' "removed via $mgr"
                } catch {
                    Write-Warning "Failed to uninstall ${pkg}: $_"
                    Add-PruneResult $pkg 'ERR' $_.Exception.Message
                }
            }
        }

        if ($pruneResults.Count -gt 0) {
            Write-Host "`n=== Prune Summary ===" -ForegroundColor Cyan
            foreach ($r in $pruneResults) {
                $color = 'White'
                if ($r.Status -eq 'OK')     { $color = 'Green' }
                if ($r.Status -eq 'SKIP')   { $color = 'DarkGray' }
                if ($r.Status -eq 'DRYRUN') { $color = 'Yellow' }
                if ($r.Status -eq 'ERR')    { $color = 'Red' }
                $msg = if ($r.Message) { "  - $($r.Message)" } else { '' }
                Write-Host ("[$($r.Status)]".PadRight(9) + "$($r.Pkg)$msg") -ForegroundColor $color
            }
        }
    }
}

# --- Save the managed-package manifest ---
# Always reflects the state this run converged to, so the next -Prune knows what
# was previously managed.
Save-InstalledManifest -Lists $currentLists -ProfileName $effectiveProfile
