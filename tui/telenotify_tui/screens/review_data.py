"""Data helpers for the Review screen: decision history and corpus labels.

Every send / keep / discard made on the Review screen is also a label for
the test corpus: "TRUE" (this should reach the channel; "keep" too, it is
a match the old bot already sent) or "FALSE" (it shouldn't). The labels go to one JSON line per post, in the same shape as
the eval corpus ({"id", "text", "label"}), so `telenotify eval` can run on
the file directly.
"""

from __future__ import annotations

import errno
import fcntl
import json
import os
import pwd
import tempfile
import time
from pathlib import Path

from ..prefs import shown_path, why_not_written
from ..store import Review, Store

DECIDED = ("to_send", "sending", "sent", "discarded", "kept")
# decisions History can take back: anything the bot hasn't claimed to send (#76)
UNDOABLE = ("to_send", "discarded", "kept")
# "kept" is a true match that must not be sent again: the same label as send
LABELS = {"to_send": "TRUE", "kept": "TRUE", "discarded": "FALSE"}


def labels_path() -> Path:
    """$TELENOTIFY_LABELS, or review-labels.jsonl in the private corpus folder."""
    env = os.environ.get("TELENOTIFY_LABELS")
    if env:
        return Path(env).expanduser()
    return Path.home() / ".local" / "share" / "tele-notify-corpus" / "review-labels.jsonl"


def label_id(review: Review) -> str:
    return f"{review.chat_id}:{review.msg_id}"


def _line_id(line: bytes) -> str | None:
    try:
        obj = json.loads(line)   # a line that isn't UTF-8 / JSON has no id and is kept as is
    except ValueError:
        return None
    return str(obj.get("id")) if isinstance(obj, dict) and "id" in obj else None


def write_label(review: Review, decision: str, path: Path | None = None,
                now: int | None = None) -> Path:
    """Record `decision` ("to_send" / "kept" / "discarded") for `review` as a corpus label.

    A post already in the file gets its line replaced (the later decision
    wins); every other line is kept byte for byte, even one that isn't valid
    UTF-8. The folder is created private (0700) if missing; the file is
    written whole and swapped in, so a crash never leaves half a file. A lock
    on a sidecar file (<name>.lock) keeps two open screens from losing each
    other's labels.
    """
    path = path or labels_path()
    entry: dict ={"id": label_id(review), "text": review.text, "label": LABELS[decision],
             "source": "review", "at": int(time.time()) if now is None else now}
    _rewrite(path, entry["id"], json.dumps(entry, ensure_ascii=False).encode("utf-8"))
    return path


def remove_label(review: Review, path: Path | None = None) -> Path:
    """Take `review`'s label out of the file again (its decision was undone).
    Every other line is kept byte for byte; no file means nothing to do."""
    path = path or labels_path()
    if path.exists():
        _rewrite(path, label_id(review), None)
    return path


def _rewrite(path: Path, lid: str, line: bytes | None) -> None:
    """Drop the line for `lid` and append `line` (if any), under the lock, atomically."""
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock_fd = os.open(path.with_name(path.name + ".lock"), os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        lines: list[bytes] = []
        if path.exists():
            lines = [l for l in path.read_bytes().splitlines()
                     if l.strip() and _line_id(l) != lid]
        if line is not None:
            lines.append(line)
        fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".review-labels.", suffix=".tmp")
        try:
            with os.fdopen(fd, "wb") as f:
                f.write(b"".join(l + b"\n" for l in lines))
            os.chmod(tmp, 0o600)
            os.replace(tmp, path)
        except BaseException:
            Path(tmp).unlink(missing_ok=True)
            raise
    finally:
        os.close(lock_fd)   # releases the lock


def _account(uid: int) -> str:
    try:
        return pwd.getpwuid(uid).pw_name
    except KeyError:
        return str(uid)


def _owner(folder: Path) -> int:
    """Who owns `folder` (this account if it can't be told)."""
    try:
        return folder.stat().st_uid
    except OSError:
        return os.getuid()


def _in_the_way(p: Path) -> Path:
    """The nearest of `p` and its parents that is there but isn't a folder (a file, or a link to
    nothing): what stopped a folder being made. `p` itself if there is none."""
    for q in (p, *p.parents):
        if os.path.lexists(q):
            return p if q.is_dir() else q
    return p


