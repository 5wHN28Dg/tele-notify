## The Review screen's corpus labels (#158): `telenotify labels pull`
## copies the labels a server's screen wrote into this machine's file, where
## `telenotify eval` runs.
##
## The file is the one the screen writes (tui/telenotify_tui/screens/
## review_data.py): one JSON line per post, `{"id": "chat:msg", "text",
## "label", "source": "review", "at": unix time}`, at $TELENOTIFY_LABELS or
## ~/.local/share/tele-notify-corpus/review-labels.jsonl. A pull follows the
## screen's rules: one line per post id, the later decision (the larger
## "at") wins, every other line is kept byte for byte (even one that isn't
## UTF-8 or JSON), and the file is rewritten whole under the screen's lock
## (an exclusive flock on <file>.lock) and swapped in, so a crash never
## leaves half a file and a screen labelling at the same time loses nothing.
##
## The server is read over ssh with the options given, as
## deploy/push-to-server.sh does, so no new secret is needed.

import std/[json, os, osproc, streams, strutils, tables, tempfiles, options]
from std/posix import nil
from std/unicode import validateUtf8

const remoteFile* = ".local/share/tele-notify-corpus/review-labels.jsonl"
  ## The labels file on the server, under the ssh account's home.

const remoteCommand* = "sh -c 'f=$HOME/" & remoteFile & "; [ ! -e \"$f\" ] || exec cat \"$f\"'"
  ## Run by ssh on the server: the file, or nothing if there is none yet.
  ## In sh -c, so the account's login shell doesn't matter.

proc labelsPath*(): string =
  ## $TELENOTIFY_LABELS, or review-labels.jsonl in the private corpus folder
  ## (the screen's labels_path).
  let env = getEnv("TELENOTIFY_LABELS")
  if env != "": expandTilde(env)
  else: getHomeDir() / ".local" / "share" / "tele-notify-corpus" / "review-labels.jsonl"

proc lineId*(line: string): Option[string] =
  ## The line's post id, as the screen's _line_id reads it: a line that
  ## isn't UTF-8, isn't JSON or isn't an object with "id" has none.
  if validateUtf8(line) != -1: return none(string)
  let j = try: parseJson(line)
          except CatchableError: return none(string)
  if j.kind != JObject or not j.hasKey("id"): return none(string)
  let id = j["id"]
  case id.kind   # Python's str() of the value
  of JString: some(id.getStr)
  of JInt: some($id.getBiggestInt)
  of JBool: some(if id.getBool: "True" else: "False")
  of JNull: some("None")
  else: some($id)

proc lineAt(line: string): int64 =
  ## The line's "at" (when it was decided), 0 if it has none.
  try:
    let j = parseJson(line)
    if j.kind == JObject and j{"at"} != nil and j["at"].kind == JInt: j["at"].getBiggestInt
    else: 0
  except CatchableError: 0

proc isLabel(line: string): bool =
  ## A line worth copying: an object with an id and a text label.
  if lineId(line).isNone: return false
  let j = parseJson(line)
  j{"label"} != nil and j["label"].kind == JString

type PullCounts* = object
  added*, newer*, kept*, skipped*: int
    ## posts new here; posts whose server decision is later than the one
    ## here; posts already here with the same or a later decision; server
    ## lines that aren't labels

proc nonBlankLines(data: string): seq[string] =
  ## Python's bytes.splitlines() without the blank lines, as the screen reads the file.
  for l in data.splitLines():
    if l.strip() != "": result.add l

proc merge*(local, remote: string, counts: var PullCounts): seq[string] =
  ## The lines of the merged file: `local`'s lines, with each post `remote`
  ## decided later replaced by the server's line (moved to the end, as the
  ## screen does for a new decision) and each post new here added at the end.
  # the server's latest line per post, in the order they first appear there
  var order: seq[string]
  var best = initTable[string, (int64, string)]()
  for l in nonBlankLines(remote):
    if not isLabel(l):
      inc counts.skipped
      continue
    let id = lineId(l).get
    let at = lineAt(l)
    if id notin best: order.add id
    if id notin best or at >= best[id][0]: best[id] = (at, l)
  let lines = nonBlankLines(local)
  var here = initTable[string, int64]()   # the latest decision here per post
  for l in lines:
    let id = lineId(l)
    if id.isSome: here[id.get] = max(here.getOrDefault(id.get, low(int64)), lineAt(l))
  var replace: seq[string]
  for id in order:
    if id notin here: inc counts.added
    elif best[id][0] > here[id]:
      inc counts.newer
      replace.add id
    else: inc counts.kept
  for l in lines:
    let id = lineId(l)
    if id.isNone or id.get notin replace: result.add l
  for id in order:
    if id notin here or id in replace: result.add best[id][1]

