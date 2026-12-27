#!/usr/bin/env python3
"""i18n_lint.py 的自测：在临时目录里搭一个小项目，确认该拦的都拦得住。"""
import json
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

LINT = Path(__file__).resolve().parent / "i18n_lint.py"
TABLE = {
    "language.name": "名", "a.plain": "字", "a.count": "{count} 个", "a.outer": "{what}：{count}",
    "b.week.avg": "{count} 周 {x}", "b.month.avg": "{count} 月",
}
FOREIGN = {key: re.sub(r"[\u4e00-\u9fff：]", "x", text) for key, text in TABLE.items()}
USES_ALL = '''
let u1 = t("a.plain"); let u2 = t("a.count", ["count": 1]); let u3 = t("a.outer", ["what": "x", "count": 1])
let u4 = t("b.\\(unit).avg", ["count": 1, "x": 2])
'''


class LintTest(unittest.TestCase):
    def lint(self, code="", tables=None, languages=("zh-CN", "en-US"), windows=""):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "Resources/i18n").mkdir(parents=True)
            (root / "Sources/PulseBar/I18n").mkdir(parents=True)
            (root / "Sources/PulseBar/I18n/Catalog.swift").write_text(f"static let languages = {json.dumps(languages)}\n")
            (root / "Sources/PulseBar/Uses.swift").write_text(USES_ALL + code, encoding="utf-8")
            (root / "windows/App").mkdir(parents=True)
            (root / "windows/App/Uses.cs").write_text(windows, encoding="utf-8")
            for language, table in ({"zh-CN": TABLE, "en-US": FOREIGN} if tables is None else tables).items():
                text = table if isinstance(table, str) else json.dumps(table, ensure_ascii=False)
                (root / f"Resources/i18n/{language}.json").write_text(text, encoding="utf-8")
            result = subprocess.run([sys.executable, str(LINT), str(root)], capture_output=True, text=True)
            self.assertEqual(result.stderr, "")
            return result.returncode, result.stdout

    def assertClean(self, *args, **kwargs):
        code, output = self.lint(*args, **kwargs)
        self.assertEqual(code, 0, output)

    def assertReports(self, expected, *args, **kwargs):
        code, output = self.lint(*args, **kwargs)
        self.assertEqual(code, 1, output)
        self.assertIn(expected, output)

    def test_clean_project(self):
        self.assertClean()

    def test_chinese_in_strings(self):
        self.assertClean('// 注释\n/* "块注释" */\n')
        self.assertReports("硬编码的中文", 'let x = "中文"\n')
        self.assertReports("硬编码的中文", 'let x = "a \\(c ? "嵌套" : "b")"\n')

    def test_unicode_escapes(self):
        self.assertReports("Uses.swift:4: 硬编码的中文", r'let x = "\u{4e2d}\u{6587}"' + "\n")
        self.assertReports("硬编码的中文", r'let x = "a \(c ? "\u{4E2D}" : "b")"' + "\n")
        self.assertReports("硬编码的中文", r'let x = #"\#u{4e2d}"#' + "\n")
        self.assertReports("硬编码的中文", r'let x = "\u{20000}"' + "\n")
        self.assertClean(r'let x = "\u{4e2d}" // i18n:allow' + "\n")
        self.assertClean(r'let x = "\u{e9} \u{2014}"; let y = #"\u{4e2d}"#; let z = "\\u{4e2d}" // \u{4e2d}' + "\n") # 后两个不是转义

    def test_values_must_be_strings(self):
        for value, shown in ((None, "null"), (3, "3"), ({"x": "y"}, '{"x": "y"}'), (["x"], '["x"]')):
            for language in ("zh-CN", "en-US"):
                tables = {"zh-CN": TABLE, "en-US": FOREIGN} | {language: (TABLE if language == "zh-CN" else FOREIGN) | {"a.plain": value}}
                self.assertReports(f"{language}.json: a.plain 的值要是字符串，现在是 {shown}", tables=tables)
        self.assertReports("en-US.json: a.plain 是空的", tables={"zh-CN": TABLE, "en-US": FOREIGN | {"a.plain": " "}})
        self.assertReports("en-US.json: 最外层", tables={"zh-CN": TABLE, "en-US": "[]"})

    def test_allow_only_counts_in_comments(self):
        self.assertClean('let x = "中文" // i18n:allow\n')
        self.assertReports("硬编码的中文", 'let x = "中文 // i18n:allow"\n')
        self.assertReports("硬编码的中文", 'let x = "中文"; let y = "// i18n:allow"\n')

    def test_nested_parameters_do_not_leak(self):
        nested = 't("a.outer", ["what": LocalizedMessage("a.count", ["count": 1])%s])\n'
        self.assertClean("let x = " + nested % ', "count": 2')
        self.assertReports("a.outer 缺参数：count", "let x = " + nested % "")
        self.assertReports("a.count 缺参数：count", 'let x = t("a.outer", ["count": 1, "what": t("a.count")])\n')

    def test_ternary_value_is_not_a_parameter(self):
        self.assertReports("a.outer 缺参数：count", 'let x = t("a.outer", ["what": ok ? "count": "b"])\n')

    def test_brackets_inside_strings(self):
        self.assertClean('let x = t("a.outer", ["what": "((]", "count": 1])\n')

    def test_dynamic_key_needs_common_parameters(self):
        self.assertClean('let x = t("b.\\(unit).avg", ["count": 1])\n')
        self.assertReports("缺参数：count", 'let x = t("b.\\(unit).avg", ["x": 1])\n')
        self.assertReports("缺参数：count", 'let x = t("b.\\(unit).avg")\n')

    def test_unknown_and_unused_keys(self):
        self.assertReports("词条不存在：a.nope", 'let x = t("a.nope")\n')
        extra = TABLE | {"a.unused": "x"}
        tables = {"zh-CN": extra, "en-US": FOREIGN | {"a.unused": "x"}}
        self.assertReports("没有代码在用 a.unused", tables=tables)
        self.assertClean(tables=tables, windows='Text(t("a.unused"));')
        self.assertClean(tables=tables, windows='Text(t("a." + name));')
        self.assertReports("没有代码在用 a.unused", tables=tables, windows='Text(t("a.unusedToo"));')

    def test_every_declared_language_is_required(self):
        self.assertReports("en-US.json: 缺少这个正式语种", tables={"zh-CN": TABLE})
        self.assertReports("zh-CN.json: 缺少这个正式语种", tables={"en-US": FOREIGN})
        self.assertReports("en-US.json: 不是合法的 JSON", tables={"zh-CN": TABLE, "en-US": "{"})
        self.assertReports("ja-JP.json: 没有在 Catalog.languages", tables={"zh-CN": TABLE, "en-US": FOREIGN, "ja-JP": FOREIGN})

    def test_languages_are_aligned(self):
        fewer = {key: text for key, text in FOREIGN.items() if key != "a.plain"}
        self.assertReports("缺少词条 a.plain", tables={"zh-CN": TABLE, "en-US": fewer})
        self.assertReports("占位符", tables={"zh-CN": TABLE, "en-US": FOREIGN | {"a.count": "{count} {count}"}})
        self.assertReports("重复的 key a.plain", tables={"zh-CN": TABLE, "en-US": json.dumps(FOREIGN)[:-1] + ', "a.plain": "x"}'})

    def test_wrong_script(self):
        def tables(language, text):
            return {"zh-CN": TABLE, language: FOREIGN | {"a.plain": text}}

        for language, good, bad in (
            ("zh-TW", "額度與設定", "额度"), ("ja-JP", "利用枠の設定", "设置"), ("ko-KR", "한도 설정", "한도 設定"),
            ("de-DE", "Größe", "Größe（neu）"), ("ru-RU", "Лимиты", "Лимиты 限"),
        ):
            self.assertClean(tables=tables(language, good), languages=("zh-CN", language))
            self.assertReports(f"{language}.json: a.plain 里有不属于这种语言的字", tables=tables(language, bad), languages=("zh-CN", language))

    def test_all_shipped_languages_are_checked(self):
        root = LINT.parent.parent
        shipped = sorted(path.stem for path in (root / "Resources/i18n").glob("*.json"))
        self.assertEqual(shipped, sorted(
            ["zh-CN", "zh-TW", "en-US", "ja-JP", "ko-KR", "es-ES", "fr-FR", "de-DE", "pt-BR", "ru-RU", "it-IT"]))
        for missing in shipped:
            tables = {language: TABLE if language == "zh-CN" else FOREIGN for language in shipped if language != missing}
            self.assertReports(f"{missing}.json: 缺少这个正式语种", tables=tables, languages=shipped)


if __name__ == "__main__":
    unittest.main()
