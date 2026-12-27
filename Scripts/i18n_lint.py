#!/usr/bin/env python3
"""检查 Sources/ 里的界面文字和词条。规范见 docs/i18n.md。

1. 字符串里不许有中文（注释除外）；确实需要的，在同一行加注释 `// i18n:allow`。
2. 代码里用到的词条 key 必须存在，模板要的 {placeholder} 必须都传了。
3. 每条词条都要有代码在用；只有 Windows 版在用的也算。
4. Catalog.languages 声明的语种都要有 JSON，key 和占位符与 zh-CN 一致，没有重复的 key。
5. 筛查译文的字符集：繁中和日文里没有明显的简体字，其他外语里没有中文。

用法：python3 Scripts/i18n_lint.py [项目目录]；有问题时退出码为 1。自测：python3 Scripts/i18n_lint_test.py
"""
import json
import re
import sys
from collections import Counter
from pathlib import Path

SOURCE = "zh-CN"
# 用汉字的外语按老编码的字符集筛查，明显的简体字编不进去；两边都有的字和用词查不出来。
HAN_ENCODINGS = {"zh-TW": "cp950", "ja-JP": "cp932"}
HAN = re.compile(r"[\u3400-\u9fff\uf900-\ufaff\u3000-\u303f\uff00-\uffef\U00020000-\U0003ffff]")
ALLOW = re.compile(r"//\s*i18n:allow\b")
PLACEHOLDER = re.compile(r"\{(\w+)\}")
CALL = re.compile(r"\b(?:t|LocalizedMessage)\(")
# 由代码拼出来的后缀：LocalizedMessage.text 用 .one，LocalizedMessage.short 用 .short。
DERIVED = (".one", ".short")


def scan(source):
    """把源码切成注释和字符串。

    返回 (去掉注释的源码, [字符串的 (起点, 终点)], [单行注释的 (起点, 终点)], [\\u{...} 转义的 (起点, 字符)])，长度和换行都不变。

    插值 \\(...) 里的代码会继续往里扫，嵌套的字符串单独算一段。
    """
    code, strings, comments, escapes = list(source), [], [], []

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
                comments.append((i, end))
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
                    if escape := re.compile(r"u\{([0-9A-Fa-f]{1,8})\}").match(source, i):
                        value = int(escape.group(1), 16)
                        if value <= 0x10FFFF:
                            escapes.append((i, chr(value)))
                    i += 1
            else:
                i += 1
        raise ValueError("unterminated string")

    walk(0, False)
    return "".join(code), strings, comments, escapes


def call_arguments(code, masked, start):
    """从左括号之后取到配对的右括号，返回 (参数源码, 这次调用自己的字典里的参数名)。

    masked 里字符串的内容已抹掉，括号才数得准；嵌套调用的字典在更深的层级，不算进来。
    """
    stack, names, i = [], set(), start
    while i < len(masked):
        char = masked[i]
        if char in "([{":
            stack.append(char)
        elif char in ")]}":
            if not stack:
                break
            stack.pop()
        elif char == '"' and stack == ["["] and masked[start:i].rstrip()[-1:] in ("[", ","):
            if name := re.compile(r'"(\w+)"\s*:').match(code, i):
                names.add(name.group(1))
        i += 1
    return code[start:i], names


def key_pattern(literal):
    """`history.\\(unit).average` 这种拼出来的 key，插值部分可以是任意一段。"""
    return re.compile(r"\w+".join(map(re.escape, re.split(r"\\\([^()]*(?:\([^()]*\)[^()]*)*\)", literal))))


def foreign_characters(language, text):
    """译文里不该出现的汉字和全角标点。"""
    if language == SOURCE:
        return ""
    encoding = HAN_ENCODINGS.get(language)
    return "".join(char for char in HAN.findall(text) if not (encoding and char.encode(encoding, "ignore")))


