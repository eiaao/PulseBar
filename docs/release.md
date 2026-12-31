# 发布

## 步骤

1. 改根目录的 `VERSION`，只有这一处，两个平台都读它。构建号照抄版本号。
2. 写更新说明 `docs/releases/v<版本>.md`，它会原样成为 Release 的说明。
3. 提交并推送到 `main`，等 CI 通过。
4. 运行 `./Scripts/release.sh`：核对版本、更新说明、更新公钥、CI 和 Secret 名称，都对才打 tag 并推送。只想核对就加 `--check`，它会把缺的一次列全。
5. `Release` 工作流重跑一遍测试，同时两端打包（`package.yml`，和发布演练共用），生成两端各自签过名的更新源，和安装包、校验和一起放进**草稿** Release。任何一端失败，缺文件或者缺 Secret，就没有草稿；有文件传不上去，会删掉残缺的草稿，重跑即可。
6. 检查草稿：上传中途超时可能留下残缺的草稿，所以要对着下表看，七个文件一个不少才能发。

   ```bash
   gh release view v<版本> --json isDraft,assets --jq '.isDraft, (.assets[] | "\(.size)\t\(.name)")'
   ```

   少了就到 `Release` 那次运行里重跑失败的任务，它会删掉草稿从头再建；不要手动补传。
7. 在 GitHub 上点发布，应用从这时起才会提示有新版本。`Check the published release` 随后自动从公开地址把更新源和全部文件取回来，核对版本、签名、大小和哈希。它变红就按“撤回坏版本”处理，它自己不会撤回。在本机也能查：`python3 Scripts/check_release.py v<版本>`（要 OpenSSL 3，系统自带的不行）。
8. 验收通过后看 `Sync the published release`。它在 `main` 上核对最新正式版、标签提交和验收记录，然后并行通知官网和 Homebrew，等两边各自跑完。没有变化就跳过部署和版本提交。最后核对官网两个下载按钮、大小和 SHA-256，以及 Homebrew cask 的版本、DMG 地址和实际文件的 SHA-256。

| 文件 | 用途 |
| --- | --- |
| `PulseBar-<版本>-macos-….dmg` | Mac 用户下载 |
| `appcast.xml` | Mac 的更新源 |
| `PulseBar-<版本>-windows-x64-setup-unsigned.exe` | Windows 用户下载 |
| `releases.win.json`、`releases.win.json.sig` | Windows 的更新清单和它的签名 |
| `top.pulsebar.app-<版本>-full.nupkg` | Windows 应用更新时下载的包，名字写在清单里，不能改 |
| `SHA256SUMS.txt` | 校验和 |

Mac 版一定是签名并公证过的。Windows 还没有证书，照样发正式版，安装程序的名字带 `-unsigned`。“预发布”只用来演练和撤回，和签没签名无关。

### 官网和 Homebrew 同步

只有最新正式版的公开验收实际跑过并成功，才会通知两边。验收工作流编号、`check` 任务和运行 `python3 Scripts/check_release.py` 的步骤名是核对依据。改验收步骤时一起检查 `Scripts/sync_release.py` 和它的测试。同步失败不撤回版本，两个目标仍保留原来的定时检查、手动入口和并发控制。它们独立读取 GitHub 的最新正式版，也会跟随撤回，不受这次验收结果限制。

调度超时或回执不明，先去两边的 Actions 核对已有运行和实际版本，不要直接重发。确认需要补同步时，填入 `Check the published release` 运行网址最后的数字，两边都只检查是否有变化。

```bash
gh workflow run sync-release.yml --ref main -f check_run_id=<验收运行编号>
```

重建时先建独立的 `release-sync` 环境，部署规则只允许 **branch main**，不加任何标签。注册一个私有 GitHub App，关闭 Webhook，只选官网和 Homebrew 两个仓库，只授予 Actions 读写和默认的 Metadata 读取。把以下内容存为该环境的 Secret。

