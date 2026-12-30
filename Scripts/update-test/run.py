"""用真正的 PulseBar 实测应用内更新：run.py <应用> <工作目录> [场景...]

发布演练：run.py rehearsal <工作目录> [下载地址]。从 GitHub 的预发布 rehearsal 下载 9.0.0 的安装包，原样装上，点更新到 9.0.1；签名和公证也一起核对。下面说的是前一种。

把 build_app.sh 打好的应用改成测试标识、测试密钥和本机更新源，打出 0.9.0 和 0.9.1，再像用户那样点按钮。
更新源先从 localhost 跳转到 127.0.0.1，模拟 pulsebar.top 跳转到 GitHub。
终端要有“辅助功能”授权。数据在工作目录里，偏好和登录项用测试标识；结束后自动清理；click 中途失败会留下登录项，再跑成功一次就清掉。
"""
import http.server, json, os, plistlib, re, shutil, subprocess, sys, threading, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

root = Path(__file__).resolve().parent.parent.parent
work = Path(sys.argv[2]).resolve()
REHEARSAL = sys.argv[1] == "rehearsal"
source = None if REHEARSAL else Path(sys.argv[1]).resolve()
SIGNED = os.environ.get("SIGNED_APP")  # 另一份用证书签的应用，给 to-signed 用
ui_lock = threading.Lock()
requests = []

