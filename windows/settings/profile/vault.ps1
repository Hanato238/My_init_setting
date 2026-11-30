function Load-SecretEnvironment {
    if (Get-Module -ListAvailable Microsoft.PowerShell.SecretStore) {
        Get-SecretInfo -Vault LocalStore -ErrorAction SilentlyContinue | ForEach-Object {
            $name = $_.Name
            $val = Get-Secret -Name $name -AsPlainText -ErrorAction SilentlyContinue
            if ($val) { Set-Content -Path "Env:\$name" -Value $val }
        }
    }
}

Load-SecretEnvironment
