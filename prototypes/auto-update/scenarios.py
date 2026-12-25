"""并行实测各种更新场景：scenarios.py <工作目录> [场景名...]。假更新源在 localhost:8123，结果打印在最后。"""
import http.server, os, plistlib, re, shutil, stat, subprocess, sys, threading, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

here = Path(__file__).resolve().parent
work = Path(sys.argv[1]).resolve()
tools = here / ".build/artifacts/sparkle/Sparkle/bin"
DEV = os.environ.get("DEV_SIGN", "")  # 代替 Developer ID 的签名身份

# 名字 → 选项。默认：ad-hoc 1.0.0 → ad-hoc 1.1.0，后台自动下载，装好就重启。
SCENARIOS = {
    "basic": dict(where="/Applications", prefs=dict(seed=True, keychain=True, notify=True, busy=True), quarantine=True),
    "applications": dict(where="/Applications"),
    "on-quit": dict(prefs=dict(onQuit=True), lifetime=12),
    "manual": dict(prefs=dict(manual=True)),
    "no-write": dict(readonly_dir=True),
    "from-dmg": dict(run_from_dmg=True),
    "truncated": dict(fault="truncate"),
    "tampered": dict(fault="flip"),
    "wrong-key": dict(fault="wrong-key"),
    "feed-edited": dict(fault="feed-edited"),
    "bad-codesign": dict(fault="bad-codesign"),
    "older": dict(versions=["1.1.0", "1.0.0"]),
    "to-signed": dict(versions=["1.0.0", "1.1.0", "1.2.0"], sign=["-", DEV, DEV], prefs=dict(seed=True, keychain=True, notify=True)),
}

def run(*args, **kw):
    r = subprocess.run([str(a) for a in args], capture_output=True, text=True, **kw)
    if r.returncode: raise RuntimeError(f"{args}: {r.stdout}{r.stderr}")
    return r.stdout.strip()