def load_catalogs(root, problems):
    """读入 Catalog.swift 里声明的全部正式语种，并和源语言对齐。"""
    folder = root / "Resources/i18n"
    declaration = re.search(r"static let languages = \[(.*?)\]", (root / "Sources/PulseBar/I18n/Catalog.swift").read_text(encoding="utf-8"), re.S)
    languages = re.findall(r'"([^"]+)"', declaration.group(1))
    catalogs, broken = {}, {}
    for language in languages:
        name = f"Resources/i18n/{language}.json"

        def unique(pairs, name=name):
            for key, count in Counter(key for key, _ in pairs).items():
                if count > 1:
                    problems.append(f"{name}: 重复的 key {key}")
            return dict(pairs)

        try:
            table = json.loads((folder / f"{language}.json").read_text(encoding="utf-8"), object_pairs_hook=unique)
        except FileNotFoundError:
            problems.append(f"{name}: 缺少这个正式语种的词条文件")
        except ValueError as error:
            problems.append(f"{name}: 不是合法的 JSON：{error}")
        else:
            if not isinstance(table, dict):
                problems.append(f"{name}: 最外层要是 key → 文字的对象")
                continue
            for key, text in table.items():
                if not key.strip():
                    problems.append(f"{name}: 有空的 key")
                if not isinstance(text, str):
                    problems.append(f"{name}: {key} 的值要是字符串，现在是 {json.dumps(text, ensure_ascii=False)}")
            # 坏的词条已经报过，后面只比较正常的。
            catalogs[language] = {key: text for key, text in table.items() if isinstance(text, str)}
            broken[language] = table.keys() - catalogs[language].keys()
    for path in sorted(folder.glob("*.json")):
        if path.stem not in languages:
            problems.append(f"Resources/i18n/{path.name}: 没有在 Catalog.languages 里声明")

    source = catalogs.get(SOURCE, {})
    for language, table in catalogs.items():
        name = f"Resources/i18n/{language}.json"
        problems += [f"{name}: 缺少词条 {key}" for key in source if key not in table and key not in broken[language]]
        problems += [f"{name}: 多出词条 {key}" for key in table if key not in source and key not in broken.get(SOURCE, ())]
        for key, text in table.items():
            if not text.strip():
                problems.append(f"{name}: {key} 是空的")
            if foreign := foreign_characters(language, text):
                problems.append(f"{name}: {key} 里有不属于这种语言的字：{foreign}")
            if key in source and Counter(PLACEHOLDER.findall(text)) != Counter(PLACEHOLDER.findall(source[key])):
                problems.append(f"{name}: {key} 的占位符和 {SOURCE} 不一致")
    return source


def main():
    problems = []
    root = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    catalog = load_catalogs(root, problems)
    namespaces = {key.split(".")[0] for key in catalog}
    used, files = set(), sorted((root / "Sources").rglob("*.swift"))

    for path in files:
        source = path.read_text(encoding="utf-8")
        lines = source.split("\n")
        name = path.relative_to(root)
        code, strings, comments, escapes = scan(source)
        masked = list(code)
        for start, end in strings:
            masked[start:end] = ["\n" if char == "\n" else "_" for char in masked[start:end]]
        masked = "".join(masked)
        allowed = {source.count("\n", 0, start) for start, end in comments if ALLOW.match(source, start, end)}

        def report(position, message):
            problems.append(f"{name}:{source.count(chr(10), 0, position) + 1}: {message}")

        flagged = set()
        hits = [hit.start() for start, end in strings for hit in HAN.finditer(source, start, end)]
        hits += [position for position, char in escapes if HAN.match(char)]
        for position in sorted(hits):
            line = source.count("\n", 0, position)
            if line not in flagged and line not in allowed:
                flagged.add(line)
                report(position, f"硬编码的中文：{lines[line].strip()}")

        # 任何长得像词条 key 的字符串都算用到，例如三目运算里的那种。
        for literal in re.finditer(r'"((?:[\w.]|\\\([^()"]*(?:\([^()"]*\)[^()"]*)*\))+)"', code):
            text = literal.group(1)
            if text.split(".")[0] in namespaces and "." in text:
                used.update(key for key in catalog if key_pattern(text).fullmatch(key))

        for call in CALL.finditer(code):
            body, passed = call_arguments(code, masked, call.end())
            first = re.match(r'\s*(?:[^",]*\?\s*)?"((?:[^"\\]|\\\([^()]*(?:\([^()]*\)[^()]*)*\)|\\.)*)"(?:\s*:\s*"([^"]*)")?', body)
            if not first:
                continue
            for literal in filter(None, first.groups()):
                keys = [key for key in catalog if key_pattern(literal).fullmatch(key)]
                if not keys:
                    report(call.start(), f"词条不存在：{literal}")
                    continue
                # 拼出来的 key 对应多条词条，每条都要的参数一定得传。
                missing = set.intersection(*(set(PLACEHOLDER.findall(catalog[key])) for key in keys)) - passed
                if missing:
                    report(call.start(), f"{literal} 缺参数：{', '.join(sorted(missing))}")

    # Windows 版读同一份词条，它还在用的不能当成没人用。拼 key 时的前缀（"settings.pane." + 页名）算用到了这一组。
    for path in sorted((root / "windows").rglob("*.cs")):
        for text in set(re.findall(r'"(\w+\.[\w.]*)"', path.read_text(encoding="utf-8-sig"))):
            used.update(key for key in catalog if key == text or (text.endswith(".") and key.startswith(text)))

    for key in catalog:
        base = next((key[: -len(suffix)] for suffix in DERIVED if key.endswith(suffix)), key)
        if key not in used and base not in used and key != "language.name":
            problems.append(f"Resources/i18n/zh-CN.json: 没有代码在用 {key}")

    for problem in problems:
        print(problem)
    print(f"i18n lint: {len(files)} 个文件，{len(catalog)} 条词条，{len(problems)} 处违规")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
