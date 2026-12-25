# Copyright (c) Microsoft Corporation.
# Licensed under the MIT license.
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$OutputDirectory)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
Import-Module (Join-Path $root 'build\scripts\CustomTerminalDefault.psm1') -Force
[xml]$manifest = Get-Content -LiteralPath (Join-Path $root 'src\cascadia\CascadiaPackage\Package.appxmanifest') -Raw
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
$testKey = 'Software\WindowsTerminalFork\Tests\' + [guid]::NewGuid().ToString('N')
$passed = 0
function Assert-InstallerTest([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}
function Assert-RejectedManifest([xml]$Candidate, [string]$Message) {
    $rejected = $false
    try { Get-CustomTerminalDelegation -Manifest $Candidate | Out-Null } catch { $rejected = $true }
    Assert-InstallerTest $rejected $Message
}
try {
    $pair = Get-CustomTerminalDelegation -Manifest $manifest
    Assert-InstallerTest ($pair.console -eq '{2EACA947-7F5F-4CFA-BA87-8F7FBEEFBE69}') 'The release console CLSID is incorrect.'
    Assert-InstallerTest ($pair.terminal -eq '{E12CFF52-A866-4C77-9A90-F570A7AA2C6B}') 'The release terminal CLSID is incorrect.'
    $passed++

    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($testKey)
    try {
        $key.SetValue('DelegationConsole', '{B23D10C0-E52E-411E-9D5B-C09FDF709C7D}')
        $key.SetValue('DelegationTerminal', '{00000000-0000-0000-0000-000000000000}')
        $key.SetValue('Keep', 'unrelated')
    } finally { $key.Dispose() }
    $backup = Join-Path $OutputDirectory 'previous-default.json'
    $result = Set-CustomTerminalDefault -Manifest $manifest -RegistrySubKey $testKey -BackupPath $backup
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($testKey)
    try {
        Assert-InstallerTest ($key.GetValue('DelegationConsole') -eq $pair.console) 'The console default was not persisted.'
        Assert-InstallerTest ($key.GetValue('DelegationTerminal') -eq $pair.terminal) 'The terminal default was not persisted.'
        Assert-InstallerTest ($key.GetValueKind('DelegationConsole') -eq [Microsoft.Win32.RegistryValueKind]::String) 'The console default must be REG_SZ.'
        Assert-InstallerTest ($key.GetValue('Keep') -eq 'unrelated') 'An unrelated registry value was changed.'
    } finally { $key.Dispose() }
    $saved = Get-Content -LiteralPath $backup -Raw | ConvertFrom-Json
    Assert-InstallerTest ($saved.Values[0].Value -eq '{B23D10C0-E52E-411E-9D5B-C09FDF709C7D}') 'The previous console choice was not backed up.'
    $passed++

    [xml]$invalid = $manifest.OuterXml
    $node = $invalid.SelectSingleNode("//*[local-name()='AppExtension' and @Name='com.microsoft.windows.terminal.host']")
    $node.ParentNode.RemoveChild($node) | Out-Null
    $failed = $false
    try { Set-CustomTerminalDefault -Manifest $invalid -RegistrySubKey $testKey | Out-Null } catch { $failed = $true }
    Assert-InstallerTest $failed 'A missing terminal host should fail before changing the default.'
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($testKey)
    try { Assert-InstallerTest ($key.GetValue('DelegationTerminal') -eq $pair.terminal) 'Invalid metadata changed the current choice.' } finally { $key.Dispose() }
    $passed++

    [xml]$invalid = $manifest.OuterXml
    $invalid.SelectSingleNode("//*[local-name()='AppExtension' and @Name='com.microsoft.windows.terminal.host']/*[local-name()='Properties']/*[local-name()='Clsid']").InnerText = [guid]::Empty.ToString('B')
    Assert-RejectedManifest $invalid 'An empty host CLSID must be rejected.'
    $passed++

    [xml]$invalid = $manifest.OuterXml
    $node = $invalid.SelectSingleNode("//*[local-name()='ExeServer']/*[local-name()='Class' and @Id='E12CFF52-A866-4C77-9A90-F570A7AA2C6B']")
    $node.ParentNode.RemoveChild($node) | Out-Null
    Assert-RejectedManifest $invalid 'An unregistered host CLSID must be rejected.'
    $passed++

    [xml]$invalid = $manifest.OuterXml
    $node = $invalid.SelectSingleNode("//*[local-name()='AppExtension' and @Name='com.microsoft.windows.terminal.host']")
    $node.ParentNode.AppendChild($node.CloneNode($true)) | Out-Null
    Assert-RejectedManifest $invalid 'Duplicate terminal host declarations must be rejected.'
    $passed++

    [xml]$alternate = $manifest.OuterXml
    $alternateId = [guid]::NewGuid()
    $alternate.SelectSingleNode("//*[local-name()='AppExtension' and @Name='com.microsoft.windows.terminal.host']/*[local-name()='Properties']/*[local-name()='Clsid']").InnerText = $alternateId.ToString('B')
    $alternate.SelectSingleNode("//*[local-name()='ExeServer']/*[local-name()='Class' and @Id='E12CFF52-A866-4C77-9A90-F570A7AA2C6B']").Id = $alternateId.ToString()
    $result = Set-CustomTerminalDefault -Manifest $alternate -RegistrySubKey $testKey
    Assert-InstallerTest ($result.DelegationTerminal -eq $alternateId.ToString('B')) 'Registration must use the installed manifest rather than hard-coded IDs.'
    $passed++

    $newKey = $testKey + '\Fresh'
    $result = Set-CustomTerminalDefault -Manifest $manifest -RegistrySubKey $newKey
    Assert-InstallerTest (@($result.Previous | Where-Object Exists).Count -eq 0) 'A first installation must preserve the absence of prior choices in its snapshot.'
    $passed++
    Write-Output "Passed $passed installer registration tests. The actual default terminal setting was not changed."
} finally {
    if (!$testKey.StartsWith('Software\WindowsTerminalFork\Tests\')) { throw 'Unexpected test registry path.' }
    [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($testKey, $false)
}
