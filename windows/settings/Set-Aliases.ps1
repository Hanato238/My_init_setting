<#
.SYNOPSIS
    Rewrites the current user's PowerShell $PROFILE from fleet/aliases/*.json.
.DESCRIPTION
    The aliases are base.json + <role>.json + tags/<tag>.json (fleet/aliases/), the same
    layering as fleet/packages/. Each file has three optional keys:
      alias    { name: path }  -> Set-Alias -Name name -Value "path" ($env:... expands when the profile runs)
      url      { name: url }   -> function name { Start-Process 'url' } (opens in the default browser)
      snippets [ name ]        -> windows/settings/profile/<name>.ps1, copied as is
    alias and url: a later layer wins on the same name. snippets: union, first occurrence keeps its place.
    Writes only the current user's $PROFILE, so it needs no administrator rights.
.PARAMETER Role
    private / remote / lending. When omitted, -ProfileType decides, and without it the
    profile saved by Start-Setup.ps1 (install-profile.txt): Clinic -> lending + bartender, otherwise private.
.PARAMETER Tags
    Extra tags (fleet/aliases/tags/<tag>.json). A tag without a file adds nothing.
.PARAMETER DryRun
    Print the profile that would be written and change nothing.
.PARAMETER ProfileType
    Legacy: Default -> private, Clinic -> lending + bartender (as Install-Apps.ps1 -Profile).
#>
param(
    [ValidateSet('private', 'remote', 'lending')][string]$Role = '',
    [string[]]$Tags = @(),
    [switch]$DryRun,
    [string]$ProfileType = ''
)

$script:AliasMarkerStart = '# === MANAGED BY Set-Aliases.ps1 - REGENERATED ON EVERY RUN, DO NOT EDIT ==='
$script:AliasMarkerEnd   = '# === END MANAGED SECTION ==='
$script:AliasDir   = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') '..') (Join-Path 'fleet' 'aliases')
$script:SnippetDir = Join-Path $PSScriptRoot 'profile'

# Legacy -ProfileType / install-profile.txt value -> role and tags.
function Resolve-AliasRole([string]$Role, [string[]]$Tags, [string]$ProfileType) {
    if (-not $Role) {
        if ($ProfileType -eq 'Clinic') { $Role = 'lending'; $Tags = @('bartender') + @($Tags) }
        else { $Role = 'private' }
    }
    return @{ Role = $Role; Tags = @($Tags | Where-Object { $_ } | Select-Object -Unique) }
}

# Merges base + role + tags. Returns @{ alias = [ordered]; url = [ordered]; snippets = @() }.
function Get-AliasLayers {
    param([Parameter(Mandatory)][string]$Role, [string[]]$Tags = @(), [string]$AliasDir = $script:AliasDir)
    $namePattern = '^[A-Za-z0-9][A-Za-z0-9_\-]*$'   # no path separators or '..'
    if ($Role -notmatch $namePattern) { throw "invalid role name '$Role'" }
    $files = @((Join-Path $AliasDir 'base.json'), (Join-Path $AliasDir "$Role.json"))
    foreach ($tag in $Tags) {
        if (-not $tag) { continue }
        if ($tag -notmatch $namePattern) { throw "invalid tag name '$tag'" }
        $files += Join-Path (Join-Path $AliasDir 'tags') "$tag.json"
    }

    $merged = @{ alias = [ordered]@{}; url = [ordered]@{}; snippets = @() }
    for ($i = 0; $i -lt $files.Count; $i++) {
        if (-not (Test-Path -LiteralPath $files[$i])) {
            if ($i -lt 2) { throw "Alias list not found: $($files[$i])" }
            continue   # most tags have no aliases
        }
        $json = Get-Content -LiteralPath $files[$i] -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($key in 'alias', 'url') {
            if ($null -eq $json.$key) { continue }
            foreach ($p in $json.$key.PSObject.Properties) {
                if ($p.Name -notmatch '^[A-Za-z0-9][A-Za-z0-9_.\-]*$') { throw "invalid $key name '$($p.Name)' in $($files[$i])" }
                $merged[$key][$p.Name] = [string]$p.Value
            }
        }
        foreach ($s in @($json.snippets | Where-Object { $_ })) {
            if ($s -notmatch '^[A-Za-z0-9][A-Za-z0-9_\-]*$') { throw "invalid snippet name '$s' in $($files[$i])" }
            if ($s -notin $merged.snippets) { $merged.snippets += $s }
        }
    }
    return $merged
}

