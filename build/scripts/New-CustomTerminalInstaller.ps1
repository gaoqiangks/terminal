# Copyright (c) Microsoft Corporation.
# Licensed under the MIT license.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateSet('x64','arm64')][string]$Architecture,
    [Parameter(Mandatory = $true)][string]$OutputDirectory,
    [Parameter(Mandatory = $true)][ValidatePattern('^[0-9A-Fa-f]{40}$')][string]$SigningThumbprint,
    [string]$WindowsSdkVersion = '10.0.26100.0',
    [string]$RepositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
Import-Module (Join-Path $PSScriptRoot 'CustomTerminalDefault.psm1') -Force
[xml]$sourceManifest = Get-Content -LiteralPath (Join-Path $RepositoryRoot 'src\cascadia\CascadiaPackage\Package.appxmanifest') -Raw
$version = [string]$sourceManifest.Package.Identity.Version
$sdk = Join-Path ${env:ProgramFiles(x86)} ('Windows Kits\10\bin\' + $WindowsSdkVersion + '\x64')
$sourceRoot = Join-Path $RepositoryRoot ('src\cascadia\CascadiaPackage\AppPackages\CascadiaPackage_' + $version + '_' + $Architecture + '_Test')
$sourcePackage = Join-Path $sourceRoot ('CascadiaPackage_' + $version + '_' + $Architecture + '.msix')
$work = Join-Path $RepositoryRoot ('obj\custom-installer\' + $Architecture + '\' + [guid]::NewGuid().ToString('N'))
$bundle = Join-Path $work 'bundle'
$validation = Join-Path $work 'validation'
New-Item -ItemType Directory -Path $bundle, $OutputDirectory -Force | Out-Null
$packageName = 'WindowsTerminal_' + $version + '_' + $Architecture + '.msix'
$package = Join-Path $bundle $packageName
Copy-Item -LiteralPath $sourcePackage -Destination $package
$certificate = Get-Item -LiteralPath ('Cert:\CurrentUser\My\' + $SigningThumbprint)
if (!$certificate.HasPrivateKey -or $certificate.Subject -ne $sourceManifest.Package.Identity.Publisher) { throw 'The package signing key does not match the manifest publisher.' }
& (Join-Path $sdk 'signtool.exe') sign /fd SHA256 /s My /sha1 $SigningThumbprint $package
if ($LASTEXITCODE -ne 0) { throw 'Package signing failed.' }
& (Join-Path $sdk 'signtool.exe') verify /pa $package
if ($LASTEXITCODE -ne 0) { throw 'Package signature verification failed.' }
& (Join-Path $sdk 'MakeAppx.exe') unpack /p $package /d $validation /o
if ($LASTEXITCODE -ne 0) { throw 'Package validation failed.' }
[xml]$manifest = Get-Content -LiteralPath (Join-Path $validation 'AppxManifest.xml') -Raw
if ($manifest.Package.Identity.Name -ne 'Microsoft.WindowsTerminal' -or
    $manifest.Package.Identity.ProcessorArchitecture -ne $Architecture -or
    $manifest.Package.Identity.Version -ne $version) { throw 'Unexpected packaged application identity.' }
$delegation = Get-CustomTerminalDelegation -Manifest $manifest

$nativeFiles = @(
    foreach ($file in (Get-ChildItem -LiteralPath $validation -Recurse -File | Where-Object Extension -In '.exe','.dll')) {
        $stream = [System.IO.File]::OpenRead($file.FullName)
        $reader = New-Object System.IO.BinaryReader $stream
        try {
            if ($reader.ReadUInt16() -ne 0x5a4d) { throw ('Invalid executable: ' + $file.Name) }
            $stream.Position = 0x3c
            $stream.Position = $reader.ReadInt32()
            if ($reader.ReadUInt32() -ne 0x4550) { throw ('Invalid PE header: ' + $file.Name) }
            $machine = $reader.ReadUInt16()
            $expectedMachine = if ($Architecture -eq 'arm64') { 0xaa64 } else { 0x8664 }
            if ($machine -ne $expectedMachine) { throw ('Unexpected executable architecture: ' + $file.Name) }
            [pscustomobject]@{File=$file.FullName.Substring($validation.Length + 1); Architecture=$Architecture; Machine=$machine.ToString('X4')}
        } finally { $reader.Dispose(); $stream.Dispose() }
    }
)
if ($nativeFiles.Count -lt 2) { throw 'The packaged native application files are missing.' }
$devRoot = Join-Path $RepositoryRoot 'res\terminal\images-Dev'
$devImages = @(Get-ChildItem -LiteralPath $devRoot -Recurse -File -Filter '*.png')
foreach ($image in $devImages) {
    $relative = $image.FullName.Substring($devRoot.Length + 1)
    $packagedImage = Join-Path $validation ('Images\' + $relative)
    if (!(Test-Path -LiteralPath $packagedImage) -or
        (Get-FileHash -LiteralPath $image.FullName).Hash -ne (Get-FileHash -LiteralPath $packagedImage).Hash) {
        throw ('The package is not using Dev artwork: ' + $relative)
    }
}

$dependencyDirectory = Join-Path $bundle ('Dependencies\' + $Architecture)
New-Item -ItemType Directory -Path $dependencyDirectory -Force | Out-Null
$dependency = Join-Path $dependencyDirectory 'Microsoft.UI.Xaml.2.8.appx'
Copy-Item -LiteralPath (Join-Path $sourceRoot ('Dependencies\' + $Architecture + '\Microsoft.UI.Xaml.2.8.appx')) -Destination $dependency
if ((Get-AuthenticodeSignature -LiteralPath $dependency).Status -ne 'Valid') { throw 'The Microsoft framework signature is invalid.' }
$dependencyArchive = [IO.Compression.ZipFile]::OpenRead($dependency)
try {
    $reader = New-Object System.IO.StreamReader ($dependencyArchive.GetEntry('AppxManifest.xml').Open())
    try { [xml]$framework = $reader.ReadToEnd() } finally { $reader.Dispose() }
} finally { $dependencyArchive.Dispose() }
if ($framework.Package.Identity.ProcessorArchitecture -ne $Architecture) { throw 'Incorrect framework architecture.' }

Export-Certificate -Cert $certificate -FilePath (Join-Path $bundle 'terminal-local-signing.cer') -Force | Out-Null
foreach ($script in @('Install-CustomTerminal.ps1','CustomTerminalDefault.psm1')) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $script) -Destination (Join-Path $bundle $script)
}
$commit = (& git -C $RepositoryRoot rev-parse HEAD).Trim()
$metadata = [ordered]@{
    PackageFile=$packageName
    Version=$version
    Architecture=$Architecture
    SignerThumbprint=$certificate.Thumbprint
    PackageSha256=(Get-FileHash -LiteralPath $package).Hash
    FrameworkVersion=[string]$framework.Package.Identity.Version
    SourceCommit=$commit
    DevArtworkFiles=$devImages.Count
    NativeFiles=$nativeFiles
    DefaultTerminalConsole=$delegation.console
    DefaultTerminalHost=$delegation.terminal
}
$metadata | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $bundle 'installer.json') -Encoding UTF8
$launcher = @'
@echo off
set "terminalSetupPowerShell=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "terminalSetupPowerShell=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
"%terminalSetupPowerShell%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-CustomTerminal.ps1"
set "terminalSetupResult=%errorlevel%"
if "%terminalSetupResult%"=="0" echo Installation completed. Windows Terminal is now the default terminal.
if "%terminalSetupResult%"=="3010" echo Default terminal configured. Close and reopen existing Terminal windows to finish the update.
if not "%terminalSetupResult%"=="0" if not "%terminalSetupResult%"=="3010" echo Installation failed. Review the error above.
pause
'@
[IO.File]::WriteAllText((Join-Path $bundle 'Install.cmd'), $launcher.Replace("`n", "`r`n"), [Text.Encoding]::ASCII)
$instructions = @"
Windows Terminal 自定义版 $version ($Architecture)

已合并上游更新，保留底部标签页和按会话 ID 定位标签页的功能，使用 Dev 图标。

安装：双击安装程序 EXE。若使用本目录中的分离文件，也可以运行 Install.cmd。
安装会替换同名 Windows Terminal，备份并保留原配置，自动设置为当前 Windows 用户的默认终端。
如果已有终端窗口正在运行，请保存工作后关闭并重新打开；安装不会强制结束现有窗口。

请使用 EXE 或 Install.cmd 完成安装。直接打开 MSIX 仅安装应用，不会执行设置默认终端的步骤。
启用底部标签页：设置 → 外观 → 在底部显示标签页，然后重新打开窗口。
安装和默认终端备份保存在本机 LocalAppData\WindowsTerminalFork\SetupLogs 下。

这是从源码编译的自定义版本，使用本地开发签名。CER 文件仅包含公钥，不包含私钥。
应用载荷为 $Architecture 原生程序；小型安装入口使用 x86 .NET Framework，可在 x64 和 ARM64 Windows 上启动。
源码提交：$commit
"@
[IO.File]::WriteAllText((Join-Path $bundle '安装说明.txt'), $instructions, [Text.UTF8Encoding]::new($true))
$payloadZip = Join-Path $work 'payload.zip'
[IO.Compression.ZipFile]::CreateFromDirectory($bundle, $payloadZip)
$setupName = 'WindowsTerminal_Setup_' + $version + '_' + $Architecture + '.exe'
$setup = Join-Path $bundle $setupName
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
& $csc /nologo /target:winexe /platform:x86 /codepage:65001 /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /reference:System.IO.Compression.dll /reference:System.IO.Compression.FileSystem.dll ('/win32icon:' + (Join-Path $devRoot 'terminal.ico')) ('/resource:' + $payloadZip + ',Payload.zip') ('/out:' + $setup) (Join-Path $RepositoryRoot 'build\CustomInstaller\Setup.cs')
if ($LASTEXITCODE -ne 0) { throw 'Installer compilation failed.' }
& (Join-Path $sdk 'signtool.exe') sign /fd SHA256 /s My /sha1 $SigningThumbprint $setup
if ($LASTEXITCODE -ne 0) { throw 'Installer signing failed.' }
& (Join-Path $sdk 'signtool.exe') verify /pa $setup
if ($LASTEXITCODE -ne 0) { throw 'Installer signature verification failed.' }
$targetBundle = Join-Path $OutputDirectory ('WindowsTerminal_' + $version + '_' + $Architecture)
if (Test-Path -LiteralPath $targetBundle) { throw 'The output bundle directory already exists; inspect it before replacing it.' }
Copy-Item -LiteralPath $bundle -Destination $targetBundle -Recurse
$targetSetup = Join-Path $OutputDirectory $setupName
Copy-Item -LiteralPath $setup -Destination $targetSetup
$targetZip = Join-Path $OutputDirectory ('WindowsTerminal_' + $version + '_' + $Architecture + '.zip')
[IO.Compression.ZipFile]::CreateFromDirectory($bundle, $targetZip)
[pscustomobject]@{Installer=$targetSetup; Bundle=$targetZip; Package=(Join-Path $targetBundle $packageName); NativeFiles=$nativeFiles.Count; DevImages=$devImages.Count; Signature='Valid'} | ConvertTo-Json
