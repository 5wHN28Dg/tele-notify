## `telenotify labels pull` (#158): the server's review labels merged into
## this machine's file by post id, the later decision winning, every other
## line kept byte for byte; the server read over ssh (a fake ssh on PATH
## here, running the command in a temporary "server" home).

import std/[unittest, os, strutils, options]
import telenotify/labels

let dir = getTempDir() / "tn-labels-test"
removeDir(dir)
createDir(dir)
# never the owner's real corpus: a home of our own
putEnv("HOME", dir / "home")
delEnv("TELENOTIFY_LABELS")
createDir(dir / "home")

proc label(id: string, at: int, label = "TRUE", text = "t"): string =
  "{\"id\": \"" & id & "\", \"text\": \"" & text & "\", \"label\": \"" & label &
    "\", \"source\": \"review\", \"at\": " & $at & "}"

suite "merge":
  test "a post new here is added at the end; the lines here stay as they are":
    var c: PullCounts
    let local = label("-1:1", 5) & "\nnot json\n\xff\xfe broken\n{\"id\": 7, \"text\": \"corpus\", \"label\": \"FALSE\"}\n"
    let lines = merge(local, label("-1:2", 3) & "\n", c)
    check lines == @[label("-1:1", 5), "not json", "\xff\xfe broken",
                     "{\"id\": 7, \"text\": \"corpus\", \"label\": \"FALSE\"}", label("-1:2", 3)]
    check c == PullCounts(added: 1)

  test "a later decision on the server replaces the one here":
    var c: PullCounts
    let lines = merge(label("-1:1", 5) & "\n" & label("-1:9", 1) & "\n",
                      label("-1:1", 8, "FALSE") & "\n", c)
    check lines == @[label("-1:9", 1), label("-1:1", 8, "FALSE")]
    check c == PullCounts(newer: 1)

  test "an older or equal decision on the server is left out":
    var c: PullCounts
    let local = label("-1:1", 5) & "\n" & label("-1:2", 5) & "\n"
    let lines = merge(local, label("-1:1", 4, "FALSE") & "\n" & label("-1:2", 5, "FALSE") & "\n", c)
    check lines == @[label("-1:1", 5), label("-1:2", 5)]
    check c == PullCounts(kept: 2)

  test "server lines that aren't labels are skipped and counted":
    var c: PullCounts
    let remote = "not json\n\xff\xfe\n{\"text\": \"no id\", \"label\": \"TRUE\"}\n" &
                 "{\"id\": \"-1:3\", \"text\": \"no label\"}\n[1, 2]\n\n" & label("-1:4", 1) & "\n"
    check merge("", remote, c) == @[label("-1:4", 1)]
    check c == PullCounts(added: 1, skipped: 5)

  test "the server's latest line per post is the one taken":
    var c: PullCounts
    check merge("", label("-1:1", 2) & "\n" & label("-1:1", 9, "FALSE") & "\n" & label("-1:1", 3) & "\n", c) ==
      @[label("-1:1", 9, "FALSE")]

  test "ids are read as the screen reads them":
    check lineId("{\"id\": 12}") == some("12")
    check lineId("{\"id\": \"-1:2\"}") == some("-1:2")
    check lineId("{\"id\": true}") == some("True")
    check lineId("\xff{\"id\": 1}").isNone
    check lineId("{\"id\": \"-1:\xff\"}").isNone   # JSON, but not UTF-8: Python can't read it
    check lineId("{\"text\": 1}").isNone

suite "pull over ssh":
  let fakes = dir / "fakes"
  let server = dir / "server-home"
  let argsLog = dir / "ssh-args.log"
  createDir(fakes)
  createDir(server)
  # ssh [options] TARGET CMD: record all but CMD, run CMD in the "server"'s home
  writeFile(fakes / "ssh", "#!/bin/sh\n" &
    "for a; do cmd=$a; done\n" &
    "i=0; for a; do i=$((i+1)); [ $i -lt $# ] && printf '%s\\n' \"$a\" >> \"" & argsLog & "\"; done\n" &
    "if [ -n \"${FAKE_SSH_FAIL:-}\" ]; then echo 'ssh: connect to host x port 22: Connection refused' >&2; exit 255; fi\n" &
    "exec env HOME=\"" & server & "\" sh -c \"$cmd\"\n")
  setFilePermissions(fakes / "ssh", {fpUserRead, fpUserWrite, fpUserExec})
  putEnv("PATH", fakes & ":" & getEnv("PATH"))
  let here = dir / "home" / ".local" / "share" / "tele-notify-corpus" / "review-labels.jsonl"

  setup:
    removeFile(argsLog)
    removeDir(server / ".local")
    removeDir(dir / "home" / ".local")
    delEnv("FAKE_SSH_FAIL")

  test "the server's labels land in the laptop's file, made private":
    createDir(server / ".local/share/tele-notify-corpus")
    writeFile(server / remoteFile, label("-1:1", 5) & "\n" & label("-1:2", 6, "FALSE") & "\n")
    check cmdLabels(@["pull", "telenotify@example.invalid", "-i", "key", "-o", "IdentitiesOnly=yes"]) == 0
    check readFile(here) == label("-1:1", 5) & "\n" & label("-1:2", 6, "FALSE") & "\n"
    check getFilePermissions(here.parentDir) == {fpUserRead, fpUserWrite, fpUserExec}
    check getFilePermissions(here) == {fpUserRead, fpUserWrite}
    # the options before the target, as push-to-server.sh passes them
    check readFile(argsLog).splitLines()[0 .. 4] == @["-i", "key", "-o", "IdentitiesOnly=yes",
                                                     "telenotify@example.invalid"]

  test "a server with no labels yet changes nothing here":
    check cmdLabels(@["pull", "telenotify@example.invalid"]) == 0
    check not dirExists(here.parentDir)

  test "a failing ssh is an error and changes nothing":
    createDir(here.parentDir)
    writeFile(here, "mine\n")
    putEnv("FAKE_SSH_FAIL", "1")
    check cmdLabels(@["pull", "telenotify@example.invalid"]) == 1
    check readFile(here) == "mine\n"

  test "TELENOTIFY_LABELS names the file here, as for the screen":
    createDir(server / ".local/share/tele-notify-corpus")
    writeFile(server / remoteFile, label("-1:1", 5) & "\n")
    putEnv("TELENOTIFY_LABELS", dir / "elsewhere" / "labels.jsonl")
    defer: delEnv("TELENOTIFY_LABELS")
    check cmdLabels(@["pull", "telenotify@example.invalid"]) == 0
    check readFile(dir / "elsewhere" / "labels.jsonl") == label("-1:1", 5) & "\n"
    check not fileExists(here)

  test "without a target it says how to use it":
    check cmdLabels(@["pull"]) == 2
    check cmdLabels(@["push", "x@y"]) == 2
    check cmdLabels(@["pull", "-i"]) == 2

removeDir(dir)
