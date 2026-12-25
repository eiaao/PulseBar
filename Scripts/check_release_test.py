#!/usr/bin/env python3
"""check_release.py 的自测：在本机搭一个假的更新源，确认好的能过，该拦的拦得住。"""
import base64, contextlib, functools, hashlib, http.server, io, json, subprocess, tempfile, threading, unittest
from pathlib import Path

import check_release


def openssl(*arguments): return subprocess.run(["openssl", *map(str, arguments)], check=True, capture_output=True).stdout


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *_): pass


class CheckReleaseTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(); self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        openssl("genpkey", "-algorithm", "ed25519", "-out", self.root / "mac.pem")
        openssl("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", self.root / "win.pem")
        (self.root / "update-public-key.txt").write_bytes(base64.b64encode(openssl("pkey", "-in", self.root / "mac.pem", "-pubout", "-outform", "DER")[-32:]))
        (self.root / "update-public-key-windows.pem").write_bytes(openssl("ec", "-in", self.root / "win.pem", "-pubout"))
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=self.root))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close); self.addCleanup(server.shutdown)
        self.site = f"http://127.0.0.1:{server.server_port}"
        self.publish("1.2.3")

    def ed25519(self, data):
        (self.root / "data").write_bytes(data)
        return base64.b64encode(openssl("pkeyutl", "-sign", "-inkey", self.root / "mac.pem", "-rawin", "-in", self.root / "data")).decode()

    def ecdsa(self, data):
        """和 .NET 的 SignData 一样，r、s 各 32 字节直接相连。"""
        (self.root / "data").write_bytes(data)
        der = openssl("dgst", "-sha256", "-sign", self.root / "win.pem", self.root / "data")
        r = der[4:4 + der[3]]; s = der[6 + der[3]:]
        return base64.b64encode(b"".join(n.lstrip(b"\0").rjust(32, b"\0") for n in (r, s)))

    def publish(self, version):
        dmg, package = b"dmg" * 5000, b"package" * 5000
        dmg_name, package_name = f"PulseBar-{version}-macos-universal.dmg", f"top.pulsebar.app-{version}-full.nupkg"
        feed = f"""<rss xmlns:sparkle="{check_release.SPARKLE[1:-1]}"><channel><item><sparkle:version>{version}</sparkle:version>
            <enclosure url="{self.site}/windows/{dmg_name}" length="{len(dmg)}" sparkle:edSignature="{self.ed25519(dmg)}"/></item></channel></rss>\n""".encode()
        feed += f"<!-- sparkle-signatures:\nedSignature: {self.ed25519(feed)}\nlength: {len(feed)}\n-->\n".encode()
        manifest = json.dumps({"Assets": [{"Version": version, "Type": "Full", "FileName": package_name, "SHA256": hashlib.sha256(package).hexdigest().upper(), "Size": len(package)}]}).encode()
        self.files = {dmg_name: dmg, "appcast.xml": feed, f"PulseBar-{version}-windows-x64-setup-unsigned.exe": b"setup",
                      "releases.win.json": manifest, "releases.win.json.sig": self.ecdsa(manifest), package_name: package}
        self.write()

    def write(self):
        """官网两个目录跳转到同一处，这里就放两份同样的文件。"""
        sums = "".join(f"{hashlib.sha256(data).hexdigest()}  {name}\n" for name, data in self.files.items()).encode()
        for folder in ("mac", "windows"):
            (self.root / folder).mkdir(exist_ok=True)
            for name, data in {**self.files, "SHA256SUMS.txt": sums}.items(): (self.root / folder / name).write_bytes(data)

    def check(self, tag="v1.2.3"):
        with contextlib.redirect_stdout(io.StringIO()) as output: code = check_release.main(tag, self.site, self.root)
        return code, output.getvalue()

    def test_good(self):
        self.assertEqual(self.check(), (0, "v1.2.3 is fine: 6 files, 0 MB\n"))

    def test_feeds_still_on_another_version(self):
        code, text = self.check("v1.2.4")
        self.assertEqual(code, 1)
        self.assertIn("appcast.xml: version is 1.2.3, not 1.2.4", text)
        self.assertIn("releases.win.json: version is 1.2.3, not 1.2.4", text)
        self.assertIn("gh release edit v1.2.4 --repo eiaao/PulseBar --prerelease", text)

    def test_signed_with_other_keys(self):
        """文件和校验和都对得上，只有签名是别的密钥签的。"""
        openssl("genpkey", "-algorithm", "ed25519", "-out", self.root / "mac.pem")
        openssl("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", self.root / "win.pem")
        self.publish("1.2.3")
        code, text = self.check()
        self.assertEqual(code, 1)
        self.assertEqual([line for line in text.splitlines() if "bad signature" in line],
                         ["::error::appcast.xml: bad signature", "::error::PulseBar-1.2.3-macos-universal.dmg: bad signature", "::error::releases.win.json: bad signature"])

    def test_missing_file(self):
        (self.root / "windows/top.pulsebar.app-1.2.3-full.nupkg").unlink()
        code, text = self.check()
        self.assertEqual(code, 1)
        self.assertIn("top.pulsebar.app-1.2.3-full.nupkg: <HTTPError 404", text)


if __name__ == "__main__":
    unittest.main()
