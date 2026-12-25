# 发布

## 步骤

1. 改根目录的 `VERSION`，只有这一处，两个平台都读它。构建号照抄版本号。
2. 写更新说明 `docs/releases/v<版本>.md`，它会原样成为 Release 的说明。
3. 提交并推送到 `main`，等 CI 通过。
4. 运行 `./Scripts/release.sh`：核对版本、更新说明、更新公钥、CI 和 Secret 名称，都对才打 tag 并推送。只想核对就加 `--check`，它会把缺的一次列全。
5. `Release` 工作流重跑一遍测试，两端打包，生成两端各自签过名的更新源，和安装包、校验和一起放进**草稿** Release。任何一端失败，缺文件或者缺 Secret，就没有草稿；有文件传不上去，会删掉残缺的草稿，重跑即可。
6. 在 GitHub 上检查草稿，下表的七个文件齐不齐。点发布以后，应用才会提示有新版本。

| 文件 | 用途 |
| --- | --- |
| `PulseBar-<版本>-macos-….dmg` | Mac 用户下载 |
| `appcast.xml` | Mac 的更新源 |
| `PulseBar-<版本>-windows-x64-setup-unsigned.exe` | Windows 用户下载 |
| `releases.win.json`、`releases.win.json.sig` | Windows 的更新清单和它的签名 |
| `top.pulsebar.app-<版本>-full.nupkg` | Windows 应用更新时下载的包，名字写在清单里，不能改 |
| `SHA256SUMS.txt` | 校验和 |

Mac 版一定是签名并公证过的。Windows 还没有证书，照样发正式版，安装程序的名字带 `-unsigned`。“预发布”只用来演练和撤回，和签没签名无关。

### 撤回坏版本

在 GitHub 上把它改成预发布（Set as a pre-release）。更新源立刻回到上一个正式版，还没更新的人不会再收到。已经更新的人退不回去，修好后发一个更大的版本号。不删 Release，不重用版本号。

### macOS 任务分不到机器

GitHub 的 `xcode-27` 机器有时排队 15 分钟也分不到，任务会变成 cancelled。`rerun.yml` 会自动重跑没分到的任务，最多 18 次；有测试真的失败就不重跑。要手动重跑：

```bash
./Scripts/rerun.sh <运行编号>           # 加 --check 只判断，不重跑
```

不要删掉 tag 重推，也不用改版本号。

## Secrets

放在 PulseBar 仓库的 `release` 环境里（Settings → Environments），部署范围只允许 `v*` 标签。必需的七个缺一不可，名单在 `Scripts/release-secrets.txt`。

| Secret | 内容 |
| --- | --- |
| `MACOS_CERTIFICATE` | Developer ID Application 证书和私钥，`.p12` 文件的 base64 |
| `MACOS_CERTIFICATE_PASSWORD` | 上面那个文件的密码 |
| `MACOS_NOTARY_KEY` | App Store Connect API 密钥，`.p8` 文件的 base64 |
| `MACOS_NOTARY_KEY_ID` | API 密钥的编号 |
| `MACOS_NOTARY_ISSUER` | API 密钥的 Issuer ID |
| `SPARKLE_PRIVATE_KEY` | 更新签名的私钥，`generate_keys -x` 导出的内容 |
| `WINDOWS_UPDATE_KEY` | Windows 更新签名的私钥，PEM 文件的全部内容 |
| `WINDOWS_CERTIFICATE` | 可选。代码签名证书，`.pfx` 文件的 base64；放在仓库的 Secrets 里 |
| `WINDOWS_CERTIFICATE_PASSWORD` | 可选。上面那个文件的密码；放在仓库的 Secrets 里 |

### 更新签名的密钥

两端各用各的，互不通用。

#### macOS

私钥给更新包和更新源签名，公钥在 `Resources/update-public-key.txt`，打包时写进应用。只生成一次：

```bash
swift package resolve
.build/artifacts/sparkle/Sparkle/bin/generate_keys                    # 私钥存进登录钥匙串
.build/artifacts/sparkle/Sparkle/bin/generate_keys -p > Resources/update-public-key.txt
.build/artifacts/sparkle/Sparkle/bin/generate_keys -x ~/sparkle-private-key
gh secret set SPARKLE_PRIVATE_KEY --env release < ~/sparkle-private-key
```

把 `~/sparkle-private-key` 存进密码管理器，再离线存一份，然后删掉这个文件。丢了私钥，要靠同一个 Developer ID 才能换新的；换密钥和换 Developer ID 不能在同一版里做，否则旧版都会拒绝更新。

#### Windows

私钥给更新清单签名，公钥在 `Resources/update-public-key-windows.pem`，打包时写进应用。在 Mac 上、仓库目录里做，只生成一次：

```bash
(umask 077 && openssl ecparam -name prime256v1 -genkey -noout -out ~/windows-update-key.pem)
openssl ec -in ~/windows-update-key.pem -pubout -out Resources/update-public-key-windows.pem
gh secret set WINDOWS_UPDATE_KEY --env release < ~/windows-update-key.pem
```