- `SYNC_CLIENT_ID` 和 `SYNC_PRIVATE_KEY` 存 App 的 Client ID 和 PEM 私钥。
- `SITE_REPOSITORY` 和 `HOMEBREW_REPOSITORY` 分别存仓库名，不带所有者。对应的 `SITE_WORKFLOW_ID` 和 `HOMEBREW_WORKFLOW_ID` 存各自接受手动触发的工作流编号。

只读核对任务不接触这些 Secret。同步任务按仓库分别申请临时令牌，结束时撤销。不要在同步任务里检出标签、PR 代码或执行上游产物，也不要给它签名、公证、部署凭据或个人令牌。

### 撤回坏版本

在 GitHub 上把它改成预发布（Set as a pre-release），或者运行 `gh release edit v<版本> --prerelease`。更新源立刻回到上一个正式版，还没更新的人不会再收到。已经更新的人退不回去，修好后发一个更大的版本号。不删 Release，不重用版本号。

第一个正式版没有上一版可退，撤回以后：

- **应用**：更新源是 404，会说没查成。不用处理，发了新版就好。
- **官网**：不会自动换。每小时跑的工作流发现没有正式版就保持现状，只留一条警告，下载按钮仍指向撤回的版本。官网已经换成这一版的，要在官网仓库里手动退回 0.2.0 并上线：

  ```bash
  git pull
  npm run release -- 0.2.0
  npm run deploy
  git commit -m "撤回后退回 PulseBar v0.2.0" release.json
  git push
  ```

  最后两条不能省，否则下次从 `main` 上线又会变回撤回的版本。修好后发出新的正式版，官网会自己跟上。

### macOS 任务分不到机器

GitHub 的 `xcode-27` 机器有时排队 15 分钟也分不到，任务会变成 cancelled。`rerun.yml` 会自动重跑没分到的任务，最多 18 次；有测试真的失败就不重跑。要手动重跑（加 `--check` 只判断，不重跑）：

```bash
./Scripts/rerun.sh <运行编号>
```

不要删掉 tag 重推，也不用改版本号。

## 发布演练

用正式的签名、公证和下载路径，把“旧版更新到新版”在两端各走一遍。第一次用新的发布环境前必须做，以后改了打包、签名或更新的代码再做。

演练版叫 `PulseBarRehearsal`，标识是 `top.pulsebar.PulseBarRehearsal`，数据目录、登录项和凭据都和正式版分开。它放在固定的预发布 `rehearsal` 里，每次重新建。应用和官网只看最新的正式版，看不到它；GitHub 的 Releases 页面上能看到，标题写明不要安装，演练完就删。

1. 触发，等它变绿。要再来一次，等上一次跑完（包括自动重跑）再触发。缺 Secret 或公钥时，第一步就会失败并列出缺的，不会换成未签名的包。

   ```bash
   gh workflow run rehearsal.yml --ref main
   ```

2. 在自己的 Mac 和 Windows 上各跑一遍，从公开地址下载、安装、点更新、核对、清理。屏幕上会短暂出现演练版。Mac 的终端要有“辅助功能”授权；脚本会用 `spctl` 核对磁盘映像、旧版和新版都通过了公证。

   ```bash
   python3 Scripts/update-test/run.py rehearsal /tmp/rehearsal
   ```

   ```powershell
   python Scripts/update-test/run_windows.py rehearsal
   ```

3. 脚本下载的文件没有“来自网络”的标记，遇不到系统的拦截，所以再像用户那样手动各做一次，用浏览器从 `rehearsal` 下载 9.0.0：
   - **Mac**：拖进“应用程序”再打开，系统应该只问一句要不要打开，不说“无法验证”。随便填一个 DeepSeek key，更新到 9.0.1 后手动刷新，不应该再要钥匙串授权。
   - **Windows**：**用一台保持默认安全设置的电脑**，装一次、更新一次。安装程序没有签名，SmartScreen 拦下时点“更多信息 → 仍要运行”；更新时不应该再拦。开着“智能应用控制”的电脑可能直接不让装，没有放行的办法，遇到了记下来，更新说明里要写。
