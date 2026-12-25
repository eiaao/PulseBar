# Windows 自动更新方案

2026-12-25。原型在 `windows/tools/update-lab`，还没有接进应用。文中标“实测”的都在 Windows 11 25H2、非管理员账户上用测试应用跑过；标“文档”“源码”的没有跑，只是照着写。

## 推荐：Velopack，加一把自己的更新签名密钥

用户下载一个安装程序，装在自己的账户里，不要管理员权限。应用在后台下载新版，用户点“重启更新”或下次启动时换上。没有代码签名证书也能用，以后加证书只改打包参数。

| 方案 | 结论 |
| --- | --- |
| **Velopack** 1.2.161 | 安装、卸载、替换、失败退回、增量都现成 |
| 自己写 | 替换正在运行的程序、退回、安装和卸载都要自己做、自己测，没有好处 |
| MSIX | 不行。未签名的包带程序就要管理员用 PowerShell 装，[微软写明不要用来分发](https://learn.microsoft.com/en-us/windows/msix/package/unsigned-package) |
| winget | 不是自动更新：要用户自己跑 [`winget upgrade`](https://learn.microsoft.com/en-us/windows/package-manager/winget/upgrade)。以后可以当多一个下载渠道 |

**依赖**：MIT 许可。应用里多一个 279 KB 的 `Velopack.dll`，在 .NET 10 上没有别的依赖。打包工具 `vpk` 下载 147 MB，只在打包时用。仓库 2026-12-23 还有提交，最近的正式版是 2026-09-29，约 2600 星；提交主要来自一个人，这是它的风险。官方说[不收集数据](https://docs.velopack.io/troubleshooting/faq)。

## 必须照做的三条

1. **安装目录不能叫 `PulseBar`。** Velopack 装在 `%LOCALAPPDATA%\<packId>`，和数据目录在同一层。实测两者同名时：安装就删掉了里面的设置，卸载把整个目录删光。packId 定为 `top.pulsebar.app`，和 macOS 的标识相同；发布后不能再改。
2. **更新清单要先验签再用。** 见“防篡改”。验签放在更新源里，不能等下载完再做：下载一结束，Velopack 就用新包里的 `Update.exe` 换掉旧的（源码）。
3. **清单里没有本机这个版本的完整包，就不用增量。** 实测用自带的网址更新源从 1.0.0 跳到 1.0.2，提示成功，里面却留着 1.0.0 的旧文件：它遇到“没变”的文件不核对底包。原型的更新源加了一行判断，跳版本时改下完整包，实测正确。

## 防篡改

Velopack 自带的是清单里的 SHA256。实测：

| 情况 | 只靠自带校验 | 加上清单签名 |
| --- | --- | --- |
| 安装包传坏了，或者只改了安装包 | 拦住 | 拦住 |
| 安装包和清单一起改（例如 GitHub 账号被盗） | **照样装上** | 拦住 |

所以像 Mac 那样另加一把密钥。做法：打包后用 ECDSA P-256 私钥给 `releases.win.json` 签名，得到 `releases.win.json.sig`；公钥编进应用。清单里有每个包的 SHA256，签这一个文件就够。只用 .NET 自带的加密，不加依赖；应用里的代码见 `SignedReleases.cs`，约 40 行。Mac 的 Sparkle 用 Ed25519，两端各用各的密钥。

防不了的：第一次下载的安装程序（这时还没有公钥可比）；私钥泄露，或者构建机器被入侵。能改 Release 的人还可以放回旧清单，让用户收不到新版，但不能让应用降级。

私钥丢了，装好的应用就再也收不到更新，只能让用户重新下载安装。要离线备份一份。

## SmartScreen 和 Defender

**这台电脑测不出会不会拦**：Defender 没在运行，SmartScreen 和 Smart App Control 都关着，我没有去改。发布前要在一台默认设置的 Windows 上装一次、更新一次。

- 首次安装：会出现“Windows 已保护你的电脑”，要点“更多信息 → 仍要运行”。未签名时每个新版本都从零积累信誉（[文档](https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/smartscreen-reputation)）。
- 更新：SmartScreen 针对下载的文件。实测应用自己下载的更新没有“来自网络”标记；安装程序带着标记时，装出来的文件也没有。所以预计更新时不再提示。
- 开着 Smart App Control 的电脑：信誉不够的未签名程序会被直接拦住，不管是不是下载来的（同一篇文档）。没有证书就没有办法。
- 买证书也不会马上消除提示，EV 证书现在也不例外。微软推荐的 Artifact Signing 每月 9.99 美元起，要验证身份。

## 实测结果

测试应用和正式版一样自带 .NET，包约 65 MB。

| 项目 | 结果 |
| --- | --- |
| 1.0.0 更新到 1.0.1 | 成功，共 7–8 秒，其中应用不在的时间约 2–3 秒 |
| 真实的 PulseBar | 安装程序 74 MB，完整包 66 MB，v0.2.0 到现在的增量 1 MB |
| 安装 | 1–4 秒，不要管理员权限；占 208 MB，其中 65 MB 是留着做增量的完整包 |
| 快捷方式 | 只放开始菜单，不放桌面 |
| 开机自启 | 程序路径固定是 `…\current\PulseBar.exe`，更新后状态仍是开，照登录项的命令启动，打开的是新版 |
| 凭据 | 更新后 API key 和同步码直接能读，没有授权框 |
| 更新时正在写库 | 正常退出和被强制结束各测一次，SQLite 完整，没有写了一半的事务 |
| 下载断开、下载时被结束 | 旧版照常；再启动后更新成功 |
| 安装包被改 | 校验不过，旧版照常 |
| 目录不可写 | 下载前就失败，旧版照常 |
| 有程序占着安装目录 | 重试约 10 秒后放弃，旧版自己重新打开；放开后下次启动装上 |
| 旧版退不出去 | 等 60 秒后强制结束，照常更新 |
| 已装时再跑安装程序 | 换成新版，数据还在 |
| 卸载 | 安装目录、快捷方式、登录项都没了；数据和凭据保留 |

没测：磁盘写满；真正注销再登录；PulseBar 本身接上以后的样子。整个安装目录不可写时，如果包已经下载好，Velopack 会弹管理员授权（源码），默认位置不会遇到。

## 提示和重启

应用没有常规窗口，所以不弹窗，不发通知，也不自己重启。

- 每天查一次，查到就在后台下载。沿用现在的开关，关了就不查也不下。
- 下载好以后，面板底部现有的新版按钮改成“重启更新”，托盘菜单加同样一项，设置里也有。
- 点了以后走应用正常的退出步骤（同步先告别，窗口位置已存），再静默替换、重新打开。用 `WaitExitThenApplyUpdates`，不用 `ApplyUpdatesAndRestart`：后者直接结束进程。
- 没点的，下次启动时先静默装上。Velopack 自带的启动时安装会弹进度窗，要关掉，自己调静默的。
- 没装上时旧版会自己回来，显示“没装上，下次启动再试”。

## 接进应用要改的

- `Program.cs`：`VelopackApp.Build()…Run()` 放在最前面，在单实例锁之前。卸载回调里删登录项和通知登记。
- `UpdateChecker.cs`：从查 GitHub 接口改成读签名清单，加下载和安装。请求头仍固定为 `PulseBar`，不带版本和系统。
- 没经过安装的（开发时直接运行）只提示，不下载。
- `THIRD-PARTY-NOTICES.txt` 加 Velopack。

## 打包和发布

`Scripts/build_windows.ps1` 在 `dotnet publish` 后面接 `vpk pack`，不用另写流程。本机用它的产物打包通过，约 4–8 秒；`windows-2025` 上还没跑过，`vpk` 支持 .NET 8、9、10。`vpk` 和 `Velopack` 锁同一个版本。

每个 Release 的 Windows 文件：

| 文件 | 说明 |
| --- | --- |
| `PulseBar-<版本>-windows-x64-setup.exe` | 用户下载这个。由 `top.pulsebar.app-win-Setup.exe` 改名 |
| `releases.win.json`、`releases.win.json.sig` | 清单和签名，每版同名 |
| `top.pulsebar.app-<版本>-full.nupkg`、`…-delta.nupkg` | 更新包，名字写在清单里，不能改 |

不再发 zip。更新源就是 GitHub Releases，不走有限流的接口：

- 清单：`https://github.com/eiaao/PulseBar/releases/latest/download/releases.win.json`
- 更新包：`https://github.com/eiaao/PulseBar/releases/download/v<版本>/<文件>`

对共用流程的要求：

1. **未签名的 Windows 包不能再让 Release 变成预发布版。** `latest` 不含预发布版（[文档](https://docs.github.com/en/rest/releases/releases)）；v0.2.0 是预发布版，实测清单地址返回 404。文件名也不再带 `-unsigned`，是否签名写在更新说明里。
2. 新增 Secret `WINDOWS_UPDATE_KEY`（PEM 私钥）。没有它就让发布失败，不能发没签名的清单。
3. 打包前取上一个正式版的完整包来做增量：`vpk download github`。实测没有正式版时它只提示、返回 0，第一版就没有增量。
4. 所有文件一起进草稿，齐了再发布；发布以后不能单独换文件。
5. 以后有了证书：现在的脚本只签三个文件，要改用 `vpk --signParams`，因为 `Update.exe` 和安装程序只能在打包过程中签。实测用临时自签证书能签上安装程序、`Update.exe` 和应用文件，微软签过的不动。用真证书还没试过。已装的未签名版可以直接更新到签名版：Velopack 不检查代码签名（源码）。

## 重跑实测

```powershell
dotnet tool install vpk --version 1.2.161 --tool-path windows/dist/update-lab/tools
pwsh windows/tools/update-lab/build.ps1
python windows/tools/update-lab/lab.py            # 列出用例
python windows/tools/update-lab/lab.py happy skip clean
```

Velopack 文档：[更新的步骤](https://docs.velopack.io/integrating/overview)、[卸载](https://docs.velopack.io/integrating/uninstalling)、[签名](https://docs.velopack.io/packaging/signing)、[增量](https://docs.velopack.io/packaging/deltas)、[GitHub Actions](https://docs.velopack.io/distributing/github-actions)。
