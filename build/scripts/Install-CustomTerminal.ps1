# Copyright (c) Microsoft Corporation.
# Licensed under the MIT license.
#Requires -Version 5.1
[CmdletBinding()]
param([switch]$TrustCertificateOnly)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'CustomTerminalDefault.psm1') -Force
$metadata = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'installer.json') -Raw | ConvertFrom-Json
$packagePath = Join-Path $PSScriptRoot $metadata.PackageFile
$certificatePath = Join-Path $PSScriptRoot 'terminal-local-signing.cer'
$processor = Get-CimInstance Win32_Processor | Select-Object -First 1
$nativeArchitecture = switch ([int]$processor.Architecture) { 9 { 'x64' } 12 { 'arm64' } default { 'unsupported' } }
if ($nativeArchitecture -ne $metadata.Architecture) {
    throw "This installer requires a $($metadata.Architecture) Windows device; this device is $nativeArchitecture."
}

$certificate = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $certificatePath
if ($certificate.Thumbprint -ne $metadata.SignerThumbprint) { throw 'The installer certificate does not match the package metadata.' }
$signature = Get-AuthenticodeSignature -LiteralPath $packagePath
if ($signature.SignerCertificate.Thumbprint -ne $certificate.Thumbprint -or $signature.Status -eq 'HashMismatch') {
    throw 'The application package signature is invalid.'
}
if ((Get-FileHash -LiteralPath $packagePath -Algorithm SHA256).Hash -ne $metadata.PackageSha256) {
    throw 'The application package checksum is invalid.'
}
if ($TrustCertificateOnly) {
    Import-Certificate -FilePath $certificatePath -CertStoreLocation 'Cert:\LocalMachine\TrustedPeople' | Out-Null
    exit 0
}

$osBuild = [int](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuildNumber
$defaultTerminalSetting = 'HKLM:\SOFTWARE\Microsoft\SystemSettings\SettingId\SystemSettings_Developer_Mode_Setting_DefaultTerminalApp'
if ($osBuild -lt 22000 -and !(Test-Path -LiteralPath $defaultTerminalSetting)) {
    throw 'This Windows version does not support selecting a default terminal application.'
}
if (!(Test-Path -LiteralPath ('Cert:\LocalMachine\TrustedPeople\' + $certificate.Thumbprint))) {
    $trustArguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'), '-TrustCertificateOnly')
    $trustProcess = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -Verb RunAs -WindowStyle Hidden -ArgumentList $trustArguments -Wait -PassThru
    if ($trustProcess.ExitCode -ne 0) { throw 'The local signing certificate was not installed.' }
}
if ((Get-AuthenticodeSignature -LiteralPath $packagePath).Status -ne 'Valid') {
    throw 'The application package signing certificate is not trusted.'
}

$logRoot = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) ('WindowsTerminalFork\SetupLogs\' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $logRoot -Force | Out-Null
$settingsRoot = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState'
foreach ($name in @('settings.json', 'state.json')) {
    $sourcePath = Join-Path $settingsRoot $name
    if (Test-Path -LiteralPath $sourcePath) { Copy-Item -LiteralPath $sourcePath -Destination (Join-Path $logRoot $name) }
}

$appxArguments = @{Path=$packagePath; ForceUpdateFromAnyVersion=$true; DeferRegistrationWhenPackagesAreInUse=$true}
$frameworks = @(Get-AppxPackage -Name Microsoft.UI.Xaml.2.8 | Where-Object {
    [string]$_.Architecture -eq $nativeArchitecture -and [version]$_.Version -ge [version]$metadata.FrameworkVersion
})
if (!$frameworks.Count) {
    $dependency = Join-Path $PSScriptRoot ('Dependencies\' + $nativeArchitecture + '\Microsoft.UI.Xaml.2.8.appx')
    if ((Get-AuthenticodeSignature -LiteralPath $dependency).Status -ne 'Valid') { throw 'The Microsoft UI framework signature is invalid.' }
    $appxArguments.DependencyPath = @($dependency)
}
Add-AppxPackage @appxArguments
$installed = Get-AppxPackage -Name Microsoft.WindowsTerminal
if ($installed.PackageFamilyName -ne 'Microsoft.WindowsTerminal_8wekyb3d8bbwe') { throw 'The expected Windows Terminal package was not registered.' }
$installedManifest = Get-AppxPackageManifest -Package $installed
$registration = Set-CustomTerminalDefault -Manifest $installedManifest -BackupPath (Join-Path $logRoot 'default-terminal-before.json')
$pending = [version]$installed.Version -ne [version]$metadata.Version
[pscustomobject]@{
    Package=$installed.PackageFullName
    RequestedVersion=$metadata.Version
    PendingRestart=$pending
    DelegationConsole=$registration.DelegationConsole
    DelegationTerminal=$registration.DelegationTerminal
    BackupDirectory=$logRoot
} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $logRoot 'installation-result.json') -Encoding UTF8
Write-Output ('SETUP_RESULT=' + (Join-Path $logRoot 'installation-result.json'))
if ($pending) { exit 3010 }
exit 0