提交公钥文件。把 `~/windows-update-key.pem` 存进密码管理器，再离线存一份，然后删掉这个文件。丢了就换不了新的：已经装好的应用会拒绝以后的更新，只能手动下载安装。

## 未签名版的限制

只在本机测试时才会打出未签名版，正式发布会直接报错。没有证书时打出来的是 ad-hoc 签名：两种架构都带，Apple 芯片要求的签名有了，但没有开发者身份，DMG 本身没有签名。系统认的是这一份程序的哈希，下一版就是另一份程序。2026-12-24 在 macOS 27.0、Apple 芯片上用测试标识实测：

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
- 应用自己更新到下一版时不会再被拦；上表“又被拦一次”说的是手动下载。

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

- 默认用本机的 Apple Development 证书；`SIGN_ID=` 打未签名版。
- 没有 `Resources/update-public-key.txt` 时照样能打，只是应用不能自己更新，设置里会写明。
- `RELEASE=1` 是正式发布用的：缺更新公钥或 Developer ID 签名就报错停下。

Windows 版在 Windows 上用 PowerShell 7.4 或更新的版本跑 `Scripts/build_windows.ps1`，还要 .NET 10 SDK。产物在 `windows/dist/release`。Windows 自带的 PowerShell 5.1 会直接拒绝并返回 1。

- 没设 `WINDOWS_UPDATE_KEY` 时只出安装程序和完整包，不出更新清单。没有公钥时也能打，应用不能自己更新，设置里会写明。
- `RELEASE=1` 是正式发布用的：缺公钥、缺私钥、两者对不上，都报错停下。
- 以后有了代码签名证书，设好 `WINDOWS_CERTIFICATE` 两项就会签，文件名不再带 `-unsigned`，已经装好的未签名版照常更新过去。证书不是 `.pfx` 文件的（现在多半在云端），把脚本里的 `--signParams` 换成 `--signTemplate` 或 `--azureTrustedSignFile`。还没有用真证书跑过。

## 检查和安装更新

### 两个平台一样的

- 默认每天查一次，可以关；没查成的隔一小时再试。手动检查不受限制。
- 请求头固定为 `User-Agent: PulseBar`、`Accept-Language: en`，不带版本、系统、语言或机器信息。
- 草稿和预发布版都不提示。
- 没查成的写明原因。上次查成的时间和结果保留，不把失败说成“已是最新”。
- 上次查到的版本存在本机；装了新版以后，提示自己消失。

### macOS

- 更新源固定为 `https://pulsebar.top/updates/mac/appcast.xml`，由官网跳转到 GitHub 的 `releases/latest/download/appcast.xml`。以后换镜像只改官网的跳转。
- 每天那次只查，不下载。有新版本时，在弹窗底部和设置里多一行；用户点了“更新并重启”才下载、校验、安装并重启。退出应用时不会悄悄装上。
- 更新由 [Sparkle](https://sparkle-project.org) 完成，界面是自己画的（`AppUpdater.swift`）。更新源和更新包都要通过签名校验，不对就不装。
- 应用所在的文件夹没有写权限时，系统会要管理员密码；取消就不装。从磁盘映像或临时路径运行时不更新，提示移到“应用程序”。

用真正的应用实测一遍（测试标识和随手生成的密钥，结束后自动清理；终端要有“辅助功能”授权，屏幕上会短暂出现测试应用）：

```bash
SIGN_ID= ./Scripts/build_app.sh && ditto dist/PulseBar.app /tmp/unsigned.app
python3 Scripts/update-test/run.py /tmp/unsigned.app /tmp/update-test
```

### Windows

- 更新源固定为 `https://pulsebar.top/updates/windows/`，应用在它后面接文件名：清单、签名、完整包。官网把这个目录下的任何文件名都跳转到 GitHub 的 `releases/latest/download/<同一个文件名>`。
- 每天那次只取清单和签名，不下载。提示和按钮跟 Mac 版一样；用户点了“更新并重启”才下载、校验、安装并重启。已经下载好但没装上的，下次启动也不会自己装。
- 更新由 [Velopack](https://velopack.io) 完成。清单先用公钥验签，再相信里面的内容；包按清单里的 SHA256 核对。验签是自己加的（`VelopackEngine.cs`）：Velopack 不验清单，清单和包一起被改时照样会装上。
- 每次下载完整包，约 63 MB，不做增量。
- 安装在 `%LOCALAPPDATA%\top.pulsebar.app`，不要管理员权限。数据在 `%LOCALAPPDATA%\PulseBar`。这两个目录绝不能同名：Velopack 安装和卸载时会清空安装目录。
- 卸载时删掉登录项和通知的登记，数据和凭据留着。
- 别的程序占着安装目录时换不掉，约 10 秒后旧版自己重新打开，写明原因，可以再点。

用真正的应用实测一遍，约一分钟（单独的标识和随手生成的密钥，结束后自动清理；屏幕上会短暂出现测试应用）：

```powershell
python Scripts/update-test/run_windows.py build
python Scripts/update-test/run_windows.py
```