def run(*args, ok=True, **kw):
    r = subprocess.run([str(a) for a in args], capture_output=True, text=True, **kw)
    if ok and r.returncode: raise RuntimeError(f"{[str(a) for a in args]}: {(r.stdout + r.stderr)[-300:]}")
    return r.stdout.strip()

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        requests.append((self.path, self.headers["Host"], self.headers["User-Agent"], self.headers["Accept-Language"]))
        if self.server.server_port == 8124:
            self.send_response(302); self.send_header("Location", f"http://127.0.0.1:8123{self.path}"); self.end_headers(); return
        data = (work / "www" / self.path.lstrip("/")).read_bytes()
        self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers()
        if "truncated" in self.path and self.path.endswith(".zip"): data = data[: len(data) // 2]; self.close_connection = True
        self.wfile.write(data)
    def log_message(self, *a): pass

def make(app, original, name, version):
    """换掉标识、版本、更新源和公钥，重新签最外层。"""
    run("ditto", original, app)
    path = app / "Contents/Info.plist"; info = plistlib.loads(path.read_bytes())
    info |= {"CFBundleIdentifier": ident(name), "CFBundleShortVersionString": version, "CFBundleVersion": version, "SUPublicEDKey": public,
             "SUFeedURL": f"http://localhost:8124/{name}/appcast.xml", "NSAppTransportSecurity": {"NSAllowsLocalNetworking": True},
             "LSEnvironment": {"PULSEBAR_SUPPORT_DIR": str(work / name / "data"), "CFFIXED_USER_HOME": str(work / name / "home")}}
    if name == "scheduler": info["LSEnvironment"]["DYLD_INSERT_LIBRARIES"] = str(work / "fast_schedule.dylib")
    path.write_bytes(plistlib.dumps(info))
    authority = re.search(r"Authority=(Apple Development.*)", subprocess.run(["codesign", "-dvv", original], capture_output=True, text=True).stderr)
    run("codesign", "--force", "--timestamp=none", *(["--options", "runtime", "--sign", authority[1]] if authority else ["--sign", "-"]), app)

def ident(name): return "top.pulsebar.PulseBarRehearsal" if name == "rehearsal" else f"top.pulsebar.updatelab.{name}"
def version_of(app): return plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
def pid(app): return run("pgrep", "-f", f"^{app}/Contents/MacOS/PulseBar", ok=False)
def ui(app, *args): return run(work / "ui", pid(app), *args)

def wait(what, condition, seconds=60):
    end = time.time() + seconds
    while time.time() < end:
        if result := condition(): return result
        time.sleep(0.3)
    raise RuntimeError(f"timed out: {what}")

def no_usage(data):
    """关掉全部内置用量来源，不读这台电脑的日志。名单从源码取，以后加了来源也跟着关。"""
    ids = re.findall(r'UsageSource\(id: "(\w+)"', (root / "Sources/PulseBar/Usage/UsageSources.swift").read_text())
    data.mkdir(); (data / "usage-sources.json").write_text(json.dumps({"disabled": ids, "custom": []}))

def launch(app):
    # open 会把终端的环境变量带给应用，COPILOT_HOME、PULSEBAR_SUPPORT_DIR 这些会指到真实数据，只留必要的。
    env = {"HOME": str(Path.home()), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
    # 刚挂载好的磁盘映像，头几次 open 可能说找不到程序
    wait("launch", lambda: pid(app) or (run("open", "-g", app, ok=False, env=env), time.sleep(1), pid(app))[2], 15); time.sleep(2)

def popover(app, button):
    with ui_lock: return ui(app, "popover", button).splitlines()

def settings(app):
    """打开设置窗口（弹窗会因为别的窗口激活而关掉，设置窗口不会）。"""
    popover(app, "Settings"); time.sleep(1.5)

def rehearsal(address="https://github.com/eiaao/PulseBar/releases/download/rehearsal"):
    """演练版不改一个字节，所以数据就在它自己的 PulseBarRehearsal 目录里，结束后删掉。"""
    log = []; say = lambda text: log.append(f"  {text}")
    app, data, dmg = Path("/Applications/PulseBarRehearsal.app"), Path.home() / "Library/Application Support/PulseBarRehearsal", work / "old.dmg"
    if app.exists() or data.exists(): sys.exit(f"left from another run, look at them and delete them first: {app}, {data}")
    problems = []
    def gatekeeper(what, *args):
        verdict = subprocess.run(["spctl", "--assess", "-vv", *map(str, args)], capture_output=True, text=True).stderr
        say(f"Gatekeeper on the {what}: {' / '.join(verdict.splitlines()[:3])}")
        if "source=Notarized Developer ID" not in verdict: problems.append(f"the {what} is not notarized")
    try:
        run("curl", "-fsSL", "-o", dmg, f"{address}/PulseBar-9.0.0-macos-universal.dmg")
        gatekeeper("disk image", "--type", "open", "--context", "context:primary-signature", dmg)
        run("hdiutil", "attach", "-quiet", "-readonly", "-nobrowse", "-mountpoint", work / "mount", dmg)
        run("ditto", work / "mount/PulseBarRehearsal.app", app)
        gatekeeper("old version", "--type", "execute", app)
        no_usage(data)
        for k, *v in [("pb.language", "en-US"), ("pb.hotKey", "-data", "6e756c6c")]: run("defaults", "write", ident("rehearsal"), k, *v)
        launch(app); first = pid(app)
        wait("the daily check", lambda: run("defaults", "read", ident("rehearsal"), "pb.updateLatest", ok=False) == "9.0.1", 60)
        say(f"{version_of(app)} found 9.0.1 by itself and did not install it")
        popover(app, "Update and restart"); clicked = time.time()
        wait("update", lambda: version_of(app) == "9.0.1" and pid(app) not in ("", first), 300); time.sleep(2)
        say(f"clicked: {version_of(app)} running after {time.time() - clicked - 2:.0f} s")
        gatekeeper("new version", "--type", "execute", app)
    except Exception as error: problems.append(str(error))
    finally:
        run("pkill", "-f", f"^{app}/Contents/MacOS/PulseBar", ok=False); time.sleep(1)
        run("hdiutil", "detach", "-quiet", "-force", work / "mount", ok=False)
        for folder in (app, data, *(Path.home() / "Library" / place / ident("rehearsal") for place in ("Caches", "HTTPStorages"))): shutil.rmtree(folder, ignore_errors=True)
        run("defaults", "delete", ident("rehearsal"), ok=False)
        (Path.home() / f"Library/Preferences/{ident('rehearsal')}.plist").unlink(missing_ok=True)
    return "\n".join([f"FAIL rehearsal: {'; '.join(problems)}" if problems else "PASS rehearsal", *log])

def scenario(name):
    log = []; say = lambda text: log.append(f"  {text}")
    folder = work / name; (folder / "stage").mkdir(parents=True); (folder / "home").mkdir(); no_usage(folder / "data"); www = work / "www" / name; www.mkdir(parents=True)
    app = Path(f"/Applications/PulseBarLab-{name}.app")
    try:
        make(app, source, name, "0.9.0")
        new = folder / "stage/PulseBar.app"; make(new, Path(SIGNED) if name == "to-signed" else source, name, "0.9.1")
        archive = www / "PulseBar.zip"; run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", new, archive)
        run(root / "Scripts/build_appcast.sh", new, archive, f"http://localhost:8124/{name}/PulseBar.zip", env=os.environ | {"SPARKLE_PRIVATE_KEY": key})
        if name == "tampered": data = bytearray(archive.read_bytes()); data[len(data) // 2] ^= 0xFF; archive.write_bytes(data)
        if name == "feed-edited": feed = www / "appcast.xml"; feed.write_text(feed.read_text().replace("<title>PulseBar", "<title>Edited"))
        for k, *v in [("pb.language", "en-US"), ("pb.hotKey", "-data", "6e756c6c"), ("pb.appearance", "dark")]: run("defaults", "write", ident(name), k, *v)
        fetched = lambda: [r[0] for r in requests if r[0].startswith(f"/{name}/") and r[1] == "127.0.0.1:8123"]
        if name == "from-dmg":
            # 不用 hdiutil create：它要挂载可写的磁盘映像，会弹“访问可移除宗卷”
            (folder / "dmg").mkdir(); app.rename(folder / "dmg/PulseBar.app")
            run("hdiutil", "makehybrid", "-quiet", "-hfs", "-o", folder / "app.dmg", folder / "dmg")
            run("hdiutil", "attach", "-quiet", "-readonly", "-nobrowse", "-mountpoint", folder / "mount", folder / "app.dmg"); app = folder / "mount/PulseBar.app"

        if name in ("click", "to-signed"):
            launch(app); first = pid(app)
            settings(app); set_login(app, True)
            say(f"launched {version_of(app)}, login switch on")
            wait("the daily check", fetched, 45); time.sleep(3)
            say(f"30 s later it checked by itself; fetched: {fetched()}")
            say("settings: " + " / ".join(t for t in ui(app, "texts").splitlines() if "0.9" in t))
            say("popover: " + " / ".join(t for t in popover(app, "Quit") if "available" in t or "Update and" in t))
            wait("quit", lambda: not pid(app)); time.sleep(8)
            say(f"quit without clicking: {version_of(app)} on disk, running: {bool(pid(app))}, fetched: {fetched()}")
            launch(app); say(f"reopened: {version_of(app)}")
            second = pid(app)
            popover(app, "Update and restart")
            wait("update", lambda: version_of(app) == "0.9.1" and pid(app) not in ("", second)); time.sleep(2)
            say(f"clicked: {version_of(app)} running, new process: {pid(app) not in (first, second)}, fetched: {fetched()}")
            settings(app)
            say("settings: " + " / ".join(t for t in ui(app, "texts").splitlines() if "0.9" in t or "Up to date" in t or "available" in t))
            if not login(app): raise RuntimeError("the login item is gone")
            say(f"login switch still on; appearance: {run('defaults', 'read', ident(name), 'pb.appearance')}; quarantine: {'quarantine' in run('xattr', '-r', app)}")
            set_login(app, False)
        elif name == "scheduler":
            # 打开 Sparkle 自己的定时检查（间隔改成 10 秒）：不点照样不能装，点了照样能装
            run("defaults", "write", ident(name), "SUEnableAutomaticChecks", "-bool", "YES")
            run("defaults", "write", ident(name), "SUScheduledCheckInterval", "-int", "10")
            launch(app); first = pid(app)
            wait("our own check", fetched, 45)
            wait("Sparkle's own check", lambda: len(fetched()) > 1 or pid(app) != first, 40); time.sleep(5)
            say(f"after Sparkle checked by itself: {version_of(app)}, same process: {pid(app) == first}, fetched: {fetched()}")
            if pid(app) != first or any(f.endswith(".zip") for f in fetched()): raise RuntimeError("installed without a click")
            popover(app, "Update and restart")
            wait("update after the click", lambda: version_of(app) == "0.9.1" and pid(app) not in ("", first), 30)
            say(f"clicked: {version_of(app)}, fetched: {fetched()}")
        else:
            run("defaults", "write", ident(name), "pb.updateLatest", "0.9.1"); launch(app); before = pid(app)
            settings(app); ui(app, "press", "Update and restart")
            text = wait("the message", lambda: [t for t in ui(app, "texts").splitlines() if "Couldn’t update" in t])
            say(text[0]); say(f"still {version_of(app)}, same process: {pid(app) == before}, fetched: {fetched()}")
        return f"PASS {name}\n" + "\n".join(log)
    except Exception as error:
        return f"FAIL {name}: {error}\n" + "\n".join(log)
    finally:
        run("pkill", "-f", f"^{app}/Contents/MacOS/PulseBar", ok=False); time.sleep(1)
        if name == "from-dmg": run("hdiutil", "detach", "-quiet", "-force", folder / "mount", ok=False)
        elif app.exists(): shutil.rmtree(app)
        run("defaults", "delete", ident(name), ok=False)
        for place in ("Caches", "HTTPStorages"): shutil.rmtree(Path.home() / "Library" / place / ident(name), ignore_errors=True)
        (Path.home() / f"Library/Preferences/{ident(name)}.plist").unlink(missing_ok=True)

def login(app): return any(re.search(r"Open at login.*\b1$", t) for t in ui(app, "texts").splitlines())
def set_login(app, on):
    if login(app) != on: ui(app, "press", "Open at login"); wait(f"login switch {on}", lambda: login(app) == on, 10)

work.mkdir(parents=True); (work / "www").mkdir()
run("swiftc", "-o", work / "ui", root / "Scripts/update-test/ui.swift")
if REHEARSAL:
    result = rehearsal(*sys.argv[3:]); print(result); shutil.rmtree(work)
    sys.exit(result.startswith("FAIL"))
run("clang", "-dynamiclib", "-fobjc-arc", "-framework", "Foundation", "-o", work / "fast_schedule.dylib", root / "Scripts/update-test/fast_schedule.m")
key, public = run("swift", "-e", "import CryptoKit; let k = Curve25519.Signing.PrivateKey(); print(k.rawRepresentation.base64EncodedString()); print(k.publicKey.rawRepresentation.base64EncodedString())").split()
for port in (8123, 8124): threading.Thread(target=http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever, daemon=True).start()
names = sys.argv[3:] or ["click", "scheduler", *(["to-signed"] if SIGNED else []), "tampered", "feed-edited", "truncated", "from-dmg"]
with ThreadPoolExecutor(7) as pool: results = list(pool.map(scenario, names))
print("\n".join(results)); print("headers sent:", {r[2:] for r in requests})
shutil.rmtree(work)
sys.exit(any(r.startswith("FAIL") for r in results))
