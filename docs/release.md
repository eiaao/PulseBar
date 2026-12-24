# 发布

## 步骤

1. 改版本号，两处要一致：`Scripts/build_app.sh` 里的 `CFBundleShortVersionString`，`windows/Directory.Build.props` 里的 `Version`。检查更新就是拿它和 Release 的 tag 比。
2. 提交并推送，等 CI 通过。
3. 打 tag 并推送，例如 `v0.2.0`。tag 和代码里的版本不一致时，`Release` 工作流第一步就会停下。
4. 工作流重跑一遍测试，打包，建一个**草稿** Release，附上校验和。
5. 在 GitHub 上检查草稿，写更新说明，再点发布。发布以后，应用才会提示有新版本；预发布版不提示。

## 签名和公证

没有配置 Secrets 时照样打包，文件名带 `-unsigned`，Release 说明里写明系统会拦。

| Secret | 内容 |
| --- | --- |
| `MACOS_CERTIFICATE` | Developer ID Application 证书和私钥，`.p12` 文件的 base64 |
| `MACOS_CERTIFICATE_PASSWORD` | 上面那个文件的密码 |
| `MACOS_NOTARY_KEY` | App Store Connect API 密钥，`.p8` 文件的 base64。没有它只签名、不公证，文件名带 `-not-notarized` |
| `MACOS_NOTARY_KEY_ID` | API 密钥的编号 |
| `MACOS_NOTARY_ISSUER` | API 密钥的 Issuer ID |
| `WINDOWS_CERTIFICATE` | 代码签名证书，`.pfx` 文件的 base64 |
| `WINDOWS_CERTIFICATE_PASSWORD` | 上面那个文件的密码 |

## 在本机打包

```bash
UNIVERSAL=1 ./Scripts/build_app.sh   # Apple 芯片和 Intel 通用；不设就只打本机的架构
./Scripts/build_dmg.sh
```

Windows 版在 Windows 上用 PowerShell 7.4 或更新的版本跑 `Scripts/build_windows.ps1`，还要 .NET 10 SDK。Windows 自带的 PowerShell 5.1 会直接拒绝并返回 1。不带证书的路径已在 Windows 11 上跑通（2026-12-24）：编译或签名失败时返回 1，解压后不装 .NET 也能运行。带证书的路径还没有用真证书跑过。

## 检查更新的规则（两个平台一致）

- 查 `https://api.github.com/repos/eiaao/PulseBar/releases/latest`，它不含草稿和预发布版。请求头固定为 `User-Agent: PulseBar`、`Accept-Language: en`，不带版本、系统、语言或机器信息。
- tag 去掉开头的 `v`，按点分成数字逐段比较，`1.2` 和 `1.2.0` 相同。认不出的 tag 算没查成。
- 默认每天查一次，可以关；没查成的隔一小时再试。手动检查不受限制。
- 限流写明原因和什么时候可以再试：429，或者带 `Retry-After`、`X-RateLimit-Remaining: 0` 的 403。时间先看 `Retry-After`，再看 `X-RateLimit-Reset`，都没有就算 5 分钟。别的 403 照原样写。
- 断网、限流、还没有发布过版本（404）、内容不对，都写明没查成的原因。上次查成的时间和结果保留，不把失败说成“已是最新”。
- 有新版本时，在设置和弹窗底部提示，点了打开 Release 页面。不下载，不安装。
- 上次查到的版本存在本机；装了新版以后，不用再查，提示自己消失。
