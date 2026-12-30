"""用真正的 PulseBar 走一遍 Windows 自动更新，约两分钟，不碰 GitHub。在 Windows 上跑：

    python Scripts/update-test/run_windows.py build   打 9.0.0 和 9.0.1 两个测试版
    python Scripts/update-test/run_windows.py         装、更新、卸载，最后清理
    python Scripts/update-test/run_windows.py rehearsal   发布演练：不用先 build，从 GitHub 的预发布 rehearsal 下载来跑；跳过要在更新源上动手脚的几种失败

测试版叫 PulseBarUpdateTest，安装目录、数据目录、登录项、凭据都和正式的分开；密钥随手生成。屏幕上会短暂出现测试版的面板和配置窗口。
"""
import ctypes, ctypes.wintypes as wt, http.server, json, os, shutil, subprocess, sys, threading, time, urllib.request, winreg
from pathlib import Path

REHEARSAL = "rehearsal" in sys.argv  # clean rehearsal 清理演练版
REPO = Path(__file__).resolve().parents[2]
WORK = REPO / "windows" / "dist" / ("rehearsal" if REHEARSAL else "update-test")
NAME = "PulseBarRehearsal" if REHEARSAL else "PulseBarUpdateTest"
LOCAL = Path(os.environ["LOCALAPPDATA"])
DATA, ROOT = LOCAL / NAME, LOCAL / f"top.pulsebar.{NAME}"
EXE = ROOT / "current" / "PulseBar.exe"
RUN = r"Software\Microsoft\Windows\CurrentVersion\Run"
OLD, NEW, PORT = "9.0.0", "9.0.1", 18473
PACKAGE = f"top.pulsebar.{NAME}-{NEW}-full.nupkg"
# 旧脚本也生成同名同版本的本地包，但它们会扫描真实用量。每次 build 都会重建 WORK。
ISOLATED_BUILD = WORK / "usage-isolated"


def build():
    if WORK.exists():
        # 先撤下完成标记，清理中断时也不会把残缺的目录当作一次成功的构建。
        ISOLATED_BUILD.unlink(missing_ok=True)
        shutil.rmtree(WORK)
    WORK.mkdir(parents=True)
    # 和 docs/release.md 里生成更新密钥的命令得到的格式相同。
    keys = "foreach ($n in 'key', 'other') { $k = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256); Set-Content \"$n.pem\" $k.ExportECPrivateKeyPem(); Set-Content \"$n.pub\" $k.ExportSubjectPublicKeyInfoPem() }"
    subprocess.run(["pwsh", "-NoProfile", "-Command", keys], cwd=WORK, check=True)
    env = {**os.environ, "WINDOWS_UPDATE_KEY": (WORK / "key.pem").read_text(), "RELEASE": "1"}
    for version in (OLD, NEW):
        t = time.time()
        subprocess.run(["pwsh", "-NoProfile", "-File", REPO / "Scripts/build_windows.ps1", "-Version", version, "-AppName", NAME, "-Feed", f"http://localhost:{PORT}/updates/windows/",
                        "-PublicKey", WORK / "key.pub", "-Out", f"windows/dist/update-test/{version}"], env=env, check=True)
        print(f"{version}：{time.time() - t:.0f} 秒")
    sign = "$k = [Security.Cryptography.ECDsa]::Create(); $k.ImportFromPem((Get-Content other.pem -Raw)); Set-Content other.sig ([Convert]::ToBase64String($k.SignData([IO.File]::ReadAllBytes(\"$PWD/" + f"{NEW}/release/releases.win.json" + "\"), 'SHA256'))) -NoNewline"
    subprocess.run(["pwsh", "-NoProfile", "-Command", sign], cwd=WORK, check=True)
    ISOLATED_BUILD.touch()


fault, requests = None, []