proc flock(fd, operation: cint): cint {.importc, header: "<sys/file.h>".}
const lockEx = 2.cint

proc makePrivateDir(dir: string) =
  ## `dir` and its parents; `dir` itself private (0700), as the screen makes it.
  if dirExists(dir): return
  let parent = dir.parentDir
  if parent != "" and parent != dir: createDir(parent)
  if posix.mkdir(dir.cstring, 0o700) != 0 and osLastError().int32 != posix.EEXIST:
    raiseOSError(osLastError(), dir)

proc mergeInto*(path, remote: string): PullCounts =
  ## Merge the server's file `remote` into the labels file at `path`, under
  ## the screen's lock. The file is written only if something changed.
  var probe: PullCounts
  discard merge("", remote, probe)
  result.skipped = probe.skipped
  if probe.added == 0: return   # nothing on the server: nothing to lock or write
  makePrivateDir(path.parentDir)
  let lockPath = path & ".lock"
  let fd = posix.open(lockPath.cstring, posix.O_RDWR or posix.O_CREAT or posix.O_CLOEXEC, 0o600)
  if fd < 0: raiseOSError(osLastError(), lockPath)
  defer: discard posix.close(fd)   # releases the lock
  while flock(fd, lockEx) != 0:
    if osLastError().int32 != posix.EINTR: raiseOSError(osLastError(), lockPath)
  let local = if fileExists(path): readFile(path) else: ""
  result = PullCounts()
  let lines = merge(local, remote, result)
  if result.added == 0 and result.newer == 0: return
  var (f, tmp) = createTempFile(".review-labels.", ".tmp", path.parentDir)
  var writing = true
  try:
    for l in lines:
      f.write l
      f.write "\n"
    writing = false
    f.close()
    setFilePermissions(tmp, {fpUserRead, fpUserWrite})
    moveFile(tmp, path)
  except CatchableError:
    if writing: f.close()
    removeFile(tmp)
    raise

proc readRemote*(target: string, sshOptions: seq[string]): string =
  ## The server's labels file over ssh (empty if it has none). Raises
  ## IOError naming what ssh said if it fails.
  let p = startProcess("ssh", args = sshOptions & @[target, remoteCommand], options = {poUsePath})
  defer: p.close()
  p.inputStream.close()
  result = p.outputStream.readAll()
  let err = p.errorStream.readAll()
  let code = p.waitForExit()
  if code != 0:
    var why = ""
    for l in err.splitLines():
      if l.strip() != "": why = l.strip()
    raise newException(IOError, "couldn't read the labels on " & target & " (ssh exited with " & $code &
      (if why != "": ": " & why else: "") & ")")

proc shown(path: string): string =
  ## `path` with the home folder as ~.
  let home = getHomeDir()
  if path.startsWith(home): "~/" & path[home.len .. ^1] else: path

proc report*(target, path: string, c: PullCounts): string =
  ## What a pull did, in plain words.
  let total = c.added + c.newer + c.kept
  if total == 0:
    result = "no review labels on " & target & " yet; nothing changed"
  else:
    result = "from " & target & ": " & $c.added & " new, " & $c.newer & " decided later there (replaced here), " &
      $c.kept & " already here"
    result.add(if c.added + c.newer > 0: "; saved in " & shown(path) else: "; nothing changed")
  if c.skipped > 0:
    result.add "\n" & $c.skipped & " line(s) there aren't labels (not JSON, or no id or label) and were left out"

const pullUsage* = "usage: telenotify labels pull USER@HOST [ssh options...]"

proc cmdLabels*(args: seq[string]): int =
  ## `telenotify labels pull USER@HOST [ssh options...]`; the exit code.
  if args.len >= 1 and args[0] in ["--help", "-h"]:
    echo pullUsage
    return 0
  if args.len < 2 or args[0] != "pull" or args[1].startsWith("-"):
    stderr.writeLine pullUsage
    return 2
  let target = args[1]
  let path = labelsPath()
  let remote = try: readRemote(target, args[2 .. ^1])
               except CatchableError as e:   # ssh missing, or it failed
                 stderr.writeLine "telenotify labels pull: " & e.msg.splitLines()[0] & "; nothing changed"
                 return 1
  try:
    echo report(target, path, mergeInto(path, remote))
    0
  except CatchableError as e:
    stderr.writeLine "telenotify labels pull: couldn't save the labels in " & shown(path) & " (" &
      e.msg.splitLines()[0] & "); nothing changed"
    1
