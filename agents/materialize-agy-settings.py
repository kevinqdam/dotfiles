#!/usr/bin/env python3
"""Converge only Agy's survey preference in an ordinary writable settings file.

Descriptor/metadata checks detect ordinary races, but are not compare-and-swap.
Agy settings writers must be quiescent during activation; no shared lock is known.
"""

from __future__ import annotations

import errno
import json
import math
import os
import signal
import stat
import sys
from typing import Any

SETTINGS_NAME = "settings.json"
MAX_BYTES = 1_048_576
DIRECTORY_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


def test_hook(name: str) -> None:
    if os.environ.get("AGY_SETTINGS_CONFIG_TEST_HOOK") == name:
        os.kill(os.getpid(), signal.SIGSTOP)


def same_identity(left: os.stat_result, right: os.stat_result) -> bool:
    return left.st_dev == right.st_dev and left.st_ino == right.st_ino


def same_metadata(left: os.stat_result, right: os.stat_result) -> bool:
    return (
        same_identity(left, right)
        and left.st_size == right.st_size
        and left.st_nlink == right.st_nlink
        and left.st_mode == right.st_mode
        and left.st_uid == right.st_uid
        and left.st_gid == right.st_gid
        and left.st_mtime_ns == right.st_mtime_ns
        and left.st_ctime_ns == right.st_ctime_ns
    )


def open_directory_chain(path: str, create: bool) -> int:
    parts = path.split("/")[1:]
    if not path.startswith("/") or not parts or any(p in ("", ".", "..") for p in parts):
        raise ValueError("directory must be absolute and canonical, without empty/dot components")
    fd = os.open("/", DIRECTORY_FLAGS)
    try:
        for part in parts:
            try:
                next_fd = os.open(part, DIRECTORY_FLAGS, dir_fd=fd)
            except FileNotFoundError:
                if not create:
                    raise
                try:
                    os.mkdir(part, 0o700, dir_fd=fd)
                except FileExistsError:
                    pass
                next_fd = os.open(part, DIRECTORY_FLAGS, dir_fd=fd)
            os.close(fd)
            fd = next_fd
        if os.fstat(fd).st_uid != os.geteuid():
            raise ValueError("refusing directory not owned by the activation user")
        return fd
    except BaseException:
        os.close(fd)
        raise


def reject_duplicate_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON key")
        result[key] = value
    return result


def reject_constant(_value: str) -> None:
    raise ValueError("non-finite JSON constant")


def finite_float(value: str) -> float:
    result = float(value)
    if not math.isfinite(result):
        raise ValueError("non-finite JSON number")
    return result


def parse_settings(data: bytes) -> dict[str, Any]:
    try:
        settings = json.loads(
            data.decode("utf-8-sig"),
            object_pairs_hook=reject_duplicate_keys,
            parse_constant=reject_constant,
            parse_float=finite_float,
        )
    except (ValueError, RecursionError) as from_exception:
        # Do not echo parser details, keys, or values from private settings.
        raise ValueError("invalid settings JSON; repair the existing file before activation") from from_exception
    if not isinstance(settings, dict):
        raise ValueError("settings root must be a JSON object; existing file preserved")
    return settings


def validate_target(info: os.stat_result) -> None:
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise ValueError("refusing symlink, non-regular, or hard-linked settings.json")
    if info.st_uid != os.geteuid():
        raise ValueError("refusing settings.json not owned by the activation user")


def read_all(fd: int) -> bytes:
    chunks: list[bytes] = []
    total = 0
    while True:
        chunk = os.read(fd, min(65536, MAX_BYTES + 1 - total))
        if not chunk:
            return b"".join(chunks)
        total += len(chunk)
        if total > MAX_BYTES:
            raise ValueError("settings.json exceeds the 1 MiB limit; existing file preserved")
        chunks.append(chunk)


