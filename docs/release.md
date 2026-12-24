# 发布

## 步骤

1. 改版本号，两处要一致：`Scripts/build_app.sh` 里的 `CFBundleShortVersionString`，`windows/Directory.Build.props` 里的 `Version`。检查更新就是拿它和 Release 的 tag 比。构建号（`CFBundleVersion`）打包时照抄版本号，不用另外改。
2. 写更新说明 `docs/releases/v<版本>.md`，它会原样成为 Release 的说明。有未签名的文件时，写明怎样放行和下面“未签名版的限制”。
3. 提交并推送，等 CI 通过。
4. 打 tag 并推送，例如 `v0.2.0`。tag 和代码里的版本不一致，或者没有对应的更新说明时，`Release` 工作流第一步就会停下。
5. 工作流重跑一遍测试，打包，建一个**草稿** Release，附上校验和。有文件没签名或没公证时，草稿自动标成预发布版。
6. 在 GitHub 上检查草稿：文件齐不齐，“Set as a pre-release”勾得对不对。再点发布。发布以后，应用才会提示有新版本；预发布版不提示。

### macOS 任务分不到机器

GitHub 的 `xcode-27` 机器有时排队 15 分钟也分不到，任务会变成 cancelled，提示 “The job was not acquired by Runner”，后面的任务跟着跳过。这不是代码的问题，在那次运行的页面点 **Re-run failed jobs**，或者：

```bash
gh run rerun <运行编号> --failed
```

已经通过的任务不会重跑，被跳过的会接着跑。又分不到就过一会儿再点一次。不要删掉 tag 重推，也不用改版本号。

## 签名和公证

没有配置 Secrets 时照样打包，文件名带 `-unsigned`，草稿标成预发布版。

| Secret | 内容 |
| --- | --- |
| `MACOS_CERTIFICATE` | Developer ID Application 证书和私钥，`.p12` 文件的 base64 |
| `MACOS_CERTIFICATE_PASSWORD` | 上面那个文件的密码 |
| `MACOS_NOTARY_KEY` | App Store Connect API 密钥，`.p8` 文件的 base64。没有它只签名、不公证，文件名带 `-not-notarized` |
| `MACOS_NOTARY_KEY_ID` | API 密钥的编号 |
| `MACOS_NOTARY_ISSUER` | API 密钥的 Issuer ID |
| `WINDOWS_CERTIFICATE` | 代码签名证书，`.pfx` 文件的 base64 |
| `WINDOWS_CERTIFICATE_PASSWORD` | 上面那个文件的密码 |

## 未签名版的限制

没有证书时打出来的是 ad-hoc 签名：两种架构都带，Apple 芯片要求的签名有了，但没有开发者身份，DMG 本身没有签名。系统认的是这一份程序的哈希，下一版就是另一份程序。2026-12-24 在 macOS 27.0、Apple 芯片上用测试标识实测：

| 项目 | 未签名版 | 更新到下一个未签名版 | 以后换成 Developer ID 版 |
| --- | --- | --- | --- |
| 打开 | 被拦，要手动放行 | 又被拦一次 | 不再拦（公证过的） |
| 偏好、数据 | 正常 | 保留 | 保留 |
| 钥匙串（API key、同步码） | 正常 | 每一条都要重新授权 | 再授权一次，以后的版本不再问 |
| 通知 | 系统照常询问 | 按标识记，保留 | 保留 |
| 登录时打开 | 正常 | 保留 | 保留 |
| 局域网同步 | 会问权限，没实测 | 可能又问 | 可能又问一次 |

- Developer ID 一列是用 Apple Development 证书代替测的，“不再拦”依据的是 Apple 的公证说明。
- 钥匙串授权框选“始终允许”。只点“允许”的，下次启动还会问；拒绝了就读不到：API key 手动刷新就会再问，同步码要退出再打开 PulseBar 才会再问。不要为了免授权去删掉来源重新添加，那样会连同它的额度历史一起删掉。固定 designated requirement、自签名证书都试过，换版本照样要授权，所以没有采用。
- 系统的通知询问没理会，就算不允许，以后不再弹；到“系统设置 → 通知”里打开。
- 局域网权限没有实测：macOS 27.2 以前，记录留下后没法删。[TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) 说它按代码签名认应用，ad-hoc 签名认不稳。
- 没用访达拖进“应用程序”就打开的，会从一个临时路径运行，登录项也登记在那里。
- 预发布版不会提示更新，用户要自己到 Releases 页面看。

## 从 `com.local.pulsebar` 升级

公开发布前的版本标识是 `com.local.pulsebar`，现在是 `top.pulsebar.app`，系统把它们当成两个应用。数据目录不分标识，照旧使用。旧偏好第一次启动时抄过来，只抄一次；旧的那份留着，可以退回。

1. 在旧版的“配置 → 通用”里关掉“登录时打开”，然后退出旧版。新版查不到、也注销不了旧版的登录项；忘了关，就到“系统设置 → 通用 → 登录项与扩展”里删掉旧的 PulseBar。
2. 用新版替换旧版，不要两份一起运行。旧版退出前不要先打开新版，否则之后在旧版里改的设置带不过来。
3. 新版启动后：
   - 钥匙串授权框选“始终允许”，每个 API key 和同步码各问一次。
   - 打开过周额度提醒的，系统会重新问能不能发通知。
   - 打开过同步的，系统会重新问局域网权限。
   - 需要的话，重新打开“登录时打开”。

钥匙串条目的 service 和队列标签仍叫 `com.local.pulsebar.*`：用户看不到，改了只会多一次搬运，搬运时读旧条目一样要授权。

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