class Site(http.server.BaseHTTPRequestHandler):
    """localhost 当官网，只跳转；127.0.0.1 当 GitHub，给文件。"""
    protocol_version = "HTTP/1.1"
    def log_message(self, *_): pass

    def do_GET(self):
        name = self.path.rsplit("/", 1)[-1]
        if self.path.startswith("/updates/windows/"):
            self.send_response(302)
            self.send_header("Location", f"http://127.0.0.1:{PORT}/releases/latest/download/{name}")
            self.send_header("Content-Length", "0")
            return self.end_headers()
        requests.append((name, self.headers["User-Agent"], self.headers["Accept-Language"], self.headers["Host"]))
        body = (WORK / NEW / "release" / name).read_bytes()
        if fault == "清单被改" and name.endswith(".json"): body = body.replace(b'"Size":', b'"Size": ')
        if fault == "签名用了别的密钥" and name.endswith(".sig"): body = (WORK / "other.sig").read_bytes()
        if fault == "包被改" and name.endswith(".nupkg"): body = body[:9999] + bytes([body[9999] ^ 1]) + body[10000:]
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            if fault == "下载中断" and name.endswith(".nupkg"):
                for i in range(12): self.wfile.write(body[i * 1_000_000:(i + 1) * 1_000_000]); time.sleep(0.25)
                self.close_connection = True
                return self.connection.close()
            self.wfile.write(body)
        except ConnectionError: pass


class UI:
    def __init__(self):
        self.p = subprocess.Popen(["pwsh", "-NoProfile", "-STA", "-File", Path(__file__).with_name("ui.ps1")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, encoding="utf-8")

    def __call__(self, *words):
        self.p.stdin.write("\t".join(map(str, words)) + "\n"); self.p.stdin.flush()
        return json.loads(self.p.stdout.readline())


def pids():
    """只认安装目录里的那个 PulseBar.exe，不碰别处正在用的。"""
    out = subprocess.run(["pwsh", "-NoProfile", "-Command", f"@(Get-Process PulseBar -ErrorAction Ignore | Where-Object Path -eq '{EXE}').Id -join ' '"], capture_output=True, text=True).stdout
    return [int(p) for p in out.split()]


def version(): return (ROOT / "current" / "sq.version").read_text("utf-8-sig").split("<version>")[1].split("<")[0]
def settings(): return json.loads((DATA / "settings.json").read_text("utf-8"))
def packages(): return sorted(p.name for p in (ROOT / "packages").glob("*.nupkg"))
def downloads(): return sum(r[0].endswith(".nupkg") for r in requests)


results, began = [], time.time()
def check(what, ok, extra=""):
    results.append(bool(ok)); print(f"  {time.time() - began:4.0f} 秒 " + ("✓" if ok else "✗"), what, extra, flush=True)


def wait(condition, seconds=20):
    end = time.time() + seconds
    while time.time() < end:
        if value := condition(): return value
        time.sleep(0.2)
    return None


def launch():
    p = subprocess.Popen([EXE], cwd=LOCAL)
    wait(lambda: texts(p.pid))
    return p


def texts(pid):
    found = ui("texts", pid)
    return found if isinstance(found, list) else []


def press(pid, title, seconds=5):
    """界面随时会重搭，找到的按钮可能马上就被换掉，所以没点成就再找一次。"""
    end = time.time() + seconds
    while (result := ui("click", pid, title)) is not True:
        print("    没点成，再找一次：", title, result)
        if time.time() > end: return False
    return True


def leave(p, title):
    press(p.pid, title)
    try: p.wait(20)
    except subprocess.TimeoutExpired: print("    点了退出，20 秒没退：", texts(p.pid)); raise


def says(pid, text, seconds=20): return wait(lambda: next((t for t in texts(pid) if text in t), None), seconds)


def reopened(old, seconds=60):
    """重新打开、界面也出来了的那个。替换前后 Velopack 会把 PulseBar.exe 叫起来跑一下收尾步骤，那种没有界面，不算。"""
    return wait(lambda: next((p for p in pids() if p != old and texts(p)), None), seconds)


def shots(pid, language):
    words = json.loads((REPO / f"Resources/i18n/{language}.json").read_text("utf-8"))
    press(pid, words["popover.settings"]); time.sleep(1); ui("end", pid); time.sleep(0.5)
    for title, name in (("PulseBar", "panel"), (words["settings.windowTitle"], "settings")):
        path = WORK / "shots" / f"{name}-{language}.png"
        ui("shot", pid, title, path)


class Credential(ctypes.Structure):
    _fields_ = [("Flags", wt.DWORD), ("Type", wt.DWORD), ("TargetName", wt.LPWSTR), ("Comment", wt.LPWSTR), ("LastWritten", wt.FILETIME), ("BlobSize", wt.DWORD), ("Blob", ctypes.c_char_p),
                ("Persist", wt.DWORD), ("AttributeCount", wt.DWORD), ("Attributes", ctypes.c_void_p), ("Alias", wt.LPWSTR), ("UserName", wt.LPWSTR)]


def save_key(): assert ctypes.windll.advapi32.CredWriteW(ctypes.byref(Credential(0, 1, f"{NAME}/test-key", None, wt.FILETIME(), 7, b"sk-test", 2, 0, None, None, NAME)), 0)
def has_key(): return f"{NAME}/test-key" in subprocess.run("cmdkey /list", shell=True, capture_output=True, text=True, errors="replace").stdout


def login():
    with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN) as k:
        try: return winreg.QueryValueEx(k, NAME)[0]
        except FileNotFoundError: return None


