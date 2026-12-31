# 打包 Windows 版，产物在 windows/dist/release：安装程序、完整包、更新清单和它的签名。
#   WINDOWS_UPDATE_KEY   更新签名的私钥（PEM）。没设就不出清单，只能本机装着用
#   WINDOWS_CERTIFICATE、WINDOWS_CERTIFICATE_PASSWORD   代码签名证书（pfx 的 base64）和密码。没设就不签，安装程序的名字带 -unsigned
#   RELEASE=1            正式发布：缺更新公钥或 WINDOWS_UPDATE_KEY 就停下
# 参数只给发布演练和实测自动更新用：另起一个名字，数据、登录项和凭据都和正式的分开。
#Requires -Version 7.4
param(
    [string]$Version,
    [string]$AppName = 'PulseBar',
    [string]$Feed = 'https://pulsebar.top/updates/windows/',
    [string]$PublicKey = 'Resources/update-public-key-windows.pem',
    [string]$Out = 'windows/dist'
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location (Join-Path $PSScriptRoot '..')

if ($env:RELEASE) {
    if (-not (Test-Path $PublicKey)) { throw "$PublicKey is missing; without it the app cannot update itself" }
    if (-not $env:WINDOWS_UPDATE_KEY) { throw 'WINDOWS_UPDATE_KEY is not set; without it installed apps would reject the update' }
}
if (-not $Version) { $Version = (Get-Content VERSION -Raw).Trim() }
# 安装在 %LOCALAPPDATA% 下的同名目录里，卸载时整个删掉，所以绝不能和数据目录（AppName）同名。
$id = $AppName -eq 'PulseBar' ? 'top.pulsebar.app' : "top.pulsebar.$AppName"
$app = "$Out/PulseBar"
$release = "$Out/release"
foreach ($folder in $app, $release) { if (Test-Path $folder) { Remove-Item $folder -Recurse } }

$key = [IO.Path]::GetFullPath($PublicKey, $PWD)
dotnet publish windows/PulseBar.App -c Release -r win-x64 --self-contained -p:DebugType=none "-p:Version=$Version" "-p:AppName=$AppName" "-p:UpdateFeed=$Feed" "-p:UpdatePublicKey=$key" -o $app
# Windows 不区分文件名大小写。命令放在独立目录，随 current 整体更新，只有该目录可加入用户 PATH。
dotnet publish windows/PulseBar.Cli -c Release -r win-x64 --self-contained -p:PublishTrimmed=true -p:DebugType=none "-p:Version=$Version" "-p:AppName=$AppName" -o "$app/cli"
Copy-Item LICENSE, THIRD-PARTY-NOTICES.txt $app
# 自带的 .NET 运行时里第三方部分的声明，SDK 目录里有一份。
Copy-Item "$(Split-Path (Get-Command dotnet).Source)/ThirdPartyNotices.txt" "$app/dotnet-ThirdPartyNotices.txt"

# Update.exe 和安装程序是打包时才有的，所以代码签名也交给 vpk；微软签过的文件它会跳过。
$setup = "PulseBar-$Version-windows-x64-setup"
$sign = @()
if ($env:WINDOWS_CERTIFICATE) {
    $pfx = Join-Path ([IO.Path]::GetTempPath()) 'pulsebar-signing.pfx'
    [IO.File]::WriteAllBytes($pfx, [Convert]::FromBase64String($env:WINDOWS_CERTIFICATE))
    $sign = '--signParams', "/f `"$pfx`" /p `"$env:WINDOWS_CERTIFICATE_PASSWORD`" /fd sha256 /tr http://timestamp.digicert.com /td sha256"
} else {
    Write-Output '::warning::No WINDOWS_CERTIFICATE secret. The Windows package will not be signed.'
    $setup += '-unsigned'
}
# 打包工具和应用里的 Velopack 必须是同一版，所以版本从项目文件里取。
$velopack = ([xml](Get-Content windows/PulseBar.App/PulseBar.App.csproj)).SelectSingleNode("//PackageReference[@Include='Velopack']").Version
$title = $AppName -eq 'PulseBar' ? 'PulseBar' : "PulseBar $AppName"
try {
    dotnet tool exec "vpk@$velopack" --yes -- pack --skip-updates --yes -r win-x64 -u $id -v $Version -p $app -e PulseBar.exe --packTitle $title --packAuthors PulseBar --shortcuts StartMenuRoot --noPortable --delta None -o $release @sign
} finally { if ($sign) { Remove-Item $pfx } }

Rename-Item "$release/$id-win-Setup.exe" "$setup.exe"
Remove-Item "$release/RELEASES", "$release/assets.win.json" # 旧版 Squirrel 和 vpk upload 才用
$list = "$release/releases.win.json"
if ($env:WINDOWS_UPDATE_KEY) {
    # 清单里有安装包的 SHA256，签清单就够了。签完用应用里的那把公钥验一遍：对不上的话，用户全都更新不了。
    $private = [Security.Cryptography.ECDsa]::Create()
    $private.ImportFromPem($env:WINDOWS_UPDATE_KEY)
    $public = [Security.Cryptography.ECDsa]::Create()
    $public.ImportFromPem((Get-Content $PublicKey -Raw))
    $bytes = [IO.File]::ReadAllBytes([IO.Path]::GetFullPath($list, $PWD))
    $signature = $private.SignData($bytes, 'SHA256')
    if (-not $public.VerifyData($bytes, $signature, 'SHA256')) { throw "WINDOWS_UPDATE_KEY does not match $PublicKey" }
    Set-Content "$list.sig" ([Convert]::ToBase64String($signature)) -NoNewline
} else { Remove-Item $list }
Write-Output "==> Built $release"
Get-ChildItem $release | ForEach-Object { "    $($_.Name)  $([math]::Round($_.Length / 1MB, 1)) MB" }