def _label_trouble(error: OSError | ValueError, path: Path | None) -> tuple[str, str]:
    """Where the labels file couldn't be written and why, and what to do, in plain words (#158).
    It names what refused the write: a file (the lock or the labels file) that can't be written,
    or the folder the write was refused in (the parent of what failed: the corpus folder mkdir
    couldn't make, or the temporary file), or what is in the way of a folder."""
    path = path or labels_path()
    if not isinstance(error, OSError):   # e.g. a NUL in $TELENOTIFY_LABELS
        return (f"at {shown_path(path)} (that path can't be used)",
                "Check TELENOTIFY_LABELS, or unset it to use the corpus folder")
    failed = Path(os.fsdecode(error.filename)) if error.filename else path
    me = os.getuid()
    if error.errno in (errno.EEXIST, errno.ENOTDIR):   # mkdir: something not a folder in the way
        thing = _in_the_way(failed)
        where = (f"in {shown_path(thing.parent)} ({shown_path(thing)} is something that isn't a folder: "
                 "a file, or a link to nothing)")
        return where, f"Remove or rename {shown_path(thing)}"
    if error.errno == errno.EISDIR:      # the labels file (or its lock) is a folder
        return (f": {shown_path(failed)} is a folder", f"Remove or rename the folder {shown_path(failed)}")
    why, todo = why_not_written(error)
    if error.errno in (errno.EACCES, errno.EPERM) and os.path.lexists(failed) and not failed.is_dir():
        # the lock or the labels file itself refuses, in a folder that may well be ours
        owner = _owner(failed)
        if failed.name.endswith(".lock"):
            todo = (f"That file belongs to {_account(owner)}: remove it (rm {failed}); the screen makes a new one"
                    if owner != me else f"Run chmod u+rw {failed}")
        elif owner != me:
            todo = f"That file belongs to {_account(owner)}: as root, run chown {_account(me)}: {failed}"
        else:
            todo = f"Run chmod u+rw {failed}"
        return f": {shown_path(failed)} can't be read or written by {_account(me)}", todo
    folder = failed.parent
    if error.errno in (errno.EACCES, errno.EPERM):
        owner = _owner(folder)
        if owner != me:                  # e.g. ~/.local/share made by root on a server
            todo = f"That folder belongs to {_account(owner)}: as root, run chown {_account(me)}: {folder}"
    return f"in {shown_path(folder)} ({why})", todo


def _gap(where: str) -> str:
    """Between the sentence and `where`: nothing before ": the file ...", else a space."""
    return "" if where.startswith(":") else " "


def label_not_saved(error: OSError | ValueError, decision: str, undo_key: str, path: Path | None = None) -> str:
    """The note when write_label failed: the decision is saved, only its corpus label isn't; where,
    why and what to do. The raw error isn't in it (the screen logs that). A discard or a match can be
    labelled later (undo it in History and decide again); an approval can't, since it is sent long
    before a folder is fixed, so its label is lost (#158 review)."""
    where, todo = _label_trouble(error, path)
    head = f"your decision is saved; only its test label (for telenotify eval) couldn't be saved{_gap(where)}{where}"
    if decision == "to_send":
        return f"{head}, so this post's label is lost. {todo}; then the labels of the next ones are kept."
    return f"{head}. {todo}, then press {undo_key} on it in History and decide again to keep its label."


def label_not_removed(error: OSError | ValueError, path: Path | None = None) -> str:
    """The note when remove_label failed after an undo: the old label stays in the file."""
    where, todo = _label_trouble(error, path)
    return (f"but its old test label (for telenotify eval) couldn't be taken out{_gap(where)}{where}. "
            f"{todo}; deciding it again replaces that label.")


def history(store: Store, limit: int = 50) -> list[Review]:
    """Recently decided reviews (approved, being sent, sent, kept, discarded), newest decision first."""
    rows = [r for status in DECIDED for r in store.reviews(status)]
    rows.sort(key=lambda r: (r.decided_at or r.at, r.id), reverse=True)
    return rows[:limit]