def run():
    global fault
    assert not ROOT.exists() and not DATA.exists(), "上次没清理干净，先跑 clean（演练版是 clean rehearsal）"
    zh, en = (json.loads((REPO / f"Resources/i18n/{l}.json").read_text("utf-8")) for l in ("zh-CN", "en-US"))
    if REHEARSAL:
        shutil.rmtree(WORK, ignore_errors=True)
        (WORK / OLD / "release").mkdir(parents=True)
        print("下载旧版")
        release = json.load(urllib.request.urlopen("https://api.github.com/repos/eiaao/PulseBar/releases/tags/rehearsal"))
        setup = next(a for a in release["assets"] if a["name"].startswith(f"PulseBar-{OLD}-windows-x64-setup"))
        urllib.request.urlretrieve(setup["browser_download_url"], WORK / OLD / "release" / setup["name"])
    else:
        server = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Site)
        threading.Thread(target=server.serve_forever, daemon=True).start()
    (WORK / "shots").mkdir(exist_ok=True)

    print("安装旧版")
    # 面板悬浮，一启动就开着；不占快捷键。测试包在 AppState 里按安装名隔离，不读这台电脑的日志，也不探测 WSL。假的 DeepSeek key 用来看新版读不读得到凭据。
    DATA.mkdir()
    (DATA / "settings.json").write_text(json.dumps({"Language": "zh-CN", "RefreshMinutes": 7, "HotKey": None, "Dock": {"X": 60, "Y": 60},
        "Quotas": [{"Id": "test-key", "Provider": "deepseek", "ConsentedAt": "2026-01-01T00:00:00+00:00"}]}), "utf-8")
    save_key()
    subprocess.run([next((WORK / OLD / "release").glob("*setup*.exe")), "--silent"], timeout=60, check=True)
    check("装好，数据目录没动", version() == OLD and settings()["RefreshMinutes"] == 7)

    print("查到新版，不点")
    p = launch()
    check("面板提示新版", says(p.pid, zh["popover.update"].replace("{version}", NEW)))
    if not REHEARSAL: check("只取了清单和签名，经过跨域跳转", [r[0] for r in requests] == ["releases.win.json", "releases.win.json.sig"] and requests[0][3].startswith("127.0.0.1"), requests[0])
    shots(p.pid, "zh-CN")
    press(p.pid, zh["settings.login.title"])
    check("打开登录项", wait(login) == f'"{EXE}"', login())
    leave(p, zh["popover.quit"])
    (DATA / "settings.json").write_text(json.dumps({**settings(), "Language": "en-US"}), "utf-8")
    p = launch()
    says(p.pid, en["popover.update"].replace("{version}", NEW)); shots(p.pid, "en-US")
    check("退出重开还是旧版，没有下载", version() == OLD and downloads() == 0 and NEW not in str(packages()), packages())
    leave(p, en["popover.quit"])
    (DATA / "settings.json").write_text(json.dumps({**settings(), "Language": "zh-CN"}), "utf-8")

    p = launch()
    button, failed = zh["popover.update.install"], zh["popover.updateFailed"].split("{")[0]
    for fault, reason in () if REHEARSAL else (("清单被改", "没有通过校验"), ("签名用了别的密钥", "没有通过校验"), ("包被改", "没有通过校验"), ("下载中断", "连不上")):
        print(fault)
        before = downloads()
        clicked = press(p.pid, button)
        if fault == "下载中断":
            seen = set(); end = time.time() + 3
            while time.time() < end: seen |= {t for t in texts(p.pid) if "正在下载" in t}
            check("显示下载进度", seen, sorted(seen)); ui("shot", p.pid, "PulseBar", WORK / "shots" / "panel-downloading.png")
        # 上一次的原因在点的时候就清掉了，看到的一定是这一次的。
        text = says(p.pid, failed) if clicked and wait(lambda: ui("texts", p.pid) and any(zh["popover.update.retry"] == t for t in texts(p.pid))) else None
        check("说明原因，能再点", text and reason in text, text)
        check("旧版不动，还在运行", version() == OLD and p.poll() is None, f"下载 {downloads() - before} 次")
        ui("shot", p.pid, "PulseBar", WORK / "shots" / "panel-failed.png")
        button = zh["popover.update.retry"]

    print("别的程序占着安装目录")
    fault = None
    holder = subprocess.Popen(["cmd", "/c", "ping -n 300 127.0.0.1 >nul"], cwd=EXE.parent, creationflags=0x08000000)
    t = time.time(); press(p.pid, button); p.wait(300)
    back = reopened(p.pid)
    text = back and says(back, failed)
    check("旧版自己回来，说明原因", text and "占用" in text and version() == OLD, f"{time.time() - t:.0f} 秒 {text}")
    subprocess.run(["taskkill", "/T", "/F", "/PID", str(holder.pid)], capture_output=True)
    press(back, zh["popover.quit"]); wait(lambda: not pids())
    p = launch(); time.sleep(3)
    check("包已经下载好，重开也不会自己装上", version() == OLD and p.poll() is None and NEW in str(packages()), packages())

    print("点了更新")
    before = (settings(), login())
    t = time.time(); clicked = press(p.pid, zh["popover.update.install"]); p.wait(300); closed = time.time()
    new = reopened(p.pid)
    check("更新并重启", clicked and new and version() == NEW, f"从点击到旧版退出 {closed - t:.1f} 秒，到新版打开 {time.time() - t:.1f} 秒")
    says(new, zh["popover.quit"]); after = settings()
    check("不再提示新版", not any(NEW in x for x in texts(new)))
    check("设置还在", {k: v for k, v in after.items() if k != "Updates"} == {k: v for k, v in before[0].items() if k != "Updates"})
    check("登录项还在，指着新版", login() == before[1] == f'"{EXE}"')
    press(new, zh["popover.refresh"])
    rejected = json.loads((REPO / "Resources/i18n/zh-CN.json").read_text("utf-8"))["provider.deepseek.keyRejected"]
    check("新版读得到凭据（DeepSeek 拒绝了这个假 key，而不是说没填）", has_key() and says(new, rejected), rejected)
    zone = [str(f) for f in ROOT.rglob("*") if os.path.exists(f"{f}:Zone.Identifier")]
    check("没有“来自网络”标记", not zone, zone)
    press(new, zh["popover.settings"]); check("设置里是新版本号", says(new, NEW))

    print("卸载（应用开着）")
    subprocess.run([ROOT / "Update.exe", "uninstall", "--silent"], timeout=60)
    wait(lambda: not ROOT.exists(), 15)
    check("安装目录和登录项没了", not ROOT.exists() and login() is None, [str(f) for f in ROOT.rglob("*")][:5] if ROOT.exists() else "")
    check("数据和凭据还在", settings()["RefreshMinutes"] == 7 and has_key(), sorted(f.name for f in DATA.iterdir()))
    if not REHEARSAL: print("请求头都一样：", {r[1:3] for r in requests})


