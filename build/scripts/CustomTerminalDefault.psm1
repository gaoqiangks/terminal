# Copyright (c) Microsoft Corporation.
# Licensed under the MIT license.

function Get-CustomTerminalDelegation {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][xml]$Manifest)

    $result = [ordered]@{}
    foreach ($kind in @('console', 'terminal')) {
        $name = 'com.microsoft.windows.' + $kind + '.host'
        $extensions = @($Manifest.SelectNodes("//*[local-name()='AppExtension' and @Name='$name']"))
        if ($extensions.Count -ne 1) { throw "The package must declare exactly one $kind host." }
        $ids = @($extensions[0].SelectNodes("*[local-name()='Properties']/*[local-name()='Clsid']"))
        if ($ids.Count -ne 1) { throw "The $kind host CLSID is missing or ambiguous." }
        $id = [guid]$ids[0].InnerText
        if ($id -eq [guid]::Empty) { throw "The $kind host CLSID must not be empty." }
        $servers = @($Manifest.SelectNodes("//*[local-name()='ExeServer']/*[local-name()='Class']") | Where-Object {
            [guid]$_.Id -eq $id
        })
        if ($servers.Count -ne 1) { throw "The $kind host COM server is not registered in the package." }
        $result[$kind] = $id.ToString('B').ToUpperInvariant()
    }
    [pscustomobject]$result
}

function Set-CustomTerminalDefault {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][xml]$Manifest,
        [string]$BackupPath,
        [string]$RegistrySubKey = 'Console\%%Startup'
    )

    $delegation = Get-CustomTerminalDelegation -Manifest $Manifest
    $names = @('DelegationConsole', 'DelegationTerminal')
    $oldKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($RegistrySubKey)
    $previous = @(
        try {
            foreach ($name in $names) {
                $exists = $oldKey -and ($oldKey.GetValueNames() -contains $name)
                [pscustomobject]@{
                    Name = $name
                    Exists = [bool]$exists
                    Value = if ($exists) { $oldKey.GetValue($name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } else { $null }
                    Kind = if ($exists) { [string]$oldKey.GetValueKind($name) } else { $null }
                }
            }
        } finally {
            if ($oldKey) { $oldKey.Dispose() }
        }
    )
    if ($BackupPath) {
        [pscustomobject]@{RegistrySubKey=$RegistrySubKey; Values=$previous} | ConvertTo-Json -Depth 5 |
            Set-Content -LiteralPath $BackupPath -Encoding UTF8
    }

    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($RegistrySubKey)
    try {
        try {
            $key.SetValue($names[0], $delegation.console, [Microsoft.Win32.RegistryValueKind]::String)
            $key.SetValue($names[1], $delegation.terminal, [Microsoft.Win32.RegistryValueKind]::String)
            if ($key.GetValue($names[0]) -ne $delegation.console -or $key.GetValue($names[1]) -ne $delegation.terminal) {
                throw 'Default terminal registration did not persist.'
            }
        } catch {
            foreach ($value in $previous) {
                if ($value.Exists) {
                    $key.SetValue($value.Name, $value.Value, [Microsoft.Win32.RegistryValueKind]$value.Kind)
                } else {
                    $key.DeleteValue($value.Name, $false)
                }
            }
            throw
        }
    } finally {
        $key.Dispose()
    }
    [pscustomobject]@{DelegationConsole=$delegation.console; DelegationTerminal=$delegation.terminal; Previous=$previous}
}

Export-ModuleMember -Function Get-CustomTerminalDelegation, Set-CustomTerminalDefault
