#!/usr/bin/env bash
# All materializer and extracted activation invocations target synthetic homes only.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/agy-settings-config-test.XXXXXX")
TMP=$(cd "$TMP" && pwd -P)
trap 'rm -rf "$TMP"' EXIT

python3 - "$ROOT" "$TMP" <<'PY'
from pathlib import Path
import json
import os
import re
import signal
import stat
import subprocess
import sys
import time

repo, root = map(Path, sys.argv[1:])
helper = repo / "agents/materialize-agy-settings.py"
assert helper.is_file() and not helper.is_symlink()
compile(helper.read_text(encoding="utf-8"), str(helper), "exec")


def snapshot(path):
    info = path.lstat()
    content = path.read_bytes() if stat.S_ISREG(info.st_mode) else None
    if path.is_symlink():
        content = os.readlink(path)
    return (info.st_dev, info.st_ino, info.st_mode, info.st_nlink,
            info.st_uid, info.st_gid, info.st_size, info.st_mtime_ns,
            info.st_ctime_ns, content)


def no_temps(directory):
    assert not list(directory.glob(".agy-settings-config.*")), directory


def fixture(name, create=True):
    directory = root / name / ".gemini/antigravity-cli"
    if create:
        directory.mkdir(parents=True)
    return directory


def run(directory, ok=True, env=None):
    result = subprocess.run([sys.executable, str(helper), str(directory)],
                            env=env, capture_output=True, timeout=5)
    assert (result.returncode == 0) == ok, (directory, result.returncode, result.stderr)
    if not ok:
        assert result.stderr.startswith(b"agy-settings-config:"), result.stderr
        assert b"private-example" not in result.stderr
    return result


def assert_mode(path, mode):
    assert stat.S_IMODE(path.stat().st_mode) == mode, path


def assert_settings(directory):
    target = directory / "settings.json"
    info = target.lstat()
    assert stat.S_ISREG(info.st_mode) and info.st_nlink == 1
    assert info.st_uid == os.geteuid()
    assert_mode(target, 0o600)
    assert os.access(target, os.W_OK)
    assert json.loads(target.read_bytes().decode("utf-8-sig"))["showFeedbackSurvey"] is False
    no_temps(directory)


# Fresh directories and existing directories, including permissive umask.
old_umask = os.umask(0)
try:
    fresh = fixture("fresh", False)
    run(fresh)
finally:
    os.umask(old_umask)
assert_mode(fresh.parent, 0o700)
assert_mode(fresh, 0o700)
assert_settings(fresh)
assert fresh.joinpath("settings.json").read_bytes() == b'{\n  "showFeedbackSurvey": false\n}\n'
existing = fixture("existing")
os.chmod(existing, 0o750)
os.chmod(existing.parent, 0o755)
run(existing)
assert_settings(existing)
assert_mode(existing, 0o750)
assert_mode(existing.parent, 0o755)

# Strict boolean convergence with semantic preservation of every unrelated value.
unrelated = {"nested": {"array": [True, False, None, 0, 1.25, {"text": "雪"}]},
             "string": "private-example", "null": None, "number": 12345678901234567890,
             "enabled": True, "disabled": False}
for label, value in [("missing", None), ("true", True), ("null", None),
                     ("zero", 0), ("string-false", "false")]:
    directory = fixture(label)
    original = dict(unrelated)
    if label != "missing":
        original["showFeedbackSurvey"] = value
    target = directory / "settings.json"
    target.write_text(json.dumps(original), encoding="utf-8")
    target.chmod(0o600)
    run(directory)
    assert_settings(directory)
    actual = json.loads(target.read_bytes())
    assert actual.pop("showFeedbackSurvey") is False
    assert actual == unrelated
    before = snapshot(target)
    run(directory)
    assert snapshot(target) == before, "second activation rewrote converged file"

