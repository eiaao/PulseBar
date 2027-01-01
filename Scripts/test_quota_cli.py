"""Run the actual Mac helper with synthetic data only. Optional --tokens uses local tiktoken."""
from concurrent.futures import ThreadPoolExecutor
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import shlex
import struct
import subprocess
import sys
import tempfile
import termios
import time

root = Path(__file__).resolve().parents[1]
fixtures = root / "Tests/Fixtures/quota-cli"
cli = Path(sys.argv[1]).absolute()


def sample(name):
    # Move the fixture's clock to wall time without a production clock override.
    delta = int(time.time()) - 1_800_000_000

    def shift(obj):
        return {k: v + delta if k in ("readAt", "writtenAt", "resetsAt", "expiresAt") else v for k, v in obj.items()}

    return json.loads((fixtures / f"{name}.status.json").read_text(), object_hook=shift)


def exercise(home):
    support = home / "Support"
    support.mkdir()
    snapshot = support / "status.json"
    env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), CODEX_HOME=str(home / "codex"),
               PULSEBAR_SUPPORT_DIR=str(support), TMPDIR=str(home), TERM="xterm-256color", PATH="/usr/bin:/bin")

    def run(args, code=0, terminal=False, width=80):
        if terminal:
            reader, writer = pty.openpty()
            fcntl.ioctl(writer, termios.TIOCSWINSZ, struct.pack("HHHH", 24, width, 0, 0))
            # Drain concurrently: a multi-subscription report can fill the PTY.
            with os.fdopen(reader, "rb") as stream, ThreadPoolExecutor(1) as worker:
                read = worker.submit(stream.read)
                try:
                    result = subprocess.run([cli, *args.split()], stdout=writer, stderr=subprocess.PIPE, env=env, timeout=5)
                finally:
                    os.close(writer)
                output = read.result().decode().replace("\r\n", "\n")
        else:
            result = subprocess.run([cli, *args.split()], capture_output=True, env=env, timeout=5)
            output = result.stdout.decode()
        assert result.returncode == code, (args, result.returncode, result.stderr)
        if code >= 2:
            assert not output and result.stderr.startswith(b"pulsebar: ") and result.stderr.count(b"\n") == 1
        else:
            assert not result.stderr and output.endswith("\n"), args
        assert "private" not in output and b"private" not in result.stderr
        if not terminal or "--" in args or "NO_COLOR" in env:
            assert not any(c in output for c in ("\x1b", "█", "░"))
        return output

    for args in ("--help", "quota --help"):
        help_text = run(args)
        assert "Agents: prefer --text to reduce token" in help_text and "--json for field" in help_text
        assert "pulsebar quota claude --text" in help_text
        assert "machine=local" in help_text and "machine=windows-" in help_text
        assert "age=38s" in help_text and "reset=4h32m" in help_text
    assert all(term in help_text for term in ("codex-1", "partial", "stale", "unknown", "error"))
    assert run("--version").startswith("pulsebar ")
    for args in ("", "quota --text --json", "quota --refresh", "quota --json --json",
                 "quota claude codex", "quota --help --text", "--version private", "quota --private"):
        run(args, 2)
    run("quota", 3)
    for raw in ("", "{", '{"version":2,"writtenAt":0,"sources":[]}', '{"version":1,"sources":[]}'):
        snapshot.write_text(raw)
        run("quota --json", 4)
    snapshot.unlink()
    other = home / "private"
    other.write_text(json.dumps(sample("current")))
    snapshot.symlink_to(other)
    run("quota", 3)
    snapshot.unlink()
    os.mkfifo(snapshot)
    run("quota", 3)
    snapshot.unlink()

    data = sample("current")
    snapshot.write_text(json.dumps(data))
    before = (snapshot.stat().st_mtime_ns, snapshot.read_bytes())
    human = run("quota")
    assert "snapshot " in human and "Codex #2  127.5 credits" in human
    assert "week  70% left" in run("quota codex")
    narrow = run("quota", terminal=True, width=32)
    assert "\x1b[" in narrow
    clean = re.sub(r"\x1b\[\d+m", "", narrow)
    assert max(map(len, clean.splitlines())) <= 32 and "Codex #2  127.5 credits\n  read" in clean
    env["NO_COLOR"] = "1"
    plain = run("quota", terminal=True, width=32)
    assert "Codex #2  127.5 credits\n  read" in plain and max(map(len, plain.splitlines())) <= 32
    del env["NO_COLOR"]
    assert run("quota claude --text", terminal=True).startswith("claude-1 left 5h=91% reset=")
    assert len(run("quota --text").splitlines()) == 4
    assert json.loads(run("quota --json", terminal=True))["status"] == "ok"
    assert [s["id"] for s in json.loads(run("quota codex --json"))["subscriptions"]] == ["codex-1", "codex-2"]
    for provider in ("kimi", "123", "newservice"):
        run("quota " + provider, 5)
    for provider in ("CODEX", "new-service"):
        run("quota " + provider, 2)
    assert before == (snapshot.stat().st_mtime_ns, snapshot.read_bytes())
    assert not any((home / name).exists() for name in ("codex", ".claude", ".zshrc"))
    assert list(support.iterdir()) == [snapshot]
    # Existing jq example keeps reading the original v1 fields.
    script = root / "docs/examples/claude-statusline.sh"
    line = subprocess.check_output(["/bin/sh", script, snapshot], env=env)
    assert b"86%" in line and b"55%" in line
    for key, value in (("remaining", -1), ("remaining", 101), ("remaining", False), ("resetsAt", 2**63 - 1)):
        invalid = sample("current")
        invalid["sources"][0]["windows"][0][key] = value
        snapshot.write_text(json.dumps(invalid))
        run("quota --json", 4)
    invalid = sample("current")
    invalid["sources"][1]["readAt"] = -1  # Invalid even when filtering out Claude.
    snapshot.write_text(json.dumps(invalid))
    run("quota codex", 4)
    run("quota newservice", 4)
    run("quota CODEX", 2)
    snapshot.write_text(json.dumps(sample("mixed")))
    for mode in ("", "--text", "--json"):
        output = run("quota " + mode, 1)
        assert "stale" in output and "unknown" in output and "network" in output and "55" in output
        assert not re.search(r"(?<!\d)(0|100)%", output)
        assert "12.5" not in output and "33 credits" not in output
    assert json.loads(run("quota stepfun --json", 1))["subscriptions"][0]["balances"][0]["value"] is None
    snapshot.write_text(json.dumps(sample("edges")))
    assert run("quota other --text", 1).startswith("other-1 stale day=stale")
    assert run("quota --text deepseek").startswith("deepseek-1 total=86.21 CNY total=0.125 USD")
    assert "topped_up=3.25 USD" in run("quota ollama --text", 1)
    data = sample("clarity")
    data["sources"].append(dict(id="private", name="private", provider="codex", partial=False,
                                readAt=data["writtenAt"], windows=[],
                                balances=[dict(kind="total", unit="credits", value=12345.2229399995)]))
    snapshot.write_text(json.dumps(data))
    narrow = re.sub(r"\x1b\[\d+m", "", run("quota", 1, terminal=True, width=32))
    assert max(map(len, narrow.splitlines())) <= 32
    assert all(label in narrow for label in ("12,345.22 credits", "Pool2 day", "Pool1 week", "Claude pool week",
                                              "Gemini 5h", "Reset credits unavailable", "Snapshot reason unknown",
                                              "Remote snapshot omits amounts", "Amounts outside export scope"))
    lines = run("quota --text", 1, terminal=True, width=32).splitlines()
    assert len(lines) == len(data["sources"]) and "credits=12345.22 " in lines[-1]
    snapshot.write_text(json.dumps(sample("machines")))
    for args in ("quota", "quota --text"):
        narrow = run(args, 1, terminal=True, width=32)
        assert "windows-fea1e8" in narrow and "mac-7c2e1f" in narrow
    snapshot.write_text(json.dumps(sample("aliases")))
    assert "on mf (this machine)" in run("quota", 1)
    fields = shlex.split(run("quota claude --text", 1).splitlines()[0])
    assert 'machine_alias=书房 "PC"' in fields and "machine=windows-fea1e8" in fields
    snapshot.write_text(json.dumps(sample("legacy")))
    assert "primary=unknown" in run("quota --text", 1)
    assert "unknown" in run("quota stepfun --text", 1)
    old = sample("current")
    del old["resultScoped"]  # A pre-fix export may have partial=false even after a failed refresh.
    snapshot.write_text(json.dumps(old))
    for mode in ("", "--text", "--json"):
        output = run("quota " + mode, 1)
        assert "unknown" in output and "86%" not in output and "127.5" not in output
    snapshot.unlink()
    run("quota --text", 3)
    print("CLI subprocess, redirected output, TTY, help, errors, v1 script and revocation passed")


def tokens():
    import tiktoken

    encoding = tiktoken.get_encoding("o200k_base")
    report = json.loads((fixtures / "current.json").read_text())
    text = (fixtures / "current.txt").read_text().splitlines(keepends=True)
    for n in [1, len(text)]:
        compact = json.dumps(dict(report, subscriptions=report["subscriptions"][:n]), separators=(",", ":"), sort_keys=True) + "\n"
        a, b = [len(encoding.encode(s)) for s in ("".join(text[:n]), compact)]
        print(f"tiktoken {tiktoken.__version__} {encoding.name}, n={n}: text={a}, JSON={b}, reduction={1-a/b:.1%}")


with tempfile.TemporaryDirectory() as directory:
    exercise(Path(directory))
if "--tokens" in sys.argv[2:]:
    tokens()
