"""`telenotify labels pull` (#158) against the screen's own labels file: the real program, a fake
ssh on PATH whose "server" is a temporary home, and labels written by the screen's write_label on
both sides. The merge rules themselves are tested in tests/tlabels.nim; here, that the two agree
on the file and share the screen's lock."""

from __future__ import annotations

import fcntl
import json
import os
import stat
import subprocess
import time
from pathlib import Path

import pytest

from telenotify_tui.screens.review_data import write_label
from telenotify_tui.store import Review

TARGET = "telenotify@example.invalid"


def review(msg_id: int, text: str = "t") -> Review:
    return Review(id=msg_id, chat_id=-1, msg_id=msg_id, chat_title="c", text=text, reasons="", role="",
                  link="", status="pending", at=0)


@pytest.fixture
def setup(tmp_path: Path, binary: Path):
    server = tmp_path / "server-home"
    fakes = tmp_path / "fakes"
    fakes.mkdir()
    ssh = fakes / "ssh"
    ssh.write_text("#!/bin/sh\nfor a; do cmd=$a; done\n"
                   f'exec env HOME="{server}" sh -c "$cmd"\n')
    ssh.chmod(ssh.stat().st_mode | stat.S_IXUSR)
    here = Path.home() / ".local" / "share" / "tele-notify-corpus" / "review-labels.jsonl"
    there = server / ".local" / "share" / "tele-notify-corpus" / "review-labels.jsonl"
    env = dict(os.environ, PATH=f"{fakes}:{os.environ['PATH']}")
    return binary, env, here, there


def test_labels_from_the_screen_on_both_sides_merge(setup):
    binary, env, here, there = setup
    write_label(review(1), "to_send", there, now=10)       # decided later on the server
    write_label(review(2), "discarded", there, now=10)     # new here
    write_label(review(3), "kept", there, now=1)           # older than the decision here
    write_label(review(1), "discarded", here, now=5)
    write_label(review(3), "discarded", here, now=7)
    with here.open("ab") as f:
        f.write(b"\xff\xfe not a label\n")
    r = subprocess.run([str(binary), "labels", "pull", TARGET], env=env, capture_output=True, text=True,
                       timeout=60, check=False)
    assert r.returncode == 0, r.stderr
    assert "1 new, 1 decided later there (replaced here), 1 already here" in r.stdout
    lines = here.read_bytes().splitlines()
    assert lines[1] == b"\xff\xfe not a label"                     # kept byte for byte
    got = {json.loads(l)["id"]: json.loads(l)["label"] for l in lines if l != lines[1]}
    assert got == {"-1:1": "TRUE", "-1:2": "FALSE", "-1:3": "FALSE"}
    # and the screen goes on with the merged file: a new decision replaces the pulled line
    write_label(review(2), "to_send", here, now=20)
    ids = [json.loads(l)["id"] for l in here.read_bytes().splitlines() if l != lines[1]]
    assert sorted(ids) == ["-1:1", "-1:2", "-1:3"]


def test_a_pull_waits_for_the_screens_lock(setup):
    binary, env, here, there = setup
    write_label(review(1), "to_send", there, now=10)
    write_label(review(9), "discarded", here, now=1)
    before = here.read_bytes()
    fd = os.open(f"{here}.lock", os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)                   # a Review screen writing a label now
        p = subprocess.Popen([str(binary), "labels", "pull", TARGET], env=env,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        time.sleep(1.0)
        assert p.poll() is None                         # waiting for the lock
        assert here.read_bytes() == before
    finally:
        os.close(fd)                                    # releases it
    assert p.wait(timeout=60) == 0
    assert [json.loads(l)["id"] for l in here.read_bytes().splitlines()] == ["-1:9", "-1:1"]
