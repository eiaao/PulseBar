# 打包 Windows 版：windows/dist/PulseBar-<版本>-windows-x64[-unsigned].zip。
# 设了 WINDOWS_CERTIFICATE（pfx 的 base64）和 WINDOWS_CERTIFICATE_PASSWORD 才签名。
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location (Join-Path $PSScriptRoot '..')

$version = ([xml](Get-Content windows/Directory.Build.props)).Project.PropertyGroup.Version
$out = 'windows/dist/PulseBar'
if (Test-Path $out) { Remove-Item $out -Recurse }
dotnet publish windows/PulseBar.App -c Release -r win-x64 --self-contained -p:DebugType=none -o $out

$name = "PulseBar-$version-windows-x64"
if ($env:WINDOWS_CERTIFICATE) {
    $flags = [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
    $certificate = [Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadPkcs12(
        [Convert]::FromBase64String($env:WINDOWS_CERTIFICATE), $env:WINDOWS_CERTIFICATE_PASSWORD, $flags)
    foreach ($file in 'PulseBar.exe', 'PulseBar.dll', 'PulseBar.Core.dll') {
        $result = Set-AuthenticodeSignature "$out/$file" $certificate -HashAlgorithm SHA256 -TimestampServer 'http://timestamp.digicert.com'
        if ($result.Status -ne 'Valid') { throw "cannot sign ${file}: $($result.StatusMessage)" }
    }
} else {
    Write-Output '::warning::No WINDOWS_CERTIFICATE secret. The Windows package will not be signed.'
    $name += '-unsigned'
}

Copy-Item LICENSE, THIRD-PARTY-NOTICES.txt $out
# 自带的 .NET 运行时里第三方部分的声明，SDK 目录里有一份。
$sdk = Split-Path (Get-Command dotnet).Source
Copy-Item "$sdk/ThirdPartyNotices.txt" "$out/dotnet-ThirdPartyNotices.txt"
Compress-Archive $out "windows/dist/$name.zip" -Force
Write-Output "==> Built windows/dist/$name.zip"