4. 收尾。删掉预发布和手动装的演练版：

   ```bash
   gh release delete rehearsal --cleanup-tag --yes
   rm -r /Applications/PulseBarRehearsal.app ~/Library/"Application Support"/PulseBarRehearsal
   defaults delete top.pulsebar.PulseBarRehearsal
   security delete-generic-password -s PulseBarRehearsal.quota
   ```

   Windows 上在“设置 → 应用”里卸载 `PulseBar PulseBarRehearsal`，再删掉 `%LOCALAPPDATA%\PulseBarRehearsal`。

## 准备发布环境

新建或重建 `release` 环境时，在 Mac 上的仓库目录里按顺序做。更新密钥已经有的，跳过第 2、3 步的生成，从备份取回私钥再存进 Secret。不要重新生成，后果见第 4 步。命令里的 `<…>` 换成自己的；密码和编号由 `gh` 提示输入，不写进命令行。

**1. 建 `release` 环境，限定谁能用。** 必须最先做：工作流用到不存在的环境时，GitHub 会自动建一个，不带任何限制。

```bash
gh api --method PUT repos/eiaao/PulseBar/environments/release --input - <<< '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
gh api --method POST repos/eiaao/PulseBar/environments/release/deployment-branch-policies -f name='v*' -f type=tag
gh api --method POST repos/eiaao/PulseBar/environments/release/deployment-branch-policies -f name=main -f type=branch
gh api repos/eiaao/PulseBar/environments/release/deployment-branch-policies --jq '.branch_policies[] | "\(.type) \(.name)"'
```

最后一条只应列出 `tag v*` 和 `branch main`。

**2. 生成 Mac 的更新密钥。** 给更新包和更新源签名，公钥打包时写进应用。只生成一次。第二条命令把私钥存进登录钥匙串，第三条写出公钥，第四条把私钥导出成只有自己能读的文件。

```bash
swift package resolve
.build/artifacts/sparkle/Sparkle/bin/generate_keys
.build/artifacts/sparkle/Sparkle/bin/generate_keys -p > Resources/update-public-key.txt
(umask 077 && .build/artifacts/sparkle/Sparkle/bin/generate_keys -x ~/sparkle-private-key)
gh secret set SPARKLE_PRIVATE_KEY --env release < ~/sparkle-private-key
```

**3. 生成 Windows 的更新密钥。** 给更新清单签名，和 Mac 的互不通用。只生成一次。

```bash
(umask 077 && openssl ecparam -name prime256v1 -genkey -noout -out ~/windows-update-key.pem)
openssl ec -in ~/windows-update-key.pem -pubout -out Resources/update-public-key-windows.pem
gh secret set WINDOWS_UPDATE_KEY --env release < ~/windows-update-key.pem
```

**4. 备份两把私钥。** 把 `~/sparkle-private-key` 和 `~/windows-update-key.pem` 存进密码管理器，再离线存一份，然后删掉这两个文件。

- 丢了 Mac 的，要靠同一个 Developer ID 才能换新的；换密钥和换 Developer ID 不能在同一版里做，否则旧版都会拒绝更新。
- 丢了 Windows 的就换不了：已经装好的应用会拒绝以后的更新，只能手动下载安装。

**5. 提交两个公钥文件**（`Resources/update-public-key.txt`、`Resources/update-public-key-windows.pem`），推送到 `main`。私钥绝不能进仓库。

**6. Apple 证书。** 在 Xcode 的 Settings → Accounts → Manage Certificates 里新建 **Developer ID Application**；再到“钥匙串访问”的“我的证书”里把它导出成 `~/developer-id.p12`，设一个密码。第二条命令会提示输入，填的就是这个密码。

```bash
base64 -i ~/developer-id.p12 | gh secret set MACOS_CERTIFICATE --env release
gh secret set MACOS_CERTIFICATE_PASSWORD --env release
```

