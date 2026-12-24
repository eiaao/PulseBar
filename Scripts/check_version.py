"""tag 要和两个平台代码里写的版本号一致：检查更新就是拿它们比的。用法：check_version.py v1.2.3"""
import re
import sys
from pathlib import Path

root = Path(__file__).resolve().parent.parent
places = {
    "Scripts/build_app.sh": r"CFBundleShortVersionString</key><string>([^<]+)<",
    "windows/Directory.Build.props": r"<Version>([^<]+)<",
}
wanted = sys.argv[1].removeprefix("v")
wrong = [f"{path}: {found}" for path, pattern in places.items()
         if (found := re.search(pattern, (root / path).read_text(encoding="utf-8")).group(1)) != wanted]
if wrong:
    sys.exit(f"error: the tag says {wanted}, but\n" + "\n".join(wrong))
print(f"version {wanted}")
