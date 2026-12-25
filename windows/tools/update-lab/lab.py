"""自动更新的实测。先跑 build.ps1，再用 Windows 上的 Python 跑：python lab.py 用例...（不写就列出用例）
全程静默安装，没有窗口；只碰名字里带 updatelab / PulseBarUpdateLab 的目录、注册表和凭据。最后跑 clean。"""
import ctypes, hashlib, http.server, json, os, shutil, sqlite3, subprocess, sys, threading, time, winreg, zipfile
from pathlib import Path

WORK = Path(__file__).resolve().parents[2] / "dist" / "update-lab"
LOCAL = Path(os.environ["LOCALAPPDATA"])
DATA, ROOT = LOCAL / "PulseBarUpdateLab", LOCAL / "top.pulsebar.updatelab"
EXE, LOG = ROOT / "current" / "UpdateLab.exe", DATA / "log.txt"
VELO_LOG = LOCAL / "velopack" / "velopack_top.pulsebar.updatelab.log"
FULL = "top.pulsebar.updatelab-1.0.1-full.nupkg"
fault, requests, latest = None, [], "b"


class Releases(http.server.BaseHTTPRequestHandler):
    """/latest/download/文件 和 /download/v版本/文件，和 GitHub 的地址一样。"""
    def log_message(self, *_): pass

    def do_GET(self):
        requests.append((self.path, self.headers["User-Agent"]))
        name = self.path.split("?")[0].rsplit("/", 1)[-1]
        folder = WORK / ("evil" if fault == "evil" and (WORK / "evil" / name).exists() else latest)
        if not (folder / name).exists(): return self.send_error(404)
        body = (folder / name).read_bytes()
        package = name.endswith(".nupkg")
        if fault == "tamper" and package: body = body[:len(body) // 2] + bytes([body[len(body) // 2] ^ 1]) + body[len(body) // 2 + 1:]
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if fault in ("cut", "stall") and package:
            self.wfile.write(body[:len(body) // 2]); self.wfile.flush()
            if fault == "stall": time.sleep(20)
            return self.connection.close()
        try: self.wfile.write(body)
        except ConnectionError: pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Releases)
threading.Thread(target=server.serve_forever, daemon=True).start()


def plan(**k):
    DATA.mkdir(exist_ok=True)
    (DATA / "lab.json").write_text(json.dumps({"Releases": f"http://127.0.0.1:{server.server_port}", **k}))


def log(): return LOG.read_text("utf-8") if LOG.exists() else ""


def install(folder="a", *extra):
    t = time.time()
    setup = next((WORK / folder).glob("*-Setup.exe"))
    r = subprocess.run([setup, "--silent", *extra], timeout=60)
    print(f"  安装 {folder}：返回 {r.returncode}，{time.time() - t:.1f} 秒")


def fresh():
    """装回 1.0.0，日志清空；登录项、两条凭据、扫描库都备好。"""
    global fault
    fault = None
    LOG.unlink(missing_ok=True)
    plan(StaySeconds=0)
    install()
    start("--prepare").wait(20)


def start(*args): return subprocess.Popen([EXE, *args])


def until(text, seconds=40, count=1):
    end = time.time() + seconds
    while time.time() < end:
        if log().count(text) >= count: return True
        time.sleep(0.1)
    return False


def show(only=None):
    for line in log().splitlines():
        if not only or only in line: print("   ", line[:330])


def installed():
    """装好的版本看 sq.version。"""
    text = (ROOT / "current" / "sq.version").read_text("utf-8-sig")
    return text.split("<version>")[1].split("<")[0]


def velo(*words):
    for line in VELO_LOG.read_text("utf-8", "replace").splitlines()[-60:]:
        if any(w in line for w in words): print("    velopack:", line[:260])


def scan_ok():
    with sqlite3.connect(DATA / "scan.sqlite") as db:
        whole = db.execute("SELECT count(*), sum(c = 200) FROM (SELECT count(*) c FROM t GROUP BY batch)").fetchone()
        print(f"  扫描库：{db.execute('PRAGMA integrity_check').fetchone()[0]}，{whole[0]} 批，其中完整的 {whole[1]} 批")


def happy():
    fresh(); before = requests.copy(); t = time.time()
    plan(Update=True, Scan=True)
    start()
    ok = until("start restarted=True", 40)
    print(f"  重启到新版：{ok}，从启动旧版算起 {time.time() - t:.1f} 秒；现在是 {installed()}")
    until("exit", 10, 3); show(); scan_ok()
    for r in requests[len(before):]: print("   ", *r)
    zones = [p for p in ROOT.rglob("*") if os.path.exists(f"{p}:Zone.Identifier")]
    print("  带“来自网络”标记的文件：", zones)
    login_command()


def login_command():
    """照着登录项里写的命令启动，看打开的是不是新版。真正的 Run 项没有动。"""
    with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\PulseBarUpdateLab\CurrentVersion\Run") as k: command = winreg.QueryValueEx(k, "PulseBar")[0]
    plan(StaySeconds=0); n = log().count("start "); subprocess.Popen(command); until("start ", 10, n + 1)
    print("  登录项：", command); print("   ", [l for l in log().splitlines() if "start " in l][-1][:200])


def rejected(kind, **k):
    global fault
    fresh(); fault = kind; plan(Update=True, **k); start().wait(60); time.sleep(1)
    print("  装着的版本：", installed(), "；packages：", [p.name for p in (ROOT / "packages").iterdir()]); show("failed"); show("downloaded")


def skipped(verify):
    global latest
    fresh(); latest = "c"; plan(Update=True, Verify=verify); start(); ok = until("start restarted=True", 40); latest = "b"
    print("  更新成功：", ok, installed(), "；note.txt（应是 new）：", (EXE.parent / "note.txt").read_text().strip()); show("check")
    print("   ", [r[0].rsplit("/", 1)[-1] for r in requests if "1.0.2" in r[0]]); velo("patch process", "Error", "falling back")


def skip():
    """跳过一个版本：1.0.0 直接到 1.0.2，清单里只有 1.0.1 到 1.0.2 的增量。"""
    skipped(True)


def skip_raw():
    """同上，但用 Velopack 自带的更新源，不加“底包要对得上”的规则。"""
    skipped(False)


def tamper(): rejected("tamper")


def make_evil():
    """攻击者能改 Release 上的文件：包里加一个文件，清单里的校验值也一起改对，只是没有私钥。"""
    out = WORK / "evil"; out.mkdir(exist_ok=True)
    shutil.copy(WORK / "b" / FULL, out / FULL)
    with zipfile.ZipFile(out / FULL, "a") as z: z.writestr("lib/app/evil.txt", "evil")
    feed = json.loads((WORK / "b" / "releases.win.json").read_text("utf-8-sig")); body = (out / FULL).read_bytes()
    asset = next(a for a in feed["Assets"] if a["FileName"] == FULL)
    asset.update(SHA1=hashlib.sha1(body).hexdigest().upper(), SHA256=hashlib.sha256(body).hexdigest().upper(), Size=len(body))
    (out / "releases.win.json").write_text(json.dumps({"Assets": [asset]}))


def evil_unsigned():
    global fault
    make_evil(); fresh(); fault = "evil"; plan(Update=True, Verify=False); start(); until("start restarted=True", 40)
    print("  只靠 Velopack 自带校验：装着", installed(), "，evil.txt 装进去了：", (EXE.parent / "evil.txt").exists())


def evil_signed():
    make_evil(); rejected("evil"); print("  evil.txt 装进去了：", (EXE.parent / "evil.txt").exists())


def cut():
    rejected("cut")
    global fault
    fault = None; start(); print("  网络恢复后重试成功：", until("start restarted=True", 40), installed())


def killed():
    global fault
    fresh(); fault = "stall"; plan(Update=True); p = start(); until("check 1.0.1", 20); time.sleep(2); p.kill(); p.wait()
    print("  下载到一半被结束，packages：", [x.name for x in (ROOT / "packages").iterdir()])
    fault = None; start(); print("  再启动后更新成功：", until("start restarted=True", 40), installed())


def readonly():
    """安装目录不可写。下载就该失败；走不到替换，也就不会弹管理员授权。"""
    fresh(); me = os.environ["USERNAME"]; packages = str(ROOT / "packages")
    subprocess.run(["icacls", packages, "/deny", f"{me}:(OI)(CI)(WD,AD)"], capture_output=True, check=True)
    try: plan(Update=True); start().wait(60)
    finally: subprocess.run(["icacls", packages, "/remove:d", me], capture_output=True, check=True)
    print("  装着的版本：", installed()); show("failed")


def locked():
    """别的程序占着安装目录（这里是工作目录停在里面的 cmd）。"""
    fresh(); holder = subprocess.Popen(["cmd", "/c", "ping -n 30 127.0.0.1 >nul"], cwd=EXE.parent, creationflags=0x08000000)
    t = time.time(); plan(Update=True); start(); back = until("start restarted=True", 50)
    print(f"  旧版自己重新打开：{back}，{time.time() - t:.1f} 秒；装着的版本：{installed()}"); velo("ERROR", "Unable")
    subprocess.run(["taskkill", "/T", "/F", "/PID", str(holder.pid)], capture_output=True); time.sleep(1)
    start(); print("  放开后，下次启动自动装上：", until("v1.0.1", 40), installed())


def hang():
    """旧版退不出去：Update.exe 最多等 60 秒，然后强制结束。扫描正在写库。"""
    fresh(); t = time.time(); plan(Update=True, Scan=True, Hang=True); start(); ok = until("start restarted=True", 90)
    print(f"  {ok}，{time.time() - t:.1f} 秒，装着 {installed()}"); velo("Killing", "Failed to wait"); scan_ok()


def zone():
    """给安装程序加上浏览器会加的“来自网络”标记，看装出来的文件带不带。"""
    setup = WORK / "a" / "top.pulsebar.updatelab-win-Setup.exe"
    Path(f"{setup}:Zone.Identifier").write_text("[ZoneTransfer]\nZoneId=3\n"); fresh(); os.remove(f"{setup}:Zone.Identifier")
    print("  装出来带标记的文件：", [str(p) for p in ROOT.rglob("*") if os.path.exists(f"{p}:Zone.Identifier")])


def places():
    fresh()
    print("  安装目录：", ROOT, sorted(p.name for p in ROOT.iterdir()))
    print("  大小：", sum(p.stat().st_size for p in ROOT.rglob("*") if p.is_file()) // 1_000_000, "MB")
    print("  快捷方式：", [str(p) for base in (Path(os.environ["APPDATA"]) / "Microsoft/Windows/Start Menu", Path.home() / "Desktop") for p in base.rglob("PulseBar Update Lab*")])
    print("  以管理员身份运行：", bool(ctypes.windll.shell32.IsUserAnAdmin()))
    with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Microsoft\Windows\CurrentVersion\Uninstall\top.pulsebar.updatelab") as k:
        for name in ("DisplayName", "DisplayVersion", "UninstallString", "QuietUninstallString"): print("   ", name, "=", winreg.QueryValueEx(k, name)[0])


def reinstall():
    """已经装着时再跑一次安装程序（新版的）。"""
    fresh(); install("b"); print("  装着的版本：", installed(), "；数据还在：", LOG.exists())


def uninstall():
    fresh(); subprocess.run([ROOT / "Update.exe", "uninstall", "--silent"], timeout=60); time.sleep(5)
    print("  安装目录还在：", ROOT.exists(), "；数据目录：", sorted(p.name for p in DATA.iterdir())); show("hook uninstall")
    with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\PulseBarUpdateLab\CurrentVersion\Run") as k: print("  登录项还剩：", winreg.QueryInfoKey(k)[1])
    print("  凭据：", subprocess.run("cmdkey /list | findstr update-lab", shell=True, capture_output=True, text=True).stdout.split())


def collide():
    """反面例子：安装目录和数据目录同名（都在 %LOCALAPPDATA%\\PulseBarUpdateLab）。"""
    shutil.rmtree(DATA, ignore_errors=True); DATA.mkdir(); (DATA / "settings.json").write_text("用户的设置", "utf-8")
    install("collide"); print("  安装后 settings.json 还在：", (DATA / "settings.json").exists(), sorted(p.name for p in DATA.iterdir()))
    (DATA / "settings.json").write_text("用户的设置", "utf-8")
    subprocess.run([DATA / "Update.exe", "uninstall", "--silent"], timeout=60); time.sleep(5)
    print("  卸载后数据目录：", sorted(p.name for p in DATA.iterdir()) if DATA.exists() else "整个没了")


def clean():
    if (ROOT / "Update.exe").exists(): subprocess.run([ROOT / "Update.exe", "uninstall", "--silent"], timeout=60); time.sleep(5)
    for target in ("update-lab-key", "update-lab-sync"): subprocess.run(["cmdkey", f"/delete:PulseBar/{target}"], capture_output=True)
    shutil.rmtree(DATA, ignore_errors=True)
    subprocess.run(["reg", "delete", r"HKCU\Software\PulseBarUpdateLab", "/f"], capture_output=True)
    for f in (LOCAL / "velopack").glob("*pdatelab*"): f.unlink()
    for f in (LOCAL / "velopack").glob("*UpdateLab*"): f.unlink()
    print("  残留：", [str(p) for base in (LOCAL, LOCAL / "Temp", LOCAL / "velopack") if base.exists() for p in base.iterdir() if "updatelab" in p.name.lower()])


cases = {f.__name__: f for f in (places, happy, skip, skip_raw, tamper, evil_unsigned, evil_signed, cut, killed, readonly, locked, hang, zone, reinstall, uninstall, collide, clean)}
sys.stdout.reconfigure(encoding="utf-8")
if len(sys.argv) < 2: print(*cases)
for name in sys.argv[1:]:
    print(f"== {name}：{(cases[name].__doc__ or '').splitlines()[0] if cases[name].__doc__ else ''}", flush=True)
    t = time.time(); cases[name](); print(f"  （{time.time() - t:.0f} 秒）", flush=True)
