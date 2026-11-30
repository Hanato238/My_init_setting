# Pester 5 tests for windows/settings/Set-Aliases.ps1 (OS-independent; runs on Linux pwsh too).
#   Invoke-Pester -Path windows/updater/tests

BeforeAll {
    . "$PSScriptRoot/../../settings/Set-Aliases.ps1"
    $script:repoAliasDir = "$PSScriptRoot/../../../fleet/aliases"
    function New-AliasFile([string]$Dir, [string]$Name, $Content) {
        $path = Join-Path $Dir $Name
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
        Set-Content -Path $path -Value ($Content | ConvertTo-Json -Depth 5) -Encoding UTF8
    }
}

Describe 'Get-AliasLayers' {
    BeforeAll {
        $script:dir = Join-Path $TestDrive 'aliases'
        New-AliasFile $dir 'base.json' @{ alias = [ordered]@{ chrome = 'C:\chrome.exe'; vim = 'C:\vim.exe' }; url = @{ gmail = 'https://mail/' }; snippets = @('session', 'setup') }
        New-AliasFile $dir 'private.json' @{ alias = @{ vim = 'C:\vim92\vim.exe'; line = '$env:USERPROFILE\line.exe' }; snippets = @('dev', 'setup') }
        New-AliasFile $dir 'tags/extra.json' @{ url = @{ gmail = 'https://other/' }; snippets = @('session', 'extra') }
    }
    It 'lets a later layer win on the same name and keeps the first position' {
        $l = Get-AliasLayers -Role private -Tags @('extra') -AliasDir $dir
        @($l.alias.Keys) | Should -Be @('chrome', 'vim', 'line')
        $l.alias['vim'] | Should -Be 'C:\vim92\vim.exe'
        $l.url['gmail'] | Should -Be 'https://other/'
    }
    It 'keeps variables in alias values unexpanded' {
        (Get-AliasLayers -Role private -AliasDir $dir).alias['line'] | Should -Be '$env:USERPROFILE\line.exe'
    }
    It 'unions snippets in first-seen order' {
        (Get-AliasLayers -Role private -Tags @('extra') -AliasDir $dir).snippets | Should -Be @('session', 'setup', 'dev', 'extra')
    }
    It 'skips a tag without a file but requires base and the role' {
        (Get-AliasLayers -Role private -Tags @('none') -AliasDir $dir).snippets | Should -Be @('session', 'setup', 'dev')
        { Get-AliasLayers -Role lending -AliasDir $dir } | Should -Throw '*not found*'
    }
    It 'rejects a tag or role name that could leave the folder' {
        { Get-AliasLayers -Role private -Tags @('..') -AliasDir $dir } | Should -Throw '*invalid tag name*'
        { Get-AliasLayers -Role private -Tags @('a/b') -AliasDir $dir } | Should -Throw '*invalid tag name*'
        { Get-AliasLayers -Role '../x' -AliasDir $dir } | Should -Throw '*invalid role name*'
    }
    It 'rejects a name that is not a plain command name' {
        New-AliasFile $dir 'tags/bad.json' @{ url = @{ 'x { evil }; function y' = 'https://x/' } }
        { Get-AliasLayers -Role private -Tags @('bad') -AliasDir $dir } | Should -Throw '*invalid url name*'
    }
}

Describe 'Resolve-AliasRole' {
    It 'maps the legacy profile types' {
        $d = Resolve-AliasRole '' @() 'Default'
        $d.Role | Should -Be 'private'
        $d.Tags | Should -BeNullOrEmpty
        $c = Resolve-AliasRole '' @() 'Clinic'
        $c.Role | Should -Be 'lending'
        , $c.Tags | Should -BeOfType [object[]]
        $c.Tags | Should -Be @('bartender')
        (Resolve-AliasRole '' @() '').Role | Should -Be 'private'
    }
    It 'prefers an explicit role and removes duplicate tags' {
        $r = Resolve-AliasRole 'remote' @('a', 'a', '') 'Clinic'
        $r.Role | Should -Be 'remote'
        $r.Tags | Should -Be @('a')
    }
}