**7. 公证密钥。** 在 [App Store Connect](https://appstoreconnect.apple.com/access/integrations/api) 的“用户和访问 → 集成”里新建一个**团队密钥**，权限选 Developer。`.p8` 文件只能下载一次；编号和 Issuer ID 在同一页。先在本机试一下能不能用，再存：

```bash
xcrun notarytool history --key ~/Downloads/AuthKey_<编号>.p8 --key-id <编号> --issuer <Issuer ID>
base64 -i ~/Downloads/AuthKey_<编号>.p8 | gh secret set MACOS_NOTARY_KEY --env release
gh secret set MACOS_NOTARY_KEY_ID --env release
gh secret set MACOS_NOTARY_ISSUER --env release
```

`.p12` 和 `.p8` 也存进密码管理器，然后删掉文件。

**8. 核对七个 Secret 都在：** `gh secret list --env release`。

**9. 做一遍上面的发布演练**，包括在默认安全设置的 Windows 上手动装一次、更新一次。

**10. 按最上面的步骤发正式版。** 发布后在默认安全设置的 Windows 上，用官网的链接再装一次。刚发的版本后面没有更新的版本，从它往后更新要到下一次发版才测得到，所以第 9 步不能省。

## Secrets

放在 PulseBar 仓库的 `release` 环境里，不放仓库级的 Secrets：那里的内容，本仓库分支开的 PR 读得到。必需的七个缺一不可，名单在 `Scripts/release-secrets.txt`。

| Secret | 内容 |
| --- | --- |
| `MACOS_CERTIFICATE` | Developer ID Application 证书和私钥，`.p12` 文件的 base64 |
| `MACOS_CERTIFICATE_PASSWORD` | 上面那个文件的密码 |
| `MACOS_NOTARY_KEY` | App Store Connect API 密钥，`.p8` 文件的 base64 |
| `MACOS_NOTARY_KEY_ID` | API 密钥的编号 |
| `MACOS_NOTARY_ISSUER` | API 密钥的 Issuer ID |
| `SPARKLE_PRIVATE_KEY` | Mac 更新签名的私钥，`generate_keys -x` 导出的内容 |
| `WINDOWS_UPDATE_KEY` | Windows 更新签名的私钥，PEM 文件的全部内容 |
| `WINDOWS_CERTIFICATE` | 可选。代码签名证书，`.pfx` 文件的 base64 |
| `WINDOWS_CERTIFICATE_PASSWORD` | 可选。上面那个文件的密码 |

### 谁拿得到

`release` 环境只允许 `v*` 标签和 `main` 分支。`main` 是为了演练：手动触发的工作流，GitHub 按[触发时选的分支](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#workflow_dispatch)判断，只允许标签的话演练拿不到 Secret。

- **PR 拿不到。** PR 触发的运行，分支是 `refs/pull/<编号>/merge`，[和 `main` 对不上](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments#deployment-branches-and-tags)，用到这个环境的任务会被直接拒绝。
- **多出来的风险**：能往 `main` 推送的人，也能让工作流用到这些 Secret。这样的人本来就能推 `v*` 标签，所以没有多出新的人。
- **绝不能做的**：在 `pull_request_target`、`workflow_run`、`issue_comment` 触发的工作流里写 `environment: release`。它们由外人的操作触发，却按 `main` 算，会绕过上面的限制。现在的 `rerun.yml` 是 `workflow_run`，没有用这个环境。

## 未签名版的限制

只在本机测试时才会打出未签名版，正式发布会直接报错。没有证书时打出来的是 ad-hoc 签名：两种架构都带，Apple 芯片要求的签名有了，但没有开发者身份，DMG 本身没有签名。系统认的是这一份程序的哈希，下一版就是另一份程序。2026-12-24 在 macOS 27.0、Apple 芯片上用测试标识实测：

| 项目 | 未签名版 | 更新到下一个未签名版 | 以后换成 Developer ID 版 |
| --- | --- | --- | --- |
| 打开 | 被拦，要手动放行 | 又被拦一次 | 不再拦（公证过的） |
| 偏好、数据 | 正常 | 保留 | 保留 |
| 钥匙串（API key、同步码） | 正常 | 每一条都要重新授权 | 再授权一次，以后的版本不再问 |
| 通知 | 系统照常询问 | 按标识记，保留 | 保留 |
| 登录时打开 | 正常 | 保留 | 保留 |
| 局域网同步（依据文档） | 会问权限 | 可能又问 | 可能又问一次 |

- Developer ID 一列是用 Apple Development 证书代替测的，“不再拦”依据的是 Apple 的公证说明。
- 钥匙串授权框选“始终允许”。只点“允许”的，下次启动还会问；拒绝了就读不到：API key 手动刷新就会再问，同步码要退出再打开 PulseBar 才会再问。不要为了免授权去删掉来源重新添加，那样会连同它的额度历史一起删掉。固定 designated requirement、自签名证书都试过，换版本照样要授权，所以没有采用。
- 系统的通知询问没理会，就算不允许，以后不再弹；到“系统设置 → 通知”里打开。
- 局域网权限一行依据 [TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)：系统按代码签名认应用，ad-hoc 签名认不稳。macOS 27.2 以前，记录留下后没法删。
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

## 从 0.2.0 升级

0.2.0 不能自己更新，要手动装一次新版。订阅、设置、历史记录和存过的 key 都会保留。几台电脑一起同步的，每台都要更新：较新的电脑同步来 0.2.0 不认识的工具时，Windows 上的 0.2.0 打开用量页可能会闪退。

**macOS**

1. 退出 PulseBar，用新版替换“应用程序”里的旧版。
2. 钥匙串授权框选“始终允许”，每个 API key 和同步码各问一次。以后的版本不再问。
3. 用多机同步的，系统可能会再问一次本地网络权限，选允许。

**Windows**

0.2.0 是用户自己解压的文件夹。安装程序装在另一个位置，不动那个文件夹。

1. 打开过“登录时打开”的，先在 0.2.0 里关掉，再从托盘图标退出它。它还在运行时，新版打不开。
2. 运行安装程序。
3. 需要的话，在“配置 → 通用”里重新打开“登录时打开”。漏了第一步的，这样做也会换掉旧的登录项。
4. 用多机同步的，看一下“配置 → 设备”。防火墙按程序的位置放行，可能要点一次“允许局域网连接”。
5. 新版用起来没问题后，删掉当初解压的文件夹。不要删 `%LOCALAPPDATA%\PulseBar`，设置和历史记录在那里。

## 在本机打包

```bash
UNIVERSAL=1 ./Scripts/build_app.sh
./Scripts/build_dmg.sh
```

- `UNIVERSAL=1` 打 Apple 芯片和 Intel 通用的包；不设就只打本机的架构。
- 默认用本机的 Apple Development 证书；`SIGN_ID=` 打未签名版。
- 没有 `Resources/update-public-key.txt` 时照样能打，只是应用不能自己更新，设置里会写明。
- `RELEASE=1` 是正式发布用的：缺更新公钥或 Developer ID 签名就报错停下。

Windows 版在 Windows 上用 PowerShell 7.4 或更新的版本跑 `Scripts/build_windows.ps1`，还要 .NET 10 SDK。产物在 `windows/dist/release`。Windows 自带的 PowerShell 5.1 会直接拒绝并返回 1。

- 没设 `WINDOWS_UPDATE_KEY` 时只出安装程序和完整包，不出更新清单。没有公钥时也能打，应用不能自己更新，设置里会写明。
- `RELEASE=1` 是正式发布用的：缺公钥、缺私钥、两者对不上，都报错停下。
- 以后有了代码签名证书，设好 `WINDOWS_CERTIFICATE` 两项就会签，文件名不再带 `-unsigned`，已经装好的未签名版照常更新过去。证书不是 `.pfx` 文件的（现在多半在云端），把脚本里的 `--signParams` 换成 `--signTemplate` 或 `--azureTrustedSignFile`。第一次启用证书时，先做一遍发布演练。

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
