#!/usr/bin/env python3
"""检查 Sources/ 里的界面文字和词条。规范见 docs/i18n.md。

1. 字符串里不许有中文（注释除外）；确实需要的，在同一行写 `// i18n:allow`。
2. 代码里用到的词条 key 必须存在，模板要的 {placeholder} 必须都传了。
3. 每条词条都要有代码在用；JSON 里不许有重复的 key。

用法：python3 Scripts/i18n_lint.py [源码目录]；有问题时退出码为 1。
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HAN = re.compile(r"[\u3400-\u9fff\uf900-\ufaff\u3000-\u303f\uff00-\uffef]")
ALLOW = re.compile(r"//\s*i18n:allow\b")
PLACEHOLDER = re.compile(r"\{(\w+)\}")
CALL = re.compile(r"\b(?:t|LocalizedMessage)\(")
# 由代码拼出来的后缀：LocalizedMessage.text 用 .one，LocalizedMessage.short 用 .short。
DERIVED = (".one", ".short")


def scan(source):
    """把源码切成注释和字符串。返回 (去掉注释的源码, [(起点, 终点)])，长度和换行都不变。

    插值 \\(...) 里的代码会继续往里扫，嵌套的字符串单独算一段。
    """
    code, strings = list(source), []

    def blank(start, end):
        for k in range(start, end):
            if code[k] != "\n":
                code[k] = " "

    def walk(i, in_interpolation):
        depth = 0
        while i < len(source):
            if source.startswith("//", i):
                end = source.find("\n", i)
                end = len(source) if end < 0 else end
                blank(i, end)
                i = end
            elif source.startswith("/*", i):
                level, end = 1, i + 2
                while level and end < len(source):
                    if source.startswith("/*", end):
                        level, end = level + 1, end + 2
                    elif source.startswith("*/", end):
                        level, end = level - 1, end + 2
                    else:
                        end += 1
                blank(i, end)
                i = end
            elif opening := re.compile(r'(#*)("""|")').match(source, i):
                i = string(opening)
            else:
                if in_interpolation:
                    depth += {"(": 1, ")": -1}.get(source[i], 0)
                    if depth < 0:
                        return i + 1
                i += 1
        return i

    def string(opening):
        hashes, quote = opening.groups()
        start = i = opening.end()
        while i < len(source):
            if source.startswith(quote + hashes, i):
                strings.append((start, i))
                return i + len(quote + hashes)
            if source.startswith("\\" + hashes, i):
                i += 1 + len(hashes)
                if source[i] == "(":
                    strings.append((start, i))
                    start = i = walk(i + 1, True)
                else:
                    i += 1
            else:
                i += 1
        raise ValueError("unterminated string")

    walk(0, False)
    return "".join(code), strings


def call_body(code, start):
    """从左括号之后取到配对的右括号。字符串里的括号都是成对的，够用。"""
    depth = 1
    for i in range(start, len(code)):
        depth += {"(": 1, ")": -1}.get(code[i], 0)
        if depth == 0:
            return code[start:i]
    return code[start:]


def key_pattern(literal):
    """`history.\\(unit).average` 这种拼出来的 key，插值部分可以是任意一段。"""
    return re.compile(r"\w+".join(map(re.escape, re.split(r"\\\([^()]*(?:\([^()]*\)[^()]*)*\)", literal))))


def load_catalogs(problems):
    catalogs = {}
    for path in sorted((ROOT / "Resources/i18n").glob("*.json")):
        def unique(pairs, name=path.name):
            seen = set()
            for key, _ in pairs:
                if key in seen:
                    problems.append(f"Resources/i18n/{name}: 重复的 key {key}")
                seen.add(key)
            return dict(pairs)

        catalogs[path.stem] = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique)
    return catalogs


def main():
    problems = []
    source_dir = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT / "Sources"
    catalog = load_catalogs(problems)["zh-CN"]
    namespaces = {key.split(".")[0] for key in catalog}
    used, files = set(), sorted(source_dir.rglob("*.swift"))

    for path in files:
        source = path.read_text(encoding="utf-8")
        lines = source.split("\n")
        name = path.relative_to(ROOT) if path.is_relative_to(ROOT) else path
        code, strings = scan(source)

        def report(position, message):
            problems.append(f"{name}:{source.count(chr(10), 0, position) + 1}: {message}")

        flagged = set()
        for start, end in strings:
            for hit in HAN.finditer(source, start, end):
                line = source.count("\n", 0, hit.start())
                if line not in flagged and not ALLOW.search(lines[line]):
                    flagged.add(line)
                    report(hit.start(), f"硬编码的中文：{lines[line].strip()}")

        # 任何长得像词条 key 的字符串都算用到，例如三目运算里的那种。
        for literal in re.finditer(r'"((?:[\w.]|\\\([^()"]*(?:\([^()"]*\)[^()"]*)*\))+)"', code):
            text = literal.group(1)
            if text.split(".")[0] in namespaces and "." in text:
                used.update(key for key in catalog if key_pattern(text).fullmatch(key))

        for call in CALL.finditer(code):
            body = call_body(code, call.end())
            first = re.match(r'\s*(?:[^",]*\?\s*)?"((?:[^"\\]|\\\([^()]*(?:\([^()]*\)[^()]*)*\)|\\.)*)"(?:\s*:\s*"([^"]*)")?', body)
            if not first:
                continue
            passed = set(re.findall(r'"(\w+)":', body))
            for literal in filter(None, first.groups()):
                keys = [key for key in catalog if key_pattern(literal).fullmatch(key)]
                if not keys:
                    report(call.start(), f"词条不存在：{literal}")
                for key in keys:
                    missing = set(PLACEHOLDER.findall(catalog[key])) - passed
                    # 拼出来的 key 会顺带匹配到用不上的词条，只查完全没传参数的情况。
                    if missing and not ("\\(" in literal and passed):
                        report(call.start(), f"{key} 缺参数：{', '.join(sorted(missing))}")

    for key in catalog:
        base = next((key[: -len(suffix)] for suffix in DERIVED if key.endswith(suffix)), key)
        if source_dir == ROOT / "Sources" and key not in used and base not in used and key != "language.name":
            problems.append(f"Resources/i18n/zh-CN.json: 没有代码在用 {key}")

    for problem in problems:
        print(problem)
    print(f"i18n lint: {len(files)} 个文件，{len(catalog)} 条词条，{len(problems)} 处违规")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