Describe 'ConvertTo-ProfileText' {
    BeforeAll {
        $script:snip = Join-Path $TestDrive 'profile'
        New-Item -ItemType Directory -Force -Path $snip | Out-Null
        Set-Content -Path (Join-Path $snip 'hello.ps1') -Value "function hello {`r`n    'hi `$name'`r`n}`r`n" -NoNewline -Encoding UTF8
        $script:layers = @{
            alias    = [ordered]@{ chrome = 'C:\Program Files\chrome.exe'; line = '$env:USERPROFILE\line.exe' }
            url      = [ordered]@{ gmail = "https://mail/?q=it's" }
            snippets = @('hello')
        }
        $script:text = ConvertTo-ProfileText -Layers $layers -SnippetDir $snip
    }
    It 'wraps the section in the markers' {
        $lines = $text -split "`n"
        $lines[0] | Should -Be '# === MANAGED BY Set-Aliases.ps1 - REGENERATED ON EVERY RUN, DO NOT EDIT ==='
        $lines[-2] | Should -Be '# === END MANAGED SECTION ==='
        $text | Should -Not -Match "`r"
    }
    It 'writes one line per alias and url' {
        $text | Should -Match ([regex]::Escape(@'
Set-Alias -Name 'chrome' -Value "C:\Program Files\chrome.exe"
'@))
        $text | Should -Match ([regex]::Escape(@'
Set-Alias -Name 'line' -Value "$env:USERPROFILE\line.exe"
'@))
        $text | Should -Match ([regex]::Escape(@'
function gmail { Start-Process 'https://mail/?q=it''s' }
'@))
    }
    It 'copies the snippet as is' {
        $text | Should -Match ([regex]::Escape("function hello {`n    'hi `$name'`n}"))
    }
    It 'produces a profile that parses' {
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$errors) | Out-Null
        $errors | Should -BeNullOrEmpty
    }
    It 'fails on a missing snippet' {
        { ConvertTo-ProfileText -Layers @{ alias = @{}; url = @{}; snippets = @('nope') } -SnippetDir $snip } | Should -Throw '*not found*'
    }
}

Describe 'fleet/aliases' {
    It 'builds a parseable profile for every role' {
        foreach ($role in 'private', 'remote', 'lending') {
            $text = ConvertTo-ProfileText (Get-AliasLayers -Role $role -Tags @('bartender') -AliasDir $repoAliasDir)
            $errors = $null
            [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$errors) | Out-Null
            $errors | Should -BeNullOrEmpty
        }
    }
    It 'keeps remote identical to private' {
        $p = Get-Content "$repoAliasDir/private.json" -Raw | ConvertFrom-Json | ConvertTo-Json -Depth 5
        $r = Get-Content "$repoAliasDir/remote.json" -Raw | ConvertFrom-Json | ConvertTo-Json -Depth 5
        $r | Should -Be $p
    }
}

Describe 'Write-ProfileFile' {
    BeforeEach {
        $script:p = Join-Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) 'profile.ps1'
    }
    It 'creates the folder and writes UTF-8 with BOM' {
        Write-ProfileFile -Path $p -Content "a`n" | Should -Be 'written'
        $bytes = [IO.File]::ReadAllBytes($p)
        $bytes[0..2] | Should -Be @(0xEF, 0xBB, 0xBF)
        Test-Path "$p.orig" | Should -BeFalse
    }
    It 'does not write or back up when the content is the same' {
        Write-ProfileFile -Path $p -Content "a`n" | Out-Null
        $before = (Get-Item $p).LastWriteTimeUtc
        Write-ProfileFile -Path $p -Content "a`n" | Should -Be 'unchanged'
        (Get-Item $p).LastWriteTimeUtc | Should -Be $before
        Test-Path "$p.bak" | Should -BeFalse
    }
    It 'keeps the original once as .orig and rotates 3 backups' {
        New-Item -ItemType Directory -Force -Path (Split-Path $p) | Out-Null
        Set-Content -Path $p -Value 'mine' -NoNewline
        foreach ($v in 1..4) { Write-ProfileFile -Path $p -Content "v$v" | Should -Be 'written' }
        Get-Content "$p.orig" -Raw | Should -Be 'mine'
        Get-Content "$p.bak" -Raw | Should -Be 'v3'
        Get-Content "$p.bak.2" -Raw | Should -Be 'v2'
        Get-Content "$p.bak.3" -Raw | Should -Be 'v1'
        Get-Content $p -Raw | Should -Be 'v4'
    }
}