# No-op stability and permission-only correction preserve even BOM/formatting bytes.
for mode in (0o600, 0o644, 0o400):
    directory = fixture(f"mode-{mode:o}")
    target = directory / "settings.json"
    data = b'\xef\xbb\xbf{ "showFeedbackSurvey" : false, "nested": [null, 42] }\n\n'
    target.write_bytes(data)
    target.chmod(mode)
    before = snapshot(target)
    run(directory)
    assert_settings(directory)
    assert target.read_bytes() == data
    if mode == 0o600:
        assert snapshot(target) == before, "already-false 0600 was mutated"
    after = snapshot(target)
    run(directory)
    assert snapshot(target) == after

# A BOM also works when the preference needs changing.
bom = fixture("bom-change")
bom.joinpath("settings.json").write_bytes(b'\xef\xbb\xbf{"other": 2, "showFeedbackSurvey": true}')
run(bom)
assert_settings(bom)
assert json.loads(bom.joinpath("settings.json").read_bytes())["other"] == 2

invalid_inputs = [
    b'', b'{', b'{/*private-example*/}', b'[]', b'null', b'true', b'0', b'"text"',
    b'{"a": 1, "a": 2}', b'{"nested": {"a": 1, "a": 2}}',
    b'{"nested": [{"a": 1, "a": 2}]}', b'{"text": "\xff"}',
    b'{"showFeedbackSurvey": false, "x": NaN}', b'{"x": Infinity}', b'{"x": -Infinity}',
    b'{"showFeedbackSurvey": false, "nested": [1e400]}', b'{"x": -1e400}',
    b'{"showFeedbackSurvey": true}' + b' ' * 1_048_576,
    b'{"x":' + b'[' * 2000 + b'0' + b']' * 1999 + b'}',
]
for index, data in enumerate(invalid_inputs):
    directory = fixture(f"invalid-{index}")
    target = directory / "settings.json"
    target.write_bytes(data)
    target.chmod(0o644)
    before = snapshot(target)
    run(directory, ok=False)
    assert snapshot(target) == before, f"invalid input {index} mutated"
    no_temps(directory)

# Exact read limit is accepted; output expansion must not publish an unreadable next-run file.
boundary = fixture("exact-limit")
target = boundary / "settings.json"
data = b'{"showFeedbackSurvey":false}'
target.write_bytes(data + b' ' * (1_048_576 - len(data)))
target.chmod(0o600)
before = snapshot(target)
run(boundary)
assert snapshot(target) == before
expansion = fixture("output-limit")
target = expansion / "settings.json"
target.write_bytes(b'{"items":[' + b'0,' * 200_000 + b'0]}')
target.chmod(0o600)
before = snapshot(target)
run(expansion, ok=False)
assert snapshot(target) == before
no_temps(expansion)

# Unreadable targets fail without mutation when tested as an unprivileged user.
unreadable = fixture("unreadable")
target = unreadable / "settings.json"
target.write_bytes(b'{"showFeedbackSurvey": true}')
target.chmod(0)
try:
    before = target.lstat()
    if os.geteuid() != 0:
        run(unreadable, ok=False)
        after = target.lstat()
        assert (before.st_ino, before.st_mode, before.st_mtime_ns) == (after.st_ino, after.st_mode, after.st_mtime_ns)
        no_temps(unreadable)
finally:
    target.chmod(0o600)
assert target.read_bytes() == b'{"showFeedbackSurvey": true}'

# Unsafe target objects and outside sentinels, all inside this fixture tree.
for kind in ("symlink", "dangling", "directory", "fifo", "hardlink"):
    directory = fixture(f"unsafe-{kind}")
    target = directory / "settings.json"
    sentinel = directory.parent / "outside.json"
    sentinel.write_bytes(b'{"private-example": "preserve"}')
    sentinel.chmod(0o640)
    if kind == "symlink":
        target.symlink_to(sentinel)
    elif kind == "dangling":
        target.symlink_to(directory.parent / "absent.json")
    elif kind == "directory":
        target.mkdir()
        target.joinpath("sentinel").write_bytes(b"preserve")
    elif kind == "fifo":
        os.mkfifo(target)
    else:
        os.link(sentinel, target)
    before, outside = snapshot(target), snapshot(sentinel)
    run(directory, ok=False)
    assert snapshot(target) == before
    assert snapshot(sentinel) == outside
    if kind == "directory":
        assert target.joinpath("sentinel").read_bytes() == b"preserve"
    no_temps(directory)