class Materializer:
    def __init__(self, path: str, directory_fd: int):
        self.path = path
        self.directory_fd = directory_fd

    def verify_directory(self) -> None:
        current = open_directory_chain(self.path, False)
        try:
            held = os.fstat(self.directory_fd)
            if held.st_uid != os.geteuid() or not same_identity(held, os.fstat(current)):
                raise ValueError("canonical CLI directory changed during activation; retry when quiescent")
        finally:
            os.close(current)

    def inspect(self) -> os.stat_result:
        return os.stat(SETTINGS_NAME, dir_fd=self.directory_fd, follow_symlinks=False)

    def verify_target(self, expected: os.stat_result) -> None:
        current = self.inspect()
        validate_target(current)
        if not same_metadata(expected, current):
            raise ValueError("settings.json changed during activation; retry when quiescent")

    def open_temp(self) -> tuple[str, int]:
        for counter in range(100):
            name = f".agy-settings-config.{os.getpid()}.{counter}"
            try:
                fd = os.open(
                    name,
                    os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                    0o600,
                    dir_fd=self.directory_fd,
                )
                return name, fd
            except FileExistsError:
                pass
        raise ValueError("could not allocate a private temporary settings file")

    def publish(self, content: bytes, expected: os.stat_result | None) -> None:
        if len(content) > MAX_BYTES:
            raise ValueError("converged settings would exceed the 1 MiB limit; existing file preserved")
        name, fd = self.open_temp()
        try:
            view = memoryview(content)
            while view:
                written = os.write(fd, view)
                if written == 0:
                    raise OSError(errno.EIO, "short write to temporary settings file")
                view = view[written:]
            os.fchmod(fd, 0o600)
            os.fsync(fd)
            temporary = os.fstat(fd)
            validate_target(temporary)
            test_hook("before-publish" if expected is None else "before-replace")
            # These checks must follow the pause, including canonical parent identity.
            self.verify_directory()
            temp_path = os.stat(name, dir_fd=self.directory_fd, follow_symlinks=False)
            if not same_metadata(temporary, temp_path):
                raise ValueError("temporary settings file changed during activation")
            if expected is None:
                # No-clobber publication: a concurrent creator wins, even a symlink.
                os.link(
                    name, SETTINGS_NAME,
                    src_dir_fd=self.directory_fd, dst_dir_fd=self.directory_fd,
                    follow_symlinks=False,
                )
                os.unlink(name, dir_fd=self.directory_fd)
            else:
                self.verify_target(expected)
                os.rename(name, SETTINGS_NAME,
                          src_dir_fd=self.directory_fd, dst_dir_fd=self.directory_fd)
            published = os.fstat(fd)
            current = self.inspect()
            validate_target(published)
            validate_target(current)
            if (
                not same_metadata(published, current)
                or not same_identity(temporary, published)
                or stat.S_IMODE(published.st_mode) != 0o600
            ):
                raise ValueError("published settings changed during activation; inspect settings.json")
            self.verify_directory()
        finally:
            # Never remove a competing file or roll back a published settings file.
            try:
                leftover = os.stat(name, dir_fd=self.directory_fd, follow_symlinks=False)
                if same_identity(leftover, os.fstat(fd)):
                    os.unlink(name, dir_fd=self.directory_fd)
            except FileNotFoundError:
                pass
            finally:
                os.close(fd)

    def run(self) -> None:
        self.verify_directory()
        try:
            existing = self.inspect()
        except FileNotFoundError:
            self.publish(b'{\n  "showFeedbackSurvey": false\n}\n', None)
            return
        validate_target(existing)
        fd = os.open(
            SETTINGS_NAME,
            os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC,
            dir_fd=self.directory_fd,
        )
        try:
            before = os.fstat(fd)
            validate_target(before)
            if not same_metadata(existing, before):
                raise ValueError("settings.json changed while opening; existing file preserved")
            data = read_all(fd)
            after = os.fstat(fd)
            if not same_metadata(before, after):
                raise ValueError("settings.json changed while reading; existing file preserved")
            self.verify_target(after)
            self.verify_directory()
            settings = parse_settings(data)
            if settings.get("showFeedbackSurvey") is False:
                if stat.S_IMODE(after.st_mode) == 0o600:
                    self.verify_target(after)
                    self.verify_directory()
                    return
                content = data  # Permission-only correction preserves the original bytes.
            else:
                settings["showFeedbackSurvey"] = False
                content = (json.dumps(settings, ensure_ascii=True, indent=2, allow_nan=False) + "\n").encode("utf-8")
            self.publish(content, after)
        finally:
            os.close(fd)


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(f"agy-settings-config: usage: {argv[0]} <canonical-antigravity-cli-directory>", file=sys.stderr)
        return 2
    directory_fd = -1
    try:
        directory_fd = open_directory_chain(argv[1], True)
        test_hook("after-directory-open")
        Materializer(argv[1], directory_fd).run()
        return 0
    except (OSError, ValueError, RecursionError):
        # OSError text can contain private paths; give actionable context without data.
        print("agy-settings-config: could not safely converge settings.json; check canonical "
              "directory ownership, regular single-link readable JSON, and quiescent writers. "
              "No unsafe target is reset.", file=sys.stderr)
        return 1
    finally:
        if directory_fd >= 0:
            os.close(directory_fd)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