def clean():
    if (ROOT / "Update.exe").exists(): subprocess.run([ROOT / "Update.exe", "uninstall", "--silent"], timeout=60); wait(lambda: not ROOT.exists(), 15)
    if has_key(): subprocess.run(["cmdkey", f"/delete:{NAME}/test-key"], capture_output=True)
    shutil.rmtree(DATA, ignore_errors=True)
    for f in (LOCAL / "velopack").glob(f"*{NAME}*"): f.unlink()
    left = [str(f) for base in (LOCAL, LOCAL / "Temp", LOCAL / "velopack", Path(os.environ["APPDATA"]) / "Microsoft/Windows/Start Menu/Programs") if base.exists() for f in base.iterdir() if NAME.lower() in f.name.lower()]
    print("清理完毕，残留：", left, "登录项：", login(), "凭据：", has_key())


sys.stdout.reconfigure(encoding="utf-8")
if sys.argv[1:] == ["build"]: build()
elif sys.argv[1:2] == ["clean"]: clean()
elif not REHEARSAL and not ISOLATED_BUILD.is_file():
    sys.exit("请先运行 python Scripts/update-test/run_windows.py build，重新生成不读取本机和 WSL 用量的测试包。")
else:
    ui = UI()
    try: run()
    finally: ui.p.stdin.close(); clean()
    print(f"{sum(results)}/{len(results)} 通过"); sys.exit(not all(results))