for component in (".gemini", "antigravity-cli"):
    home = root / f"unsafe-parent-{component}"
    home.mkdir()
    outside = home / "outside"
    outside.mkdir()
    outside.joinpath("sentinel").write_bytes(b"preserve")
    if component == ".gemini":
        home.joinpath(".gemini").symlink_to(outside, target_is_directory=True)
    else:
        home.joinpath(".gemini").mkdir()
        home.joinpath(".gemini/antigravity-cli").symlink_to(outside, target_is_directory=True)
    run(home / ".gemini/antigravity-cli", ok=False)
    assert sorted(p.name for p in outside.iterdir()) == ["sentinel"]
    assert outside.joinpath("sentinel").read_bytes() == b"preserve"

for path in ("", "/", ".", "relative/path", str(root) + "//cli", str(root) + "/./cli",
             str(root) + "/../cli", str(root) + "/cli/"):
    run(path, ok=False)

# Deterministic paused-child races. Bounded waits; cleanup touches only this child.
def race(label, hook, existing, mutation):
    directory = fixture(f"race-{label}")
    target = directory / "settings.json"
    if existing:
        target.write_bytes(b'{"showFeedbackSurvey": true, "original": 1}')
        target.chmod(0o600)
    env = dict(os.environ, AGY_SETTINGS_CONFIG_TEST_HOOK=hook)
    child = subprocess.Popen([sys.executable, str(helper), str(directory)], env=env,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        deadline = time.monotonic() + 5
        while True:
            pid, status = os.waitpid(child.pid, os.WNOHANG | os.WUNTRACED)
            if pid:
                assert os.WIFSTOPPED(status), (label, "child exited before hook")
                break
            assert time.monotonic() < deadline, (label, "hook timeout")
            time.sleep(0.01)
        verify = mutation(directory)
        child.send_signal(signal.SIGCONT)
        _, diagnostic = child.communicate(timeout=5)
        assert child.returncode != 0, (label, "race accepted")
        assert diagnostic.startswith(b"agy-settings-config:"), diagnostic
        verify()
        # Includes moved original directories; no secret temporary files may leak.
        assert not list((root / f"race-{label}").rglob(".agy-settings-config.*")), label
    finally:
        if child.poll() is None:
            child.send_signal(signal.SIGCONT)
            child.terminate()
            try:
                child.communicate(timeout=2)
            except subprocess.TimeoutExpired:
                child.kill()
                child.communicate(timeout=2)


def competing_target(kind):
    def mutate(directory):
        target = directory / "settings.json"
        sentinel = directory.parent / "competitor"
        sentinel.write_bytes(b'{"winner": "private-example"}')
        if kind == "create":
            target.write_bytes(sentinel.read_bytes())
        elif kind == "replace":
            candidate = directory / "replacement"
            candidate.write_bytes(sentinel.read_bytes())
            candidate.replace(target)
        elif kind == "edit":
            target.write_bytes(b'{"showFeedbackSurvey": true, "edited": 42}')
        elif kind == "symlink":
            target.unlink(missing_ok=True)
            target.symlink_to(sentinel)
        elif kind == "fifo":
            target.unlink()
            os.mkfifo(target)
        before, outside = snapshot(target), snapshot(sentinel)
        def verify():
            assert snapshot(target) == before, kind
            assert snapshot(sentinel) == outside, kind
        return verify
    return mutate


race("create", "before-publish", False, competing_target("create"))
race("create-symlink", "before-publish", False, competing_target("symlink"))
for kind in ("replace", "edit", "symlink", "fifo"):
    race(kind, "before-replace", True, competing_target(kind))
# Opening after a deterministic early pause must not hang on a substituted FIFO.
race("early-fifo", "after-directory-open", True, competing_target("fifo"))


def replace_parent(kind, ancestor):
    def mutate(directory):
        victim = directory.parent if ancestor else directory
        moved = victim.with_name(victim.name + "-original")
        victim.rename(moved)
        if kind == "symlink":
            outside = victim.with_name(victim.name + "-outside")
            outside.mkdir()
            victim.symlink_to(outside, target_is_directory=True)
        else:
            victim.mkdir()
            outside = victim
        outside.joinpath("sentinel").write_bytes(b"preserve")
        before = snapshot(outside / "sentinel")
        original_target = moved / ("antigravity-cli/settings.json" if ancestor else "settings.json")
        original = snapshot(original_target) if original_target.exists() else None
        def verify():
            assert sorted(p.name for p in outside.iterdir()) == ["sentinel"]
            assert snapshot(outside / "sentinel") == before
            if original is None:
                assert not original_target.exists()
            else:
                assert snapshot(original_target) == original
        return verify
    return mutate


for hook, exists in (("after-directory-open", True), ("before-publish", False),
                     ("before-replace", True)):
    for kind in ("symlink", "directory"):
        for ancestor in (False, True):
            race(f"parent-{hook}-{kind}-{ancestor}", hook, exists,
                 replace_parent(kind, ancestor))

# Explicit path isolation: HOME points at a decoy; Gemini and agents.md are untouched.
isolated = fixture("isolation")
gemini = isolated.parent / "settings.json"
gemini.write_bytes(b"Gemini settings: private-example sentinel, not even JSON\n")
gemini.chmod(0o640)
agents_source = isolated.parent / "captain-instructions"
agents_source.write_bytes(b"fixture instruction content\n")
agents_link = isolated / "agents.md"
agents_link.symlink_to(agents_source)
decoy = fixture("decoy-home")
decoy.joinpath("settings.json").write_bytes(b"do not read or modify\n")
protected = [gemini, agents_source, agents_link, decoy / "settings.json"]
before = [snapshot(p) for p in protected]
run(isolated, env=dict(os.environ, HOME=str(decoy.parent.parent)))
assert_settings(isolated)
assert [snapshot(p) for p in protected] == before
assert sorted(p.name for p in isolated.iterdir()) == ["agents.md", "settings.json"]
assert sorted(p.name for p in isolated.parent.iterdir()) == ["antigravity-cli", "captain-instructions", "settings.json"]

# Check exact Home Manager wiring and execute its extracted command in a fixture.
home = (repo / "home.nix").read_text(encoding="utf-8")
match = re.search(r'home\.activation\.agySettings = lib\.hm\.dag\.entryAfter \[ "linkGeneration" \] \'\'(.*?)\'\';',
                  home, re.S)
assert match, "missing after-linkGeneration activation"
command = match.group(1)
expected = ('${pkgs.python3}/bin/python3 ${./agents/materialize-agy-settings.py} \\\n'
            '      "${config.home.homeDirectory}/.gemini/antigravity-cli"')
assert command.strip() == expected
for path in (".gemini/settings.json", ".gemini/antigravity-cli/settings.json"):
    assert not re.search(r'home\.file\."' + re.escape(path) + r'"', home), path
assert 'home.file.".gemini/antigravity-cli/agents.md".source = ./AGENTS.md;' in home
hook_home = root / "extracted-hook-home"
hook_home.mkdir()
# Substitution includes shell quoting for the repository and interpreter paths.
import shlex
command = command.replace('${pkgs.python3}/bin/python3', shlex.quote(sys.executable))
command = command.replace('${./agents/materialize-agy-settings.py}', shlex.quote(str(helper)))
command = command.replace('${config.home.homeDirectory}', str(hook_home))
subprocess.run(["bash", "-eu", "-c", command], check=True, timeout=5)
assert_settings(hook_home / ".gemini/antigravity-cli")

workflow = (repo / ".github/workflows/dotfiles-checks.yml").read_text(encoding="utf-8")
assert "agents/materialize-agy-settings.py" in workflow
assert workflow.count("tests/agy-settings-config.test.sh") >= 2
print("ok - Agy survey convergence, private modes, isolation, strict JSON, wiring, and fail-closed races")
PY
