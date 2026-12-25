#!/usr/bin/env python3
"""从公开地址核对刚发布的正式版：check_release.py <tag> [更新源的上级地址] [公钥目录]

核对两端更新源的版本、签名、大小、哈希，并把 SHA256SUMS.txt 里的每个文件完整下载一遍。
有问题就全部列出来，退出码为 1；不改动任何东西。要 openssl 3。
"""
import base64, hashlib, http.client, json, re, subprocess, sys, tempfile, urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def main(tag, site="https://pulsebar.top/updates", keys=ROOT / "Resources"):
    version, problems = tag.removeprefix("v"), []

    def check(ok, problem):
        if not ok: problems.append(problem)

    def get(url):
        """取不到就记下来，接着查别的，这样一次能看到全部问题。"""
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "PulseBar"}), timeout=120) as response:
                return response.read()
        except (OSError, http.client.HTTPException) as error:  # 后者是下载到一半断开
            problems.append(f"{url}: {error!r}")

    sums_text = get(f"{site}/windows/SHA256SUMS.txt")
    sums = {name: digest for digest, name in (line.split(maxsplit=1) for line in (sums_text or b"").decode().splitlines())}
    for pattern in (rf"PulseBar-{re.escape(version)}-macos-\w+\.dmg", r"appcast\.xml", rf"PulseBar-{re.escape(version)}-windows-x64-setup(-unsigned)?\.exe",
                    r"releases\.win\.json", r"releases\.win\.json\.sig", rf"top\.pulsebar\.app-{re.escape(version)}-full\.nupkg"):
        check(any(re.fullmatch(pattern, name) for name in sums), f"SHA256SUMS.txt has no {pattern}")
    files = {name: get(f"{site}/{'mac' if name == 'appcast.xml' else 'windows'}/{name}") for name in sums}
    for name, data in files.items():
        check(data is None or hashlib.sha256(data).hexdigest() == sums[name], f"{name}: SHA256 is not the one in SHA256SUMS.txt")

    if feed := files.get("appcast.xml"):
        # Sparkle 在文件末尾附一段注释，签的是注释之前的全部内容。
        public = b"MCowBQYDK2VwAyEA" + (keys / "update-public-key.txt").read_bytes().strip()  # 前面是 Ed25519 公钥固定的 DER 头
        signed = re.search(rb"<!-- sparkle-signatures:\nedSignature: (\S+)\nlength: (\d+)\n-->\s*$", feed)
        check(signed and int(signed[2]) == signed.start() and ed25519(public, signed[1], feed[:signed.start()]), "appcast.xml: bad signature")
        item = ET.fromstring(feed).find("channel/item")
        check(item.findtext(f"{SPARKLE}version") == version, f"appcast.xml: version is {item.findtext(f'{SPARKLE}version')}, not {version}")
        package = item.find("enclosure")
        name = package.get("url").rsplit("/", 1)[-1]
        dmg = get(package.get("url"))  # 应用从这个地址下载，不经过官网
        if dmg is not None:
            check(len(dmg) == int(package.get("length")), f"{name}: {len(dmg)} bytes, the feed says {package.get('length')}")
            check(ed25519(public, package.get(SPARKLE + "edSignature").encode(), dmg), f"{name}: bad signature")
            check(hashlib.sha256(dmg).hexdigest() == sums.get(name), f"{name}: the feed's download is not the file in SHA256SUMS.txt")

    if (manifest := files.get("releases.win.json")) and (signature := files.get("releases.win.json.sig")):
        check(ecdsa(keys / "update-public-key-windows.pem", signature, manifest), "releases.win.json: bad signature")
        package = next(a for a in json.loads(manifest)["Assets"] if a["Type"] == "Full")
        name = package["FileName"]
        check(package["Version"] == version, f"releases.win.json: version is {package['Version']}, not {version}")
        check(name in sums, f"{name}: in releases.win.json but not in SHA256SUMS.txt")
        if data := files.get(name):
            check(len(data) == package["Size"], f"{name}: {len(data)} bytes, releases.win.json says {package['Size']}")
            check(hashlib.sha256(data).hexdigest() == package["SHA256"].lower(), f"{name}: SHA256 is not the one in releases.win.json")

    if problems:
        for problem in problems: print(f"::error::{problem}")
        print(f"::error::{tag} is published but broken. Withdraw it now: gh release edit {tag} --repo eiaao/PulseBar --prerelease. See 撤回坏版本 in docs/release.md.")
        return 1
    print(f"{tag} is fine: {len(files)} files, {sum(map(len, files.values())) / 1e6:.0f} MB")
    return 0


def openssl(*arguments, **files):
    """以 @名字 引用临时文件。返回验签是否通过。"""
    with tempfile.TemporaryDirectory() as folder:
        for name, data in files.items(): (Path(folder) / name).write_bytes(data)
        return subprocess.run(["openssl", *(f"{folder}/{a[1:]}" if str(a).startswith("@") else a for a in arguments)], capture_output=True).returncode == 0


def ed25519(public, signature, data):
    pem = b"-----BEGIN PUBLIC KEY-----\n" + public + b"\n-----END PUBLIC KEY-----\n"
    return openssl("pkeyutl", "-verify", "-pubin", "-inkey", "@key", "-rawin", "-in", "@data", "-sigfile", "@signature", key=pem, data=data, signature=base64.b64decode(signature))


def ecdsa(key, signature, data):
    # .NET 签出来的是 r、s 各 32 字节直接相连，openssl 要 DER。
    raw = base64.b64decode(signature)
    numbers = [n.lstrip(b"\0") for n in (raw[:32], raw[32:])]
    body = b"".join(b"\x02" + bytes([len(n)]) + n for n in (b"\0" + n if n[0] & 0x80 else n for n in numbers))
    return openssl("dgst", "-sha256", "-verify", key, "-signature", "@signature", "@data", data=data, signature=b"\x30" + bytes([len(body)]) + body)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], *sys.argv[2:3], *map(Path, sys.argv[3:4])))