class Feed(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = work / "www" / self.path.lstrip("/")
        with (work / "requests.txt").open("a") as f: f.write(f"{self.path} {dict(self.headers)}\n")
        if not path.is_file(): self.send_error(404); return
        data = path.read_bytes()
        self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers()
        cut = path.with_suffix(".truncate").exists()
        self.wfile.write(data[: len(data) // 2] if cut else data)
        if cut: self.close_connection = True
    def log_message(self, *a): pass


def publish(name, version, sign, fault=""):
    """打包、签名、写更新源，和正式发布时要做的步骤一样。"""
    stage, www = work / name / f"stage-{version}", work / "www" / name
    stage.mkdir(parents=True); www.mkdir(parents=True, exist_ok=True)
    build(name, version, stage, sign)
    if fault == "bad-codesign": (stage / "UpdateLab.app/Contents/Info.plist").open("a").write("<!-- changed -->\n")
    # 用 zip 不用 DMG：终端里打 DMG 要挂载，会弹“访问可移除宗卷”
    archive = www / f"UpdateLab-{version}.zip"
    run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", stage / "UpdateLab.app", archive)
    signature = run(tools / "sign_update", "-p", "-f", work / ("wrong.key" if fault == "wrong-key" else "test.key"), archive)
    size = archive.stat().st_size
    if fault == "flip":
        data = bytearray(archive.read_bytes()); data[size // 2] ^= 0xFF; archive.write_bytes(data)
    if fault == "truncate": archive.with_suffix(".truncate").touch()
    feed = www / "new.xml"
    feed.write_text(f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>UpdateLab</title>
<item><title>{version}</title><sparkle:version>{version}</sparkle:version><sparkle:shortVersionString>{version}</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
<enclosure url="http://localhost:8123/{name}/{archive.name}" length="{size}" type="application/octet-stream" sparkle:edSignature="{signature}"/></item>
</channel></rss>
""")
    run(tools / "sign_update", "-f", work / "test.key", feed)
    if fault == "feed-edited": feed.write_text(feed.read_text().replace("<title>UpdateLab", "<title>Edited"))
    feed.rename(www / "appcast.xml")

def build(name, version, out, sign="-"):
    env = os.environ | {"LAB_ID": f"top.pulsebar.updatelab.{name}", "FEED_URL": f"http://localhost:8123/{name}/appcast.xml"}
    run(here / "build.sh", version, out, public, sign, env=env)

def info(app):
    signature = subprocess.run(["codesign", "-dvvv", str(app)], capture_output=True, text=True).stderr
    quarantine = subprocess.run(["xattr", "-r", "-l", str(app)], capture_output=True, text=True).stdout.count("com.apple.quarantine")
    return "version=%s cdhash=%s team=%s quarantined files=%d valid=%s" % (
        plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"],
        re.search(r"^CDHash=(\w{8})", signature, re.M)[1], re.search(r"TeamIdentifier=(.*)", signature)[1], quarantine,
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], capture_output=True).returncode == 0)

def running(app): return subprocess.run(["pgrep", "-f", str(app)], capture_output=True, text=True).stdout.split()

def scenario(name):
    o = SCENARIOS[name]
    versions, signs = o.get("versions", ["1.0.0", "1.1.0"]), o.get("sign", ["-"] * 3)
    ident, base = f"top.pulsebar.updatelab.{name}", work / name
    folder = base / "installed"; folder.mkdir(parents=True)
    build(name, versions[0], folder, signs[0])
    app, mount = folder / "UpdateLab.app", None
    if o.get("where"):
        app = Path(o["where"]) / f"UpdateLab-{name}.app"
        run("ditto", folder / "UpdateLab.app", app)
    publish(name, versions[1], signs[1], o.get("fault", ""))
    log = base / "log.txt"; log.touch()
    while subprocess.run(["security", "delete-generic-password", "-s", ident], capture_output=True).returncode == 0: pass
    run("defaults", "write", ident, "lab.log", log)
    run("defaults", "write", ident, "lab.marker", "written-before-update")
    run("defaults", "write", ident, "lab.lifetime", "-float", o.get("lifetime", 12))
    for key in o.get("prefs", {}): run("defaults", "write", ident, f"lab.{key}", "-bool", "YES")
    if o.get("run_from_dmg"):
        # 要先在“系统设置 → 隐私与安全性 → 文件与文件夹”允许终端访问可移除宗卷，不然这里会弹窗
        run("hdiutil", "create", "-quiet", "-srcfolder", folder, base / "app.dmg"); mount = base / "mount"
        run("hdiutil", "attach", "-quiet", "-readonly", "-nobrowse", "-mountpoint", mount, base / "app.dmg"); app = mount / "UpdateLab.app"
    if o.get("readonly_dir"): folder.chmod(0o555)
    before = info(app)
    run("open", "-n", "-g", app)
    if o.get("quarantine"):  # 应用已经在运行，再给旧的那份加上隔离标记，看更新后还在不在
        # 一定要等应用写了日志再加；加早了 Gatekeeper 会弹窗拦它
        while " pid=" not in log.read_text(): time.sleep(0.1)
        run("xattr", "-w", "com.apple.quarantine", "0081;00000000;UpdateLab;", app)
        before += " (quarantined after launch)"
    if len(versions) > 2:  # 第二次更新：等第一次更新后的那一版启动，再换更新源
        end = time.time() + 30
        while f"{versions[1]} pid" not in log.read_text() and time.time() < end: time.sleep(0.2)
        publish(name, versions[2], signs[2])
        time.sleep(1); run("open", "-n", "-g", app)
    # 最后启动的那一版会自己退出；日志 6 秒没有动静、应用也不在运行，就算结束
    end = time.time() + 45
    while time.time() < end:
        time.sleep(1)
        if time.time() - log.stat().st_mtime > 6 and not running(app): break
    if o.get("readonly_dir"): folder.chmod(0o755)
    report = f"\n===== {name}\nbefore: {before}\n{log.read_text()}after:  {info(app)}"
    leftovers = running(app)
    if leftovers: report += f"\nstill running: {leftovers}"
    if mount: run("hdiutil", "detach", "-quiet", "-force", mount)
    return report

if __name__ == "__main__":
    names = sys.argv[2:] or [n for n in SCENARIOS if n != "from-dmg" and (DEV or n != "to-signed")]
    if work.exists(): sys.exit(f"{work} already exists")
    (work / "www").mkdir(parents=True)
    run("swift", "build", "--package-path", here, "-c", "release")
    public = run("swift", here / "key.swift", work / "test.key"); run("swift", here / "key.swift", work / "wrong.key")
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 8123), Feed)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with ThreadPoolExecutor(12) as pool:
        for future in [pool.submit(scenario, n) for n in names]:
            try: print(future.result())
            except Exception as error: print(f"\nFAILED: {error!r}")
