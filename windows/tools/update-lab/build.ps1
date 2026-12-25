# 原型的打包：两个版本的测试应用，加一个安装目录故意和数据目录同名的。产物在 windows/dist/update-lab（不提交）。
#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location $PSScriptRoot
$work = Join-Path $PSScriptRoot '../../dist/update-lab'
$vpk = "$work/tools/vpk.exe" # dotnet tool install vpk --version 1.2.161 --tool-path windows/dist/update-lab/tools
foreach ($d in 'a', 'b', 'c', 'collide', 'evil') { if (Test-Path "$work/$d") { Remove-Item "$work/$d" -Recurse } }
$key = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256)
if (Test-Path "$work/key.pem") { $key.ImportFromPem((Get-Content -Raw "$work/key.pem")) }
else { Set-Content "$work/key.pem" $key.ExportPkcs8PrivateKeyPem() }
Set-Content "$work/key.pub" $key.ExportSubjectPublicKeyInfoPem()

foreach ($v in '1.0.0', '1.0.1', '1.0.2') {
    dotnet publish UpdateLab.csproj -c Release -r win-x64 --self-contained "-p:Version=$v" -p:DebugType=none "-p:LabPublicKey=$((Resolve-Path "$work/key.pub").Path)" -o "$work/app-$v" -v q --nologo
    # 只在 1.0.0 到 1.0.1 之间变过的文件，给跳版本的用例看。
    Set-Content "$work/app-$v/note.txt" ($v -eq '1.0.0' ? 'old' : 'new')
}

function Pack($id, $v, $out, $delta) {
    & $vpk pack --skip-updates -x -u $id -v $v -p "$work/app-$v" -e UpdateLab.exe --packTitle 'PulseBar Update Lab' --shortcuts StartMenuRoot --noPortable --delta $delta -o "$work/$out" | Select-Object -Last 1
    # 清单里有每个包的 SHA256，签这一个文件就够了。
    $feed = "$work/$out/releases.win.json"
    Set-Content "$feed.sig" ([Convert]::ToBase64String($key.SignData([IO.File]::ReadAllBytes($feed), 'SHA256'))) -NoNewline
}
Pack 'top.pulsebar.updatelab' '1.0.0' 'a' None
New-Item -ItemType Directory -Force "$work/b" | Out-Null
Copy-Item "$work/a/*.nupkg", "$work/a/releases.win.json" "$work/b"
Pack 'top.pulsebar.updatelab' '1.0.1' 'b' BestSpeed
# 只留上一版，和发布时一样。
New-Item -ItemType Directory -Force "$work/c" | Out-Null
Copy-Item "$work/b/*1.0.1-full.nupkg" "$work/c"
Pack 'top.pulsebar.updatelab' '1.0.2' 'c' BestSpeed
Pack 'PulseBarUpdateLab' '1.0.0' 'collide' None
