#!/usr/bin/env python3
"""从 macOS 版的 UsagePricing.swift 导出 pricing.json。Swift 那份是唯一来源，改了价格就重跑一次。"""
import json
import re
from pathlib import Path

root = Path(__file__).resolve().parents[2]
swift = (root / "Sources/PulseBar/Usage/UsagePricing.swift").read_text(encoding="utf-8")


def num(text):
    return float(text.replace("_", ""))


def entry(kind, args):
    i, o = (num(x) for x in re.match(r"\s*([\d._]+),\s*([\d._]+)", args).groups())
    price = {"input": i, "output": o, "read": num(re.search(r"read:\s*([\d._]+)", args).group(1)), "write5m": 0, "write1h": 0}
    if kind == "claude":
        price |= {"write5m": i * 1.25, "write1h": i * 2}
    if kind == "gpt":
        price |= {"write5m": i * 1.25, "write1h": i * 1.25, "long": [272000, 2, 1.5]}
    if kind == "kimi":
        price |= {"write5m": i, "write1h": i * 2}
    if kind == "deepseek":
        price["peak"] = 2  # 高峰时段整次请求翻倍，时段在 UsageModels.cs 的 IsPeak
    if kind == "grok":
        price["long"] = [200000, 2, 2]
    if m := re.search(r"threshold: ([\d_]+), inputFactor: ([\d.]+), outputFactor: ([\d.]+)", args):
        price["long"] = [num(x) for x in m.groups()]
    elif "long: gemini200K" in args:
        price["long"] = [200000, 2, 1.5]
    if m := re.search(r"later: \(([\d_]+), \[([^\]]+)\]\)", args):
        price["later"] = [num(m.group(1)), *(num(x.strip()) for x in m.group(2).split(","))]
    return price


flash = re.search(r"geminiFlash = gemini\((.*)\)", swift).group(1)
table = {}
body = swift[swift.index("let prices: [String: Price] = ["):swift.index("/// 没有价格时返回 nil")]
for line in body.splitlines()[1:]:
    line = line.strip()
    if not line.startswith('"'):
        continue
    if m := re.match(r'"([^"]+)": geminiFlash,', line):
        table[m.group(1)] = entry("gemini", flash)
    elif m := re.match(r'"([^"]+)": (claude|gpt|flat|gemini|kimi|deepseek|grok)\((.*)\),$', line):
        table[m.group(1)] = entry(m.group(2), m.group(3))
    else:
        raise SystemExit(f"看不懂这一行：{line}")

out = root / "windows/PulseBar.Core/pricing.json"
out.write_text(json.dumps(table, indent=1) + "\n", encoding="utf-8")
print(len(table), "个型号")
