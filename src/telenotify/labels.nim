## Review decisions as corpus labels, the way the terminal screen writes them
## (tui/telenotify_tui/screens/review_data.py `write_label`, `remove_label`).
##
## Every send, match or discard is also a label for the test corpus: "TRUE"
## (it should reach the channel; a match too) or "FALSE". One JSON line per
## post, `{"id": "<chat>:<msg>", "text", "label", "source": "review", "at"}`,
## in `$TELENOTIFY_LABELS` or `~/.local/share/tele-notify-corpus/review-labels.jsonl`,
## so `telenotify eval` can run on the file directly. A later decision
## replaces the post's line; every other line is kept byte for byte. The
## folder is made private (0700) if missing; the file is written whole and
## swapped in, under a lock on `<name>.lock` (the screen takes the same one),
## so two writers never lose each other's labels.

import std/[json, os, strutils, times, sysrand]
from std/posix import nil

proc flock(fd, operation: cint): cint {.importc, header: "<sys/file.h>".}
const lockEx = 2.cint

proc labelsPath*(): string =
  ## $TELENOTIFY_LABELS, or review-labels.jsonl in the private corpus folder.
  let env = getEnv("TELENOTIFY_LABELS")
  if env != "": return env.expandTilde
  getHomeDir() / ".local" / "share" / "tele-notify-corpus" / "review-labels.jsonl"

proc labelFor*(decision: string): string =
  ## "TRUE" for a send or a match, "FALSE" for a discard, "" for anything else.
  case decision
  of "to_send", "kept": "TRUE"
  of "discarded": "FALSE"
  else: ""

proc labelId*(chat, msg: int64): string = $chat & ":" & $msg

proc lineId(line: string): string =
  ## A line's id as text ("" when it has none, or isn't JSON: kept as is).
  try:
    let j = parseJson(line)
    if j.kind != JObject or not j.hasKey("id"): return ""
    let id = j["id"]
    case id.kind
    of JString: id.getStr
    of JInt: $id.getBiggestInt
    else: $id
  except CatchableError: ""

proc rewrite(path, lid: string, line: string, add: bool) =
  ## Drop the line for `lid` and append `line` (if `add`), under the lock, atomically.
  let dir = path.parentDir
  if dir != "" and not dirExists(dir):
    createDir(dir)
    setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
  let lockPath = path & ".lock"
  let fd = posix.open(lockPath.cstring, posix.O_RDWR or posix.O_CREAT, 0o600)
  if fd < 0: raise newException(IOError, "could not open " & lockPath & ": " & osErrorMsg(osLastError()))
  try:
    if flock(fd, lockEx) != 0:
      raise newException(IOError, "could not lock " & lockPath & ": " & osErrorMsg(osLastError()))
    var lines: seq[string]
    if fileExists(path):
      for l in readFile(path).split('\n'):
        let l = l.strip(leading = false, chars = {'\r'})
        if l.strip != "" and lineId(l) != lid: lines.add l
    if add: lines.add line
    var tag = ""
    for b in urandom(6): tag.add b.toHex(2).toLowerAscii
    let tmp = (if dir == "": "." else: dir) / (".review-labels." & tag & ".tmp")
    try:
      var body = ""
      for l in lines: body.add l & "\n"
      writeFile(tmp, body)
      setFilePermissions(tmp, {fpUserRead, fpUserWrite})
      moveFile(tmp, path)
    except CatchableError as e:
      try: removeFile(tmp)
      except CatchableError: discard
      raise e
  finally:
    discard posix.close(fd)   # releases the lock

proc writeLabel*(chat, msg: int64, text, decision: string, path = "", at = 0'i64) =
  ## Record `decision` ("to_send", "kept" or "discarded") for a post as its
  ## corpus label. Raises on a write that fails, or an unknown decision.
  let label = labelFor(decision)
  if label == "": raise newException(ValueError, "not a decision: " & decision)
  let lid = labelId(chat, msg)
  let entry = %*{"id": lid, "text": text, "label": label, "source": "review",
                 "at": (if at == 0: getTime().toUnix else: at)}
  rewrite(if path == "": labelsPath() else: path, lid, $entry, add = true)

proc removeLabel*(chat, msg: int64, path = "") =
  ## Take a post's label out again (its decision was undone). No file: nothing to do.
  let p = if path == "": labelsPath() else: path
  if fileExists(p): rewrite(p, labelId(chat, msg), "", add = false)