# Builds the managed section (markers included) from the merged layers.
function ConvertTo-ProfileText {
    param([Parameter(Mandatory)][hashtable]$Layers, [string]$SnippetDir = $script:SnippetDir)
    $lines = @($script:AliasMarkerStart)
    foreach ($name in $Layers.alias.Keys) {
        # Double quotes so $env:... expands when the profile runs; only " and ` are escaped.
        $value = $Layers.alias[$name] -replace '([`"])', '`$1'
        $lines += "Set-Alias -Name '$name' -Value `"$value`""
    }
    foreach ($name in $Layers.url.Keys) {
        $lines += "function $name { Start-Process '$($Layers.url[$name] -replace "'", "''")' }"
    }
    foreach ($s in $Layers.snippets) {
        $path = Join-Path $SnippetDir "$s.ps1"
        if (-not (Test-Path -LiteralPath $path)) { throw "Profile snippet not found: $path" }
        $text = [string](Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop) -replace "`r`n", "`n"
        $lines += ''
        $lines += "# --- $s ---"
        $lines += $text.TrimEnd("`n")
    }
    $lines += $script:AliasMarkerEnd
    return ($lines -join "`n") + "`n"
}

# Writes the profile only when its content changes, so the logon-time runs do not rotate the
# backups away. The first write keeps the original profile as .orig (never overwritten), and
# every write keeps 3 generations in .bak / .bak.2 / .bak.3. Returns 'unchanged' or 'written'.
function Write-ProfileFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Content)
    if ((Test-Path -LiteralPath $Path) -and [System.IO.File]::ReadAllText($Path) -ceq $Content) { return 'unchanged' }

    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir -PathType Container)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
    if ((Test-Path -LiteralPath $Path) -and -not (Test-Path -LiteralPath "$Path.orig")) { Copy-Item -LiteralPath $Path "$Path.orig" }
    if (Test-Path -LiteralPath "$Path.bak.2") { Move-Item -LiteralPath "$Path.bak.2" "$Path.bak.3" -Force }
    if (Test-Path -LiteralPath "$Path.bak")   { Move-Item -LiteralPath "$Path.bak"   "$Path.bak.2" -Force }
    if (Test-Path -LiteralPath $Path)         { Copy-Item -LiteralPath $Path "$Path.bak" -Force }

    # UTF-8 with BOM: without it Windows PowerShell 5.1 reads the profile in the ANSI code page
    # (e.g. Shift-JIS), which breaks the UTF-8 text in the snippets.
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding $true))
    return 'written'
}

# The vault snippet calls Get-SecretInfo at every PowerShell start. Install-Apps.ps1 registers
# LocalStore but does not create the store, and a SecretStore that does not exist yet asks for a
# new password on first use. Only in that case is the empty store created without a password;
# an existing store (with or without a password) is left alone. Initialize-Security.ps1 sets the
# same configuration when it puts secrets in.
# NOTE: the store location below is an assumption (SecretStore's default on Windows) and has not
# been checked on a real machine.
function Initialize-EmptySecretStore {
    if (-not (Get-Command Get-SecretVault -ErrorAction SilentlyContinue)) { return }
    if (-not (Get-SecretVault -Name LocalStore -ErrorAction SilentlyContinue)) { return }
    if (-not $env:LOCALAPPDATA) { return }
    $storeDir = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerShell\secretmanagement\localstore'
    if (Test-Path -LiteralPath $storeDir) { return }
    Write-Host 'Creating the empty LocalStore without a password' -ForegroundColor DarkGray
    Set-SecretStoreConfiguration -Authentication None -Interaction None -Confirm:$false
}

# Dot-sourced (tests): stop after the definitions.
if ($MyInvocation.InvocationName -eq '.') { return }

Set-ExecutionPolicy Bypass -Scope Process -Force

if (-not $Role -and -not $ProfileType) {
    $profileFile = "$env:LOCALAPPDATA\MyInitSetting\install-profile.txt"
    if (Test-Path $profileFile) { $ProfileType = (Get-Content $profileFile -Raw).Trim() }
}
$target = Resolve-AliasRole $Role $Tags $ProfileType
Write-Host "Alias set: role=$($target.Role) tags=$($target.Tags -join ',')" -ForegroundColor DarkGray
$newContent = ConvertTo-ProfileText (Get-AliasLayers -Role $target.Role -Tags $target.Tags)

$profilePath = $PROFILE
if ($DryRun) {
    Write-Host "[DRY RUN] Would write $profilePath :" -ForegroundColor Yellow
    Write-Output $newContent
    return
}

Initialize-EmptySecretStore

if ((Write-ProfileFile -Path $profilePath -Content $newContent) -eq 'unchanged') {
    Write-Host "Profile unchanged: $profilePath" -ForegroundColor DarkGray
    return
}
Write-Host "PowerShell profile written (previous version: $profilePath.bak, original: $profilePath.orig)." -ForegroundColor Green
Write-Host "Please restart PowerShell to apply the changes." -ForegroundColor Yellow
