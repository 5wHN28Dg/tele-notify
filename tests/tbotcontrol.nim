## Managing tele-notify from the notification bot's chat (#160), against a
## fake Bot API: no network, no real bot.

import std/[unittest, asyncdispatch, json, os, strutils, uri, times, tables]
import telenotify/[botcontrol, state, config, notify, fetch, labels, listener]
import db_connector/db_sqlite

const owner = 42'i64

editGapMs = 0   # no pacing between edits here; "failed edits are spaced too" tests it

type FakeApi = ref object
  calls: seq[(string, Table[string, string])]   # method, parameters
  updates: seq[JsonNode]                         # every update, by update_id
  polls: seq[Fetched]                            # answers to give getUpdates first
  menuFails: bool                                # setMyCommands answers 400
  onEdit: proc () {.closure, gcsafe.}            # called at each editMessageText
  editFails: Fetched                             # when its status isn't 0: every edit's answer

proc params(url: string): Table[string, string] =
  for (k, v) in decodeQuery(parseUri(url).query): result[k] = v

proc fetcher(f: FakeApi): Fetcher =
  result = proc (url: string): Future[Fetched] {.async, closure, gcsafe.} =
    {.cast(gcsafe).}:
      let meth = parseUri(url).path.split('/')[^1]
      let p = params(url)
      f.calls.add (meth, p)
      if meth == "getUpdates":
        await sleepAsync(2)        # a real wait, so a running loop lets others in
        if f.polls.len > 0:
          let r = f.polls[0]
          f.polls.delete 0
          return r
        # like Telegram: an offset confirms (deletes) every update below it;
        # the unconfirmed ones from `offset` on are given (all of them without one)
        # (updates that come later keep whatever number Telegram gives them)
        let off = parseBiggestInt(p.getOrDefault("offset", "0"))
        var left: seq[JsonNode]
        for u in f.updates:
          if u["update_id"].getBiggestInt >= off: left.add u
        f.updates = left
        var list = newJArray()
        for u in left: list.add u
        return Fetched(ok: true, status: 200, body: $(%*{"ok": true, "result": list}))
      if meth == "setMyCommands" and f.menuFails:
        return Fetched(ok: false, status: 400, error: "HTTP 400", body: """{"ok":false,"description":"Bad Request"}""")
      if meth == "editMessageText" and f.onEdit != nil: f.onEdit()
      if meth == "editMessageText" and f.editFails.status != 0: return f.editFails
      return Fetched(ok: true, status: 200, body: """{"ok":true,"result":true}""")

proc named(f: FakeApi, meth: string): seq[Table[string, string]] =
  for (m, p) in f.calls:
    if m == meth: result.add p

var n = 0
type Rig = object
  f: FakeApi
  c: Controller
  cfg: Config
  st: State
  clock: ref int64
  mono: ref int64            # the controller's monotonic clock, ms: moved only by the tests
  labelsFile: string
  lines: ref seq[string]
  dir: string

proc rig(dryRun = false, undoSeconds = 30, ownerKnown = true): Rig =
  inc n
  result.dir = getTempDir() / ("tn-botcontrol-" & $n)
  removeDir(result.dir)
  createDir(result.dir)
  # never the real corpus, whatever a test forgets
  putEnv("TELENOTIFY_LABELS", result.dir / "env-labels.jsonl")
  var j = parseFile(currentSourcePath.parentDir / "keywords.json")
  j["notify_bot_token"] = %"123:SECRET"
  j["undo_seconds"] = %undoSeconds
  let cfg = parseConfig(j)
  result.cfg = cfg
  result.st = openState(result.dir / "state.sqlite3")
  if ownerKnown: result.st.setMeta(chatIdKey, $owner)
  result.f = FakeApi()
  let lines = new seq[string]
  result.lines = lines
  let log = proc (line: string) {.closure, gcsafe.} =
    {.cast(gcsafe).}: lines[].add line
  result.c = newController("123:SECRET", result.st, cfg, dryRun, result.f.fetcher, result.f.fetcher, log)
  let clock = new int64      # seconds added to the real time (the state keeps the real time)
  result.clock = clock
  result.c.now = proc (): int64 {.closure, gcsafe.} =
    {.cast(gcsafe).}: getTime().toUnix + clock[]
  let mono = new int64
  result.mono = mono
  result.c.mono = proc (): int64 {.closure, gcsafe.} =
    {.cast(gcsafe).}: mono[]
  result.labelsFile = result.dir / "labels.jsonl"
  result.c.labelsFile = result.labelsFile
  result.c.version = "v9.9.9-test"

proc review(r: Rig, msg: int64, text = "مطلوب مهندس كهرباء", role = "مهندس كهرباء"): int64 =
  r.st.addReview(-1, msg, "قناة الوظائف", text, "no level", role, "https://t.me/c/1/" & $msg)
  r.st.reviewIdFor(-1, msg)

var updateId = 0
proc pressData(r: Rig, data: string, fromId = owner, chat = owner, message = 100'i64) =
  inc updateId
  waitFor r.c.handleUpdate(%*{"update_id": updateId, "callback_query": {
    "id": "q" & $updateId, "from": {"id": fromId}, "data": data,
    "message": {"message_id": message, "chat": {"id": chat}}}})

proc press(r: Rig, action: string, id: int64, fromId = owner, chat = owner) =
  r.pressData(action & ":" & $id & ":" & r.c.buttonToken(id), fromId, chat)

proc say(r: Rig, text: string, fromId = owner, chat = owner) =
  inc updateId
  waitFor r.c.handleUpdate(%*{"update_id": updateId, "message": {
    "message_id": 5, "from": {"id": fromId}, "chat": {"id": chat}, "text": text}})

proc lastAnswer(r: Rig): string =
  let a = r.f.named("answerCallbackQuery")
  if a.len > 0: a[^1]["text"] else: ""

proc lastEdit(r: Rig): Table[string, string] =
  let e = r.f.named("editMessageText")
  if e.len > 0: e[^1] else: initTable[string, string]()

proc lastReply(r: Rig): string =
  let s = r.f.named("sendMessage")
  if s.len > 0: s[^1]["text"] else: ""

proc at(r: Rig): int64 = r.c.now()

let okey = offsetKeyFor("123:SECRET")

proc status(r: Rig, id: int64): string = r.st.reviewById(id).review.status

proc labelLines(r: Rig): seq[string] =
  if fileExists(r.labelsFile):
    for l in readFile(r.labelsFile).splitLines:
      if l != "": result.add l

suite "bot control: only you (#160)":
  test "a stranger's message or button press does nothing, and only a count is logged":
    let r = rig()
    let id = r.review(1)
    r.say("/status secret words", fromId = 7, chat = 7)
    r.press("s", id, fromId = 7, chat = 7)
    r.press("d", id, fromId = 7, chat = owner)     # someone else's press in your chat
    r.say("/status", fromId = owner, chat = -100)  # you, but in a group
    check r.f.calls.len == 0                       # no answer, no edit, no reply
    check r.status(id) == "pending"
    check r.c.ignored == 4
    for l in r.lines[]: check "secret" notin l
    check r.lines[].len == 3                       # at 1, 2 and 4
    check "ignored 4" in r.lines[^1]

  test "before your user id is known, everyone is ignored":
    let r = rig(ownerKnown = false)
    let id = r.review(1)
    r.press("s", id)
    r.say("/status")
    # an update with no sender and no chat at all
    waitFor r.c.handleUpdate(%*{"update_id": 1, "message": {"message_id": 1, "text": "/status"}})
    check r.f.calls.len == 0 and r.status(id) == "pending" and r.c.ignored == 3

suite "bot control: review buttons (#160)":
  test "Send approves it with the undo window, labels it, and offers Undo":
    let r = rig()
    let id = r.review(1)
    r.st.setMeta("last_alive", $r.at)
    r.st.setMeta("connection", "ready")
    r.st.setMeta("sending_ready", "1")
    r.press("s", id)
    let rv = r.st.reviewById(id).review
    check rv.status == "to_send" and rv.sendAfter == rv.decidedAt + 30
    check r.lastAnswer == "Approved"
    let e = r.lastEdit
    check e["chat_id"] == $owner and e["message_id"] == "100"
    check "🔎 For review: ⁨مهندس كهرباء⁩" in e["text"]
    check "Approved: it goes to your channel in 30 s." in e["text"]
    check "Undo below takes it back until the bot starts sending it." in e["text"]
    check ("us:" & $id & ":" & r.c.buttonToken(id)) in e["reply_markup"]
    check "Send" notin e["reply_markup"]
    let ls = r.labelLines
    check ls.len == 1
    let j = parseJson(ls[0])
    check j["id"].getStr == "-1:1" and j["label"].getStr == "TRUE" and j["source"].getStr == "review"
    check j["text"].getStr == "مطلوب مهندس كهرباء"
    check r.c.openUndos == 1

  test "Match keeps it as a match, never sent, labelled TRUE":
    let r = rig()
    let id = r.review(1)
    r.press("m", id)
    check r.status(id) == "kept"
    check r.lastAnswer == "Kept as a match, not sent"
    check "Kept as a match, not sent." in r.lastEdit["text"]
    check ("um:" & $id & ":") in r.lastEdit["reply_markup"]
    check parseJson(r.labelLines[0])["label"].getStr == "TRUE"

  test "Discard discards it, labelled FALSE":
    let r = rig()
    let id = r.review(1)
    r.press("d", id)
    check r.status(id) == "discarded"
    check r.lastAnswer == "Discarded"
    check "Discarded." in r.lastEdit["text"]
    check parseJson(r.labelLines[0])["label"].getStr == "FALSE"

  test "Undo inside the window puts it back, removes the label, and brings the buttons back":
    let r = rig()
    let id = r.review(1)
    let other = r.review(2)
    r.press("d", other)                     # another post's label stays
    r.press("s", id)
    check r.labelLines.len == 2
    r.clock[] += 29
    r.press("us", id)
    let rv = r.st.reviewById(id).review
    check rv.status == "pending" and rv.sendAfter == 0 and rv.decidedAt == 0
    check r.lastAnswer == "Back in the review queue"
    check r.labelLines.len == 1 and "-1:2" in r.labelLines[0]
    let e = r.lastEdit
    check e["text"].endsWith(buttonsHint)
    for a in ["s:", "m:", "d:"]: check (a & $id & ":") in e["reply_markup"]
    check r.c.openUndos == 1                # only the other post's Undo is still up
    r.press("s", id)                        # and it can be decided again
    check r.status(id) == "to_send"

  test "Undo works as long as the screen's does: an approval until the bot claims it, a discard any time":
    let r = rig()
    let id = r.review(1)
    let d = r.review(2)
    r.press("s", id)
    r.press("d", d)
    r.clock[] += 31                         # past send_after, but no bot has claimed it
    waitFor r.c.tick()
    check "it goes to your channel now" in r.lastEdit["text"]
    check ("us:" & $id & ":") in r.lastEdit["reply_markup"]       # Undo still there
    r.press("us", id)
    check r.status(id) == "pending" and r.lastAnswer == "Back in the review queue"
    r.clock[] += 3 * 86400
    r.press("ud", d)
    check r.status(d) == "pending" and r.lastAnswer == "Back in the review queue"
    check r.labelLines.len == 0

  test "a match or a discard keeps its Undo button; the text says what it does":
    let r = rig()
    let d = r.review(1)
    r.press("d", d)
    check "Undo below puts it back in the review queue." in r.lastEdit["text"]
    check "History" notin r.lastEdit["text"]
    r.clock[] += 2 * 86400
    waitFor r.c.tick()                      # followed for an hour only: no edit takes it away
    check ("ud:" & $d & ":") in r.lastEdit["reply_markup"] and r.c.openUndos == 0

  test "undo_seconds is read from config.json at each decision, as the screen does":
    let r = rig()
    let cfgFile = r.dir / "config.json"
    r.c.configPath = cfgFile
    writeFile(cfgFile, """{"undo_seconds": 5}""")
    let a = r.review(1)
    r.press("s", a)
    var rv = r.st.reviewById(a).review
    check rv.sendAfter == rv.decidedAt + 5
    for bad in ["""{"undo_seconds": "x"}""", """{"undo_seconds": 601}""", """{}""", "not json"]:
      writeFile(cfgFile, bad)
      check r.c.undoSeconds() == 30
    writeFile(cfgFile, """{"undo_seconds": 0}""")
    check r.c.undoSeconds() == 0
    removeFile(cfgFile)
    check r.c.undoSeconds() == 30
    r.c.configPath = ""
    check r.c.undoSeconds() == 30           # the config the bot started with

  test "Undo once the bot is sending it is too late":
    let r = rig()
    let id = r.review(1)
    r.press("s", id)
    check r.st.claimReview(id, r.at + 31)
    r.press("us", id)
    check r.status(id) == "sending" and r.lastAnswer.startsWith("Too late to undo")

  test "Undo of a decision changed elsewhere doesn't undo the other one":
    let r = rig()
    let id = r.review(1)
    r.press("s", id)
    check r.st.undoReview(id, "to_send")               # the screen undid it ...
    check r.st.decideReview(id, "discarded")          # ... and discarded it
    r.press("us", id)
    check r.status(id) == "discarded" and r.lastAnswer == "Can't undo: it is now discarded"

  test "undoReview only undoes the decision it names, and never a post being sent (the screen's rule)":
    let r = rig()
    let id = r.review(1)
    check r.st.decideReview(id, "discarded")
    check not r.st.undoReview(id, "to_send") and r.status(id) == "discarded"
    check not r.st.undoReview(id, "sent") and r.status(id) == "discarded"
    check r.st.undoReview(id, "discarded") and r.status(id) == "pending"
    check r.st.decideReview(id, "to_send", undoSeconds = 0)
    check r.st.claimReview(id)
    check not r.st.undoReview(id, "to_send") and r.status(id) == "sending"

  test "a second press is answered \"already decided\" and changes nothing":
    let r = rig()
    let id = r.review(1)
    r.press("s", id)
    let first = r.st.reviewById(id).review
    r.clock[] += 5
    r.press("s", id)
    check r.lastAnswer == "Already decided: it is approved, waiting to be sent"
    r.press("d", id)
    check r.lastAnswer == "Already decided: it is approved, waiting to be sent"
    let now = r.st.reviewById(id).review
    check now.status == "to_send" and now.sendAfter == first.sendAfter and now.decidedAt == first.decidedAt
    check r.labelLines.len == 1 and parseJson(r.labelLines[0])["label"].getStr == "TRUE"

  test "a press on a post decided elsewhere says so and shows what it is":
    let r = rig()
    let id = r.review(1)
    check r.st.decideReview(id, "discarded")          # telenotify review or the screen
    r.press("s", id)
    check r.status(id) == "discarded"
    check r.lastAnswer == "Already decided: it is discarded"
    check "Discarded." in r.lastEdit["text"]
    check r.labelLines.len == 0

  test "made-up button data can't act on any review":
    let r = rig()
    let id = r.review(1)
    let other = r.review(2)
    discard r.c.buttonToken(id)
    r.pressData("s:" & $other & ":" & r.c.buttonToken(id))     # this token, another row
    check r.status(other) == "pending" and r.lastAnswer == noLongerWorks
    r.pressData("s:" & $id & ":000000000000")
    r.pressData("s:" & $id)
    r.pressData("x:" & $id & ":" & r.c.buttonToken(id))
    r.pressData("s:0" & $id & ":" & r.c.buttonToken(id))
    r.pressData("")
    check r.status(id) == "pending" and r.f.named("answerCallbackQuery").len == 6
    check r.f.named("editMessageText").len == 0
    check r.st.getMeta(buttonKeyPrefix & "999") == ""
    r.pressData("s:999:abcdefabcdef")                           # no token was ever made for it
    check r.lastAnswer == noLongerWorks

  test "button data is small: each fits Telegram's 64 bytes":
    let r = rig()
    let id = r.review(1)
    let kb = parseJson(r.c.reviewKeyboard(id))
    for b in kb["inline_keyboard"][0]:
      check b["callback_data"].getStr.len <= 64
    check kb["inline_keyboard"][0].len == 3
    check kb["inline_keyboard"][0][0]["text"].getStr == "Send"
    check kb["inline_keyboard"][0][2]["text"].getStr == "Discard"   # furthest from Send
    check r.c.buttonToken(id) == r.c.buttonToken(id)                 # kept
    check r.c.buttonToken(id) != r.c.buttonToken(r.review(2))
    check parsePress("us:12:abcdef012345").ok and not parsePress("su:12:abcdef012345").ok
    check not parsePress("s:-1:abcdef012345").ok and not parsePress("s:1:abcdef01234g").ok

  test "dry run: Send records the approval, never sent, as telenotify review does":
    let r = rig(dryRun = true)
    let id = r.review(1)
    r.press("s", id)
    let rv = r.st.reviewById(id).review
    check rv.status == "to_send" and rv.sendAfter == rv.decidedAt + 30
    check r.lastAnswer == "Approved (dry run: never sent)"
    check "Approved (dry run: recorded, never sent)." in r.lastEdit["text"]
    check "goes to your channel" notin r.lastEdit["text"]
    r.clock[] += 31
    waitFor r.c.tick()
    check "Approved (dry run: recorded, never sent)." in r.lastEdit["text"]

  test "undo_seconds 0: no Undo, sent right away":
    let r = rig(undoSeconds = 0)
    let id = r.review(1)
    r.press("s", id)
    check r.status(id) == "to_send" and ("us:" & $id & ":") in r.lastEdit["reply_markup"]
    check "undo_seconds is 0" in r.lastEdit["text"]

  test "a followed message is edited when its window closes and when the bot claims the post":
    let r = rig()
    let a = r.review(1)
    let b = r.review(2)
    r.press("s", a)
    r.press("m", b)
    let edits = r.f.named("editMessageText").len
    r.clock[] += 31
    waitFor r.c.tick()
    check r.f.named("editMessageText").len == edits + 1      # a's "goes now", once
    check "it goes to your channel now" in r.lastEdit["text"]
    waitFor r.c.tick()
    check r.f.named("editMessageText").len == edits + 1
    check r.st.claimReview(a, r.at)
    waitFor r.c.tick()
    check r.f.named("editMessageText").len == edits + 2
    check "being sent to your channel now" in r.lastEdit["text"] and not r.lastEdit.hasKey("reply_markup")
    check r.c.openUndos == 2                                  # a until it settles, and b
    check r.st.decideReview(a, "sent", fromStatus = "sending")
    waitFor r.c.tick()
    check r.f.named("editMessageText").len == edits + 3
    check "Sent to your channel." in r.lastEdit["text"] and not r.lastEdit.hasKey("reply_markup")
    check r.c.openUndos == 1                                  # b, still followed
    check r.st.getMeta(openKeyPrefix & $a) == "" and r.st.getMeta(openKeyPrefix & $b) != ""

  test "each followed row is read again just before its edit":
    let r = rig()
    let a = r.review(1)
    let b = r.review(2)
    r.press("s", a)
    r.press("s", b)
    check r.st.claimReview(a, r.at + 31)                      # the bot sends a ...
    check r.st.undoReview(b, "to_send")                       # ... and the screen undoes b
    var once = false
    r.f.onEdit = proc () {.closure, gcsafe.} =
      {.cast(gcsafe).}:
        if not once:
          once = true
          discard r.st.decideReview(b, "discarded")          # b is decided again meanwhile
    waitFor r.c.tick()
    let e = r.f.named("editMessageText")
    check ("ud:" & $b & ":") in e[^1]["reply_markup"]         # what b is now, not the stale "pending"

  test "after a restart, the followed messages are brought up to date":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)                      # sent while the bot was stopped
    check r.st.decideReview(a, "sent", fromStatus = "sending")
    let again = newController("123:SECRET", r.st, r.cfg, false, r.f.fetcher, r.f.fetcher,
                              proc (line: string) {.closure, gcsafe.} = discard)
    let edits = r.f.named("editMessageText").len
    asyncCheck again.run()
    let t0 = epochTime()
    while r.f.named("editMessageText").len == edits and epochTime() - t0 < 5: poll(20)
    again.stop[] = true
    waitFor again.finish()
    for _ in 0 .. 50:
      try: poll(20)
      except ValueError: break       # nothing left to wait for
    check r.f.named("editMessageText").len > edits
    check "Sent to your channel." in r.lastEdit["text"] and not r.lastEdit.hasKey("reply_markup")
    check r.lastEdit["message_id"] == "100"

  test "the bot still starting: the approval says when it goes":
    let r = rig()
    let id = r.review(1)
    r.press("s", id)                                     # no heartbeat: not sending yet
    check "the bot is still starting" in r.lastEdit["text"]

suite "bot control: commands (#160)":
  test "/status: running and connected, the mode, the version, what's waiting, the last alert":
    let r = rig()
    discard r.review(1)
    discard r.review(2)
    let s = r.review(3)
    check r.st.decideReview(s, "to_send")
    r.st.setMeta("connection", "ready")
    r.st.setMeta("sending_ready", "1")
    r.say("/status")
    var t = r.lastReply
    check t.startsWith("tele-notify: running, connected to Telegram")
    check "Mode: real (matches go to your channel)" in t
    check "Version: v9.9.9-test" in t
    check "Waiting for review: 2 (and 1 approved, waiting to be sent)" in t
    check "Last alert: none" in t
    check r.f.named("sendMessage")[^1]["chat_id"] == $owner
    r.st.addAlert("لا يمكن قراءة قناة الوظائف")
    r.st.setMeta("connection", "waitingfornetwork")
    r.say("/status@my_bot")
    t = r.lastReply
    check "running, waiting for the network" in t
    check "Last alert, " in t and "⁨لا يمكن قراءة قناة الوظائف⁩" in t
    let d = rig(dryRun = true)
    d.st.setMeta("connection", "ready")
    d.say("/STATUS")
    check "Mode: dry run (nothing is sent to your channel)" in d.lastReply
    check "backlog" notin d.lastReply
    r.st.setMeta("connection", "ready")
    r.st.setMeta("sending_ready", "0")
    r.say("/status")
    check "still reading the backlog" in r.lastReply

  test "/stats: today and the last 7 days, the counts of telenotify stats":
    let r = rig()
    r.st.markProcessed(-1, 1, "قناة الوظائف", "publish", "", "", "forwarded")
    r.st.markProcessed(-1, 2, "قناة الوظائف", "review", "", "", "queued for review")
    r.st.markProcessed(-2, 3, "Jobs", "reject", "", "", "rejected")
    r.st.markProcessed(-2, 4, "Jobs", "reject", "", "", "rejected")
    r.st.markProcessed(-2, 5, "Old", "publish", "", "", "forwarded")
    let db = open(r.dir / "state.sqlite3", "", "", "")
    db.exec(sql"UPDATE processed SET at = ? WHERE msg_id = 4", r.at - 3 * 86400)
    db.exec(sql"UPDATE processed SET at = ? WHERE msg_id = 5", r.at - 9 * 86400)
    db.close()
    discard r.review(2)
    r.say("/stats")
    let t = r.lastReply
    check "Today (since midnight): 1 publish, 1 review, 1 reject; 1 forwarded" in t
    check "Last 7 days: 1 publish, 1 review, 2 reject; 1 forwarded" in t
    check "Waiting for review: 1" in t
    check "• ⁨قناة الوظائف⁩: 1 publish, 1 review, 0 reject; 1 forwarded" in t
    check "• ⁨Jobs⁩: 0 publish, 0 review, 2 reject; 0 forwarded" in t
    check "Old" notin t
    let d = rig(dryRun = true)
    d.say("/stats")
    check "dry run" in d.lastReply and "Last 7 days: 0 publish" in d.lastReply

  test "/stats names at most 10 chats":
    let r = rig()
    for i in 1 .. 12: r.st.markProcessed(-i.int64, 1, "chat" & $i, "reject", "", "", "rejected")
    r.say("/stats")
    check "… and 2 more (telenotify stats lists them all)" in r.lastReply

  test "/help, /start and anything else answer":
    let r = rig()
    r.say("/help")
    check "/status" in r.lastReply and "/stats" in r.lastReply and "Undo takes it back" in r.lastReply
    check "\"bot_control\": false" in r.lastReply
    r.say("/start")
    check "/status" in r.lastReply
    r.say("hello")
    check r.lastReply == "I only know /status, /stats and /help."
    r.say("")
    check r.f.named("sendMessage").len == 4

  test "a chat title can't bring its own direction or line breaks into /stats (MSG2)":
    let r = rig()
    r.st.markProcessed(-1, 1, "evil⁩‮\nline", "reject", "", "", "rejected")
    r.say("/stats")
    check "evil line" in r.lastReply and "‮" notin r.lastReply

suite "bot control: polling (#160)":
  test "the offset is kept across a restart: an update isn't handled twice":
    let r = rig()
    r.f.updates.add %*{"update_id": 500, "message": {"message_id": 1, "from": {"id": owner},
                                                     "chat": {"id": owner}, "text": "/help"}}
    r.f.updates.add %*{"update_id": 501, "message": {"message_id": 2, "from": {"id": owner},
                                                     "chat": {"id": owner}, "text": "/stats"}}
    check waitFor(r.c.pollOnce()) == 0
    check r.f.named("sendMessage").len == 2
    check r.st.getMeta(okey) == "502"
    let p = r.f.named("getUpdates")[0]
    check not p.hasKey("offset") and p["timeout"] == "0" and "callback_query" in p["allowed_updates"]
    # a restart: a new controller on the same state file
    let again = newController("123:SECRET", r.st, r.cfg, false, r.f.fetcher, r.f.fetcher,
                              proc (line: string) {.closure, gcsafe.} = discard)
    check waitFor(again.pollOnce()) == 0          # sees 500 and 501 again, unconfirmed: skipped
    check r.f.named("sendMessage").len == 2
    check waitFor(again.pollOnce()) == 0
    let q = r.f.named("getUpdates")[^1]
    check q["offset"] == "502" and q["timeout"] == "25"
    check r.f.named("sendMessage").len == 2

  test "the offset is saved before each update is handled":
    let r = rig()
    r.f.updates.add %*{"update_id": 7, "message": {"message_id": 1, "from": {"id": owner},
                                                   "chat": {"id": owner}, "text": "/help"}}
    r.f.updates.add %*{"update_id": 8, "edited_message": {"message_id": 1}}   # not ours: skipped
    discard waitFor r.c.pollOnce()
    check r.st.getMeta(okey) == "9"

  test "a failed poll backs off 1 s, 2 s, 4 s ... up to 60 s, said once, and starts over once it works":
    let r = rig()
    for i in 1 .. 9: r.f.polls.add Fetched(ok: false, status: 502, error: "HTTP 502")
    var waits: seq[int]
    for i in 1 .. 9: waits.add waitFor(r.c.pollOnce())
    check waits == @[1000, 2000, 4000, 8000, 16000, 32000, 60000, 60000, 60000]
    check r.lines[].len == 1 and "could not read your bot's chat" in r.lines[0] and "SECRET" notin r.lines[0]
    check waitFor(r.c.pollOnce()) == 0
    check r.lines[].len == 2 and "reading your bot's chat again" in r.lines[1]
    r.f.polls.add Fetched(ok: false, status: 0, error: "timed out after 35 s")
    check waitFor(r.c.pollOnce()) == 1000

  test "a 429 waits for retry_after; a 409 says another program reads the updates":
    let r = rig()
    r.f.polls.add Fetched(ok: false, status: 429, error: "HTTP 429",
                          body: """{"ok":false,"description":"Too Many Requests","parameters":{"retry_after":7}}""")
    check waitFor(r.c.pollOnce()) == 7000
    let q = rig()
    q.f.polls.add Fetched(ok: false, status: 409, error: "HTTP 409",
                          body: """{"ok":false,"description":"Conflict: terminated by other getUpdates request"}""")
    check waitFor(q.c.pollOnce()) == 1000
    check "another program reads this bot's updates" in q.lines[0]
    let b = rig()
    b.f.polls.add Fetched(ok: true, status: 200, body: "not json")
    check waitFor(b.c.pollOnce()) == 1000

  test "the command menu is set once, for your chat only":
    let r = rig()
    discard waitFor r.c.pollOnce()
    discard waitFor r.c.pollOnce()
    let m = r.f.named("setMyCommands")
    check m.len == 1
    check parseJson(m[0]["scope"]) == %*{"type": "chat", "chat_id": owner}
    let names = parseJson(m[0]["commands"])
    check names.len == 3 and names[0]["command"].getStr == "status"

  test "a stop while a poll waits leaves its updates for the next start":
    let r = rig()
    r.f.updates.add %*{"update_id": 3, "message": {"message_id": 1, "from": {"id": owner},
                                                   "chat": {"id": owner}, "text": "/help"}}
    r.c.stop[] = true
    check waitFor(r.c.pollOnce()) == 0
    check r.st.getMeta(okey) == "" and r.f.named("sendMessage").len == 0

  test "old button tokens are cleared, current ones kept":
    let r = rig()
    let a = r.review(1)
    let b = r.review(2)
    let c = r.review(3)
    for id in [a, b, c]: discard r.c.buttonToken(id)
    check r.st.decideReview(b, "to_send", undoSeconds = 0)
    check r.st.claimReview(b) and r.st.decideReview(b, "sent", fromStatus = "sending")
    check r.st.decideReview(c, "discarded")
    r.st.setMeta(buttonKeyPrefix & "777", "abcdefabcdef")    # its review is gone
    r.clock[] += 8 * 86400
    let db = open(r.dir / "state.sqlite3", "", "", "")
    db.exec(sql"UPDATE reviews SET decided_at = ? WHERE id = ?", r.at - 8 * 86400, c)
    db.close()
    r.c.pruneTokens()
    check r.st.getMeta(buttonKeyPrefix & $a) != ""     # pending
    check r.st.getMeta(buttonKeyPrefix & $b) == ""     # sent 8 days ago
    check r.st.getMeta(buttonKeyPrefix & $c) != ""     # a discard 8 days old can still be undone
    check r.st.getMeta(buttonKeyPrefix & "777") == ""

suite "review rv166: the saved offset and the menu":
  test "a new notify_bot_token (another bot) doesn't inherit the old bot's offset":
    let r = rig()
    r.st.setMeta(okey, "900000001")          # left by the previous bot
    # the new bot's own update numbers, lower than the old bot's
    r.f.updates.add %*{"update_id": 12345, "message": {"message_id": 1, "from": {"id": owner},
                                                       "chat": {"id": owner}, "text": "/help"}}
    let other = newController("456:OTHERBOT", r.st, r.cfg, false, r.f.fetcher, r.f.fetcher,
                              proc (line: string) {.closure, gcsafe.} = discard)
    discard waitFor other.pollOnce()
    check r.f.named("sendMessage").len == 1
    check r.st.getMeta(offsetKeyFor("456:OTHERBOT")) == "12346" and r.st.getMeta(okey) == "900000001"

  test "the same bot, numbering again lower after a quiet week: the saved number is dropped, said once":
    let r = rig()
    r.st.setMeta(okey, "900000001")
    r.f.updates.add %*{"update_id": 12345, "message": {"message_id": 1, "from": {"id": owner},
                                                       "chat": {"id": owner}, "text": "/help"}}
    r.f.updates.add %*{"update_id": 12346, "message": {"message_id": 2, "from": {"id": owner},
                                                       "chat": {"id": owner}, "text": "/stats"}}
    discard waitFor r.c.pollOnce()
    check r.f.named("sendMessage").len == 2
    check r.st.getMeta(okey) == "12347"
    check r.lines[].len == 1 and "900000001 was ahead" in r.lines[0]
    discard waitFor r.c.pollOnce()
    check r.f.named("getUpdates")[^1]["offset"] == "12347" and r.lines[].len == 1

  test "after a restart, only updates from the saved number on are handled":
    let r = rig()
    r.st.setMeta(okey, "502")
    for id in [500, 501, 502]:
      r.f.updates.add %*{"update_id": id, "message": {"message_id": id, "from": {"id": owner},
                                                      "chat": {"id": owner}, "text": "/help"}}
    discard waitFor r.c.pollOnce()
    check r.f.named("sendMessage").len == 1 and r.st.getMeta(okey) == "503" and r.lines[].len == 0

  test "an empty answer to a poll with the offset clears it: a later numbering can't fall below it":
    let r = rig()
    r.f.updates.add %*{"update_id": 40, "message": {"message_id": 1, "from": {"id": owner},
                                                    "chat": {"id": owner}, "text": "/help"}}
    discard waitFor r.c.pollOnce()
    check r.st.getMeta(okey) == "41"
    discard waitFor r.c.pollOnce()               # confirms 40, nothing new
    check r.st.getMeta(okey) == ""
    r.f.updates.add %*{"update_id": 7, "message": {"message_id": 2, "from": {"id": owner},
                                                   "chat": {"id": owner}, "text": "/stats"}}
    discard waitFor r.c.pollOnce()               # no offset: a low new number still comes
    check not r.f.named("getUpdates")[^1].hasKey("offset")
    check r.f.named("sendMessage").len == 2

  test "an empty first poll with a saved number clears it":
    let r = rig()
    r.st.setMeta(okey, "900000001")
    discard waitFor r.c.pollOnce()
    check r.st.getMeta(okey) == ""

  test "a menu that can't be set is said once per failing streak":
    let r = rig()
    r.f.menuFails = true
    for i in 1 .. 3: discard waitFor r.c.pollOnce()
    check r.f.named("setMyCommands").len == 3
    check r.lines[].len == 1 and "could not set its command menu" in r.lines[0]
    r.f.menuFails = false
    discard waitFor r.c.pollOnce()
    check r.f.named("setMyCommands").len == 4 and r.lines[].len == 1
    discard waitFor r.c.pollOnce()
    check r.f.named("setMyCommands").len == 4                 # set: not asked again

suite "bot control: followed messages and odd updates (#166 adversarial review)":
  test "a send that fails after the message said \"being sent\" is shown again":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)
    waitFor r.c.tick()
    check "being sent to your channel now" in r.lastEdit["text"]
    r.st.reopenReview(a, "forward failed")          # the send failed: back in the queue
    check r.status(a) == "pending"
    let edits = r.f.named("editMessageText").len
    waitFor r.c.tick()
    check r.f.named("editMessageText").len == edits + 1
    check r.lastEdit.hasKey("reply_markup")

  test "a send that succeeds after \"being sent\" is shown as sent":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)
    waitFor r.c.tick()
    check r.st.decideReview(a, "sent", fromStatus = "sending")
    waitFor r.c.tick()
    check "Sent to your channel." in r.lastEdit["text"]

  test "a re-decision during tick's edit doesn't leave a stale duplicate follow":
    let r = rig()
    let a = r.review(1)
    let b = r.review(2)
    r.press("s", a)
    r.press("s", b)
    r.clock[] += 31
    var once = false
    r.f.onEdit = proc () {.closure, gcsafe.} =
      {.cast(gcsafe).}:
        if not once:
          once = true
          r.press("us", b)          # Undo b, then Send b again, while tick waits on a's edit
          r.press("s", b)
    waitFor r.c.tick()
    check r.c.openUndos == 2        # a and b, once each

  test "loadOpen never raises on a damaged row, and says so":
    let r = rig()
    r.st.setMeta(openKeyPrefix & "5", "1:2")
    var raised = false
    try: r.c.loadOpen()
    except CatchableError, Defect: raised = true
    check not raised
    check r.c.openUndos == 0 and r.st.getMeta(openKeyPrefix & "5") == ""
    check r.lines[].len == 1 and "damaged" in r.lines[0]

  test "owner only: odd update shapes are ignored":
    let r = rig()
    let id = r.review(1)
    let t = r.c.buttonToken(id)
    # inline message (no message), string ids, sender_chat, bot flag, forwarded
    waitFor r.c.handleUpdate(%*{"update_id": 1, "callback_query": {"id": "q", "from": {"id": owner},
      "inline_message_id": "x", "data": "s:" & $id & ":" & t}})
    waitFor r.c.handleUpdate(%*{"update_id": 2, "callback_query": {"id": "q", "from": {"id": $owner},
      "data": "s:" & $id & ":" & t, "message": {"message_id": 1, "chat": {"id": $owner}}}})
    waitFor r.c.handleUpdate(%*{"update_id": 3, "message": {"message_id": 1, "sender_chat": {"id": owner},
      "chat": {"id": owner}, "text": "/status"}})
    waitFor r.c.handleUpdate(%*{"update_id": 4, "message": {"message_id": 1, "from": {"id": 7, "is_bot": true},
      "chat": {"id": owner}, "text": "/status", "forward_from": {"id": owner}}})
    waitFor r.c.handleUpdate(%*{"update_id": 5, "callback_query": {"id": "q", "from": {"id": owner},
      "data": "s:" & $id & ":" & t, "message": {"message_id": 1, "chat": {"id": -owner}}}})
    check r.f.calls.len == 0 and r.status(id) == "pending"

  test "a restart in the middle of a 100-update batch: nothing lost or doubled":
    let r = rig()
    for i in 1 .. 150:
      r.f.updates.add %*{"update_id": 1000 + i, "message": {"message_id": i, "from": {"id": owner},
                                                     "chat": {"id": owner}, "text": "/help"}}
    # emulate limit=100 by answering the first poll with the first 100 only
    var first = newJArray()
    for i in 0 ..< 100: first.add r.f.updates[i]
    r.f.polls.add Fetched(ok: true, status: 200, body: $(%*{"ok": true, "result": first}))
    # stop after 60 handled
    let stopAt = 60
    let c = r.c
    let inner = r.f.fetcher
    let counting: Fetcher = proc (url: string): Future[Fetched] {.async, closure, gcsafe.} =
      {.cast(gcsafe).}:
        result = await inner(url)
        if "sendMessage" in url and r.f.named("sendMessage").len >= stopAt: c.stop[] = true
    let c1 = newController("123:SECRET", r.st, r.cfg, false, counting, counting,
                           proc (line: string) {.closure, gcsafe.} = discard)
    c1.stop = c.stop
    discard waitFor c1.pollOnce()
    check r.f.named("sendMessage").len == 60
    let c2 = newController("123:SECRET", r.st, r.cfg, false, r.f.fetcher, r.f.fetcher,
                           proc (line: string) {.closure, gcsafe.} = discard)
    var first2 = newJArray()
    for i in 0 ..< 100: first2.add r.f.updates[i]
    r.f.polls.add Fetched(ok: true, status: 200, body: $(%*{"ok": true, "result": first2}))
    discard waitFor c2.pollOnce()
    discard waitFor c2.pollOnce()
    check r.f.named("sendMessage").len == 150

  test "a post still being sent after the hour stays followed until it is sent":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)
    r.clock[] += 2 * 3600
    waitFor r.c.tick()
    check "being sent to your channel now" in r.lastEdit["text"] and r.c.openUndos == 1
    waitFor r.c.tick()
    check r.c.openUndos == 1
    check r.st.decideReview(a, "sent", fromStatus = "sending")
    waitFor r.c.tick()
    check "Sent to your channel." in r.lastEdit["text"] and r.c.openUndos == 0

  test "after a 429 on an edit, the followed messages wait for Telegram's retry_after":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)
    var fails = true
    let inner = r.f.fetcher
    let f429: Fetcher = proc (url: string): Future[Fetched] {.async, closure, gcsafe.} =
      {.cast(gcsafe).}:
        if "editMessageText" in url and fails:
          discard await inner(url)
          return Fetched(ok: false, status: 429, error: "HTTP 429",
                         body: """{"ok":false,"description":"Too Many Requests","parameters":{"retry_after":3}}""")
        return await inner(url)
    let c2 = newController("123:SECRET", r.st, r.cfg, false, f429, f429,
                           proc (line: string) {.closure, gcsafe.} = discard)
    c2.now = r.c.now
    c2.mono = r.c.mono
    c2.loadOpen()
    waitFor c2.tick()                                       # 429: wait 3 s
    fails = false
    let edits = r.f.named("editMessageText").len
    r.mono[] += 1000
    waitFor c2.tick()
    check r.f.named("editMessageText").len == edits        # still waiting
    check c2.openUndos == 1
    r.clock[] += 3600                                       # the wall clock doesn't count
    waitFor c2.tick()
    check r.f.named("editMessageText").len == edits
    r.mono[] += 2000
    waitFor c2.tick()
    check r.f.named("editMessageText").len == edits + 1
    check "being sent to your channel now" in r.lastEdit["text"]

  test "a press during the message's own edit takes the follow over":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    r.clock[] += 31
    var once = false
    r.f.onEdit = proc () {.closure, gcsafe.} =
      {.cast(gcsafe).}:
        if not once:
          once = true
          sleep(1100)               # the second decision lands in a later second than the first
          r.press("us", a)          # Undo, then Send again, while tick waits on this very edit
          r.press("s", a)
    let first = r.st.reviewById(a).review.decidedAt
    waitFor r.c.tick()
    check r.c.openUndos == 1
    let since = r.st.reviewById(a).review.decidedAt
    check since > first
    check r.st.getMeta(openKeyPrefix & $a).split(':')[3] == $since

suite "bot control: edits that fail (#166 blind review of 30865fd)":
  proc refused(status: int, description: string): Fetched =
    Fetched(ok: false, status: status, error: "HTTP " & $status,
            body: $(%*{"ok": false, "description": description}))

  test "an edit Telegram will never take ends the follow, also across a restart (the probe)":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)
    var edits = 0
    let inner = r.f.fetcher
    let gone: Fetcher = proc (url: string): Future[Fetched] {.async, closure, gcsafe.} =
      {.cast(gcsafe).}:
        if "editMessageText" in url:
          inc edits
          return refused(400, "Bad Request: message to edit not found")
        return await inner(url)
    let c2 = newController("123:SECRET", r.st, r.cfg, false, gone, gone,
                           proc (line: string) {.closure, gcsafe.} = discard)
    c2.now = r.c.now
    c2.loadOpen()
    for i in 1 .. 10:
      waitFor c2.tick()
      r.clock[] += 3600
    check r.st.decideReview(a, "sent", fromStatus = "sending")
    for i in 1 .. 10:
      waitFor c2.tick()
      r.clock[] += 86400
    check c2.openUndos == 0 and edits == 1
    check r.st.getMeta(openKeyPrefix & $a) == ""
    let c3 = newController("123:SECRET", r.st, r.cfg, false, gone, gone,
                           proc (line: string) {.closure, gcsafe.} = discard)
    c3.loadOpen()
    check c3.openUndos == 0

  test "403 (bot blocked) and \"message can't be edited\" end the follow; a 5xx is tried again":
    for answer in [refused(403, "Forbidden: bot was blocked by the user"),
                   refused(400, "Bad Request: message can't be edited"),
                   refused(401, "Unauthorized")]:
      let r = rig()
      let a = r.review(1)
      r.press("s", a)
      check r.st.claimReview(a, r.at + 31)
      r.f.editFails = answer
      waitFor r.c.tick()
      check r.c.openUndos == 0
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)
    r.f.editFails = refused(502, "Bad Gateway")
    waitFor r.c.tick()
    check r.c.openUndos == 1
    r.f.editFails = Fetched()
    waitFor r.c.tick()
    check "being sent to your channel now" in r.lastEdit["text"]

  test "an edit that keeps failing for now stops at the hour, unless the post is being sent":
    let r = rig()
    let d = r.review(1)
    r.press("d", d)
    check r.st.undoReview(d, "discarded")          # the screen: the message should show it
    r.f.editFails = refused(502, "Bad Gateway")
    let calls = r.f.named("editMessageText").len
    for i in 1 .. 4:
      waitFor r.c.tick()
      r.clock[] += 1800
    check r.c.openUndos == 0
    check r.f.named("editMessageText").len - calls == 3     # tried at 0, 30 and 60 min, not at 90
    let s = r.review(2)
    r.press("s", s)
    check r.st.claimReview(s, r.at + 31)
    for i in 1 .. 3:
      waitFor r.c.tick()
      r.clock[] += 3600
    check r.c.openUndos == 1                        # still being sent: still followed

  test "failed edits are spaced too":
    let r = rig()
    for m in 1 .. 4:
      let id = r.review(m)
      r.press("s", id)
      check r.st.claimReview(id, r.at + 31)
    r.f.editFails = refused(502, "Bad Gateway")
    editGapMs = 50
    defer: editGapMs = 0
    let t0 = epochTime()
    waitFor r.c.tick()
    check epochTime() - t0 >= 0.14                 # 4 edits in one chat, 50 ms apart
    check r.c.openUndos == 4

  test "a row that can't be read in tick keeps its follow for the next tick":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)
    let db = open(r.dir / "state.sqlite3", "", "", "")
    db.exec(sql"ALTER TABLE reviews RENAME TO reviews_away")
    waitFor r.c.tick()
    check r.c.openUndos == 1 and r.st.getMeta(openKeyPrefix & $a) != ""
    db.exec(sql"ALTER TABLE reviews_away RENAME TO reviews")
    db.close()
    waitFor r.c.tick()
    check "being sent to your channel now" in r.lastEdit["text"]

  test "the 429 pause counts from when the edit's answer came":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)
    r.f.editFails = Fetched(ok: false, status: 429, error: "HTTP 429",
      body: """{"ok":false,"description":"Too Many Requests","parameters":{"retry_after":3}}""")
    r.f.onEdit = proc () {.closure, gcsafe.} =
      {.cast(gcsafe).}: r.mono[] += 10_000         # the answer takes 10 s to come
    waitFor r.c.tick()                              # answered at +10: wait until +13
    r.f.onEdit = nil
    r.f.editFails = Fetched()
    let edits = r.f.named("editMessageText").len
    r.mono[] += 1000                                # +11: still waiting
    waitFor r.c.tick()
    check r.f.named("editMessageText").len == edits
    r.mono[] += 2000                                # +13
    waitFor r.c.tick()
    check r.f.named("editMessageText").len == edits + 1

  test "loadOpen: a row that can't be removed doesn't stop the others; a five-part row that won't parse is logged":
    let r = rig()
    r.st.setMeta(openKeyPrefix & "5", "1:2")              # damaged, and its removal fails
    r.st.setMeta(openKeyPrefix & "6", "x:y:to_send:z:0")  # five parts, but not numbers
    r.st.setMeta(openKeyPrefix & "7", "42:100:to_send:1:0")
    let db = open(r.dir / "state.sqlite3", "", "", "")
    db.exec(sql"""CREATE TRIGGER keep5 BEFORE DELETE ON meta WHEN old.key = 'review_undo:5'
                  BEGIN SELECT RAISE(ABORT, 'locked'); END""")
    db.close()
    r.c.loadOpen()
    check r.c.openUndos == 1                               # 7 is followed
    check r.st.getMeta(openKeyPrefix & "6") == ""
    var damaged6, failed5 = false
    for l in r.lines[]:
      if "review_undo:6" in l and "damaged" in l: damaged6 = true
      if "review_undo:5" in l and "could not read or remove" in l: failed5 = true
    check damaged6 and failed5

  test "a press whose edit fails for now is shown again by the next tick":
    let r = rig()
    let a = r.review(1)
    r.f.editFails = refused(502, "Bad Gateway")
    r.press("s", a)
    check r.status(a) == "to_send" and r.c.openUndos == 1
    r.f.editFails = Fetched()
    let edits = r.f.named("editMessageText").len
    waitFor r.c.tick()
    check r.f.named("editMessageText").len == edits + 1
    check ("us:" & $a & ":") in r.lastEdit["reply_markup"]
    waitFor r.c.tick()
    check r.f.named("editMessageText").len == edits + 1    # shown now: not again
    # an undo whose edit fails: the buttons come back at the next tick
    r.f.editFails = refused(502, "Bad Gateway")
    r.press("us", a)
    check r.status(a) == "pending"
    r.f.editFails = Fetched()
    waitFor r.c.tick()
    check ("s:" & $a & ":") in r.lastEdit["reply_markup"]

  test "a press whose edit can never work isn't followed":
    let r = rig()
    let a = r.review(1)
    r.f.editFails = refused(400, "Bad Request: message to edit not found")
    r.press("s", a)
    check r.status(a) == "to_send" and r.c.openUndos == 0
    check r.st.getMeta(openKeyPrefix & $a) == ""

suite "bot control: the switch and the sender (#160)":
  test "bot_control: on for the real bot by default, off for a dry run unless true":
    var j = parseFile(currentSourcePath.parentDir / "keywords.json")
    check not parseConfig(j).botControlOn(false)           # no token
    j["notify_bot_token"] = %"1:abc"
    check parseConfig(j).botControlOn(false) and not parseConfig(j).botControlOn(true)
    j["bot_control"] = %true
    check parseConfig(j).botControlOn(true) and parseConfig(j).botControlOn(false)
    j["bot_control"] = %false
    check not parseConfig(j).botControlOn(false) and not parseConfig(j).botControlOn(true)
    j["bot_control"] = %"yes"
    expect ConfigError: discard parseConfig(j)

  test "a message with buttons carries reply_markup; one without doesn't":
    var urls: seq[string]
    let fake: Fetcher = proc (url: string): Future[Fetched] {.async, closure, gcsafe.} =
      {.cast(gcsafe).}: urls.add url
      return Fetched(ok: true, status: 200, body: """{"ok":true}""")
    let send = botSender("1:t", proc (): Future[int64] {.async, closure, gcsafe.} = return owner, fake)
    check waitFor(send("x", """{"inline_keyboard":[]}""")) == ""
    check waitFor(textOnly(send)("y")) == ""
    check params(urls[0])["reply_markup"] == """{"inline_keyboard":[]}"""
    check not params(urls[1]).hasKey("reply_markup")

  test "the queue sends buttons through the sender, and without one, the text alone":
    var plainSent, marked: seq[string]
    let plainSend: Notifier = proc (text: string): Future[string] {.async, closure, gcsafe.} =
      {.cast(gcsafe).}: plainSent.add text
      return ""
    let markedSend: Sender = proc (text, markup: string): Future[string] {.async, closure, gcsafe.} =
      {.cast(gcsafe).}: marked.add text & "|" & markup
      return ""
    let log = proc (line: string) {.closure, gcsafe.} = discard
    let q = newNotifyQueue(plainSend, log, gapMs = 0, sendMarked = markedSend)
    q.push("a", "M")
    q.push("b")
    waitFor q.flush()
    check marked == @["a|M"] and plainSent == @["b"]
    let q2 = newNotifyQueue(plainSend, log, gapMs = 0)
    q2.push("c", "M")
    waitFor q2.flush()
    check plainSent == @["b", "c"]

suite "corpus labels as the screen writes them (#160)":
  test "write, replace and remove one post's line; other lines kept byte for byte":
    let dir = getTempDir() / "tn-labels"
    removeDir(dir)
    let path = dir / "sub" / "labels.jsonl"
    writeLabel(-1, 5, "نص", "to_send", path, at = 100)
    check getFilePermissions(dir / "sub") == {fpUserRead, fpUserWrite, fpUserExec}
    check getFilePermissions(path) == {fpUserRead, fpUserWrite}
    let junk = "\xff\xfe not json"
    writeFile(path, readFile(path) & junk & "\n" & """{"id": 77, "label": "FALSE"}""" & "\n")
    writeLabel(-1, 5, "نص", "discarded", path, at = 200)
    var ls = readFile(path).splitLines
    check ls.len == 4 and ls[0] == junk and ls[1] == """{"id": 77, "label": "FALSE"}"""
    let j = parseJson(ls[2])
    check j["id"].getStr == "-1:5" and j["label"].getStr == "FALSE" and j["at"].getInt == 200 and
          j["text"].getStr == "نص"
    removeLabel(-1, 5, path)
    ls = readFile(path).splitLines
    check ls == @[junk, """{"id": 77, "label": "FALSE"}""", ""]
    writeLabel(-1, 6, "x", "kept", path)
    check "\"label\":\"TRUE\"" in readFile(path)
    expect ValueError: writeLabel(-1, 7, "x", "sent", path)
    removeLabel(-1, 6, dir / "none.jsonl")       # no file: nothing to do
    check not fileExists(dir / "none.jsonl")

  test "the default path is $TELENOTIFY_LABELS, else the private corpus folder":
    putEnv("TELENOTIFY_LABELS", "/tmp/x.jsonl")
    check labelsPath() == "/tmp/x.jsonl"
    delEnv("TELENOTIFY_LABELS")
    check labelsPath() == getHomeDir() / ".local/share/tele-notify-corpus/review-labels.jsonl"

# ---------------------------------------------------------------- review rv166c
# Adversarial round 2 (#166). A controller on the rig's state and clock, with
# its own fake fetcher, so edits can be made to fail.

proc ctl(r: Rig, f: Fetcher, lines: ref seq[string] = nil): Controller =
  let log = proc (line: string) {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      if lines != nil: lines[].add line
  result = newController("123:SECRET", r.st, r.cfg, false, f, f, log)
  result.now = r.c.now
  result.mono = r.c.mono       # the rig's monotonic clock (moved by the tests that need time to pass)
  result.labelsFile = r.labelsFile

proc pressOn(c: Controller, action: string, id: int64) =
  inc updateId
  waitFor c.handleUpdate(%*{"update_id": updateId, "callback_query": {
    "id": "q" & $updateId, "from": {"id": owner}, "data": action & ":" & $id & ":" & c.buttonToken(id),
    "message": {"message_id": 100, "chat": {"id": owner}}}})

proc editsFailing(r: Rig, fails: ref bool, answer: Fetched): Fetcher =
  ## editMessageText answers `answer` while `fails[]` (the call is still recorded).
  let inner = r.f.fetcher
  result = proc (url: string): Future[Fetched] {.async, closure, gcsafe.} =
    {.cast(gcsafe).}:
      if "editMessageText" in url and fails[]:
        discard await inner(url)
        return answer
      return await inner(url)

let notFound = Fetched(ok: false, status: 400, error: "HTTP 400",
                       body: """{"ok":false,"description":"Bad Request: message to edit not found"}""")
let serverDown = Fetched(ok: false, status: 502, error: "HTTP 502", body: "")

suite "review rv166c: followed messages, second adversarial round":
  test "an edit that can never work (the message was deleted) isn't tried every second for ever":
    let r = rig()
    let a = r.review(1)
    r.press("d", a)
    check r.st.undoReview(a, "discarded")              # the screen undoes it: the message must change
    let fails = new bool
    fails[] = true
    let lines = new seq[string]
    let c2 = r.ctl(r.editsFailing(fails, notFound), lines)
    c2.loadOpen()
    waitFor c2.tick()                                  # fails: message deleted
    r.clock[] += 2 * 3600                              # well past the hour
    let before = r.f.named("editMessageText").len
    for i in 1 .. 5:
      r.clock[] += 1
      waitFor c2.tick()
    check r.f.named("editMessageText").len - before < 5   # not one call (and one log line) per tick
    check c2.openUndos == 0
    check r.st.getMeta(openKeyPrefix & $a) == ""       # T0 line 13: message ids kept for an hour
    check lines[].len < 5

  test "a press whose own edit failed is shown once Telegram answers again":
    let r = rig()
    let a = r.review(1)
    let fails = new bool
    fails[] = true
    let c2 = r.ctl(r.editsFailing(fails, serverDown))
    c2.pressOn("d", a)                                 # decided, but the message still shows Send/Match/Discard
    check r.status(a) == "discarded"
    fails[] = false
    let before = r.f.named("editMessageText").len
    r.clock[] += 2
    waitFor c2.tick()
    waitFor c2.tick()
    check r.f.named("editMessageText").len > before
    check "Discarded." in r.lastEdit["text"]

  test "an Undo whose own edit failed is shown once Telegram answers again":
    let r = rig()
    let a = r.review(1)
    let fails = new bool
    let c2 = r.ctl(r.editsFailing(fails, serverDown))
    c2.pressOn("d", a)
    fails[] = true
    c2.pressOn("ud", a)                                # back in the queue; message still says "Discarded."
    check r.status(a) == "pending"
    fails[] = false
    let before = r.f.named("editMessageText").len
    r.clock[] += 2
    waitFor c2.tick()
    check r.f.named("editMessageText").len > before
    check r.lastEdit["text"].endsWith(buttonsHint)

  test "a send that failed says so on the message, not just the buttons again":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)
    waitFor r.c.tick()
    r.st.reopenReview(a, "forward failed")
    waitFor r.c.tick()
    let rv = r.st.reviewById(a).review
    let fresh = reviewNotice(rv.role, rv.chatTitle, rv.link, buttonsHint)
    check r.lastEdit["text"] != fresh                  # the owner can't tell it failed

  test "a send cut off by a stop warns before Send is offered again (it may be in the channel)":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)
    waitFor r.c.tick()                                 # "being sent"
    check r.st.reopenInterruptedSends() == 1           # the next start, as commands.nim does
    let again = r.ctl(r.f.fetcher)
    again.loadOpen()
    waitFor again.tick()
    check "Send" in r.lastEdit["reply_markup"]
    check "check the channel" in r.lastEdit["text"]    # interruptedSend's warning

  test "an approval that waits over an hour (a long catch-up) still shows Sent once sent":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)                                    # the bot is still starting
    r.clock[] += 2 * 3600
    waitFor r.c.tick()
    check r.st.claimReview(a, r.at)
    check r.st.decideReview(a, "sent", fromStatus = "sending")
    waitFor r.c.tick()
    check "Sent to your channel." in r.lastEdit["text"]
    check not r.lastEdit.hasKey("reply_markup")        # no Undo left on a sent post

  test "a wall clock stepping back after a 429 doesn't hold the edits for the step's length":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)
    let fails = new bool
    fails[] = true
    let c2 = r.ctl(r.editsFailing(fails, Fetched(ok: false, status: 429, error: "HTTP 429",
      body: """{"ok":false,"description":"Too Many Requests","parameters":{"retry_after":3}}""")))
    c2.loadOpen()
    waitFor c2.tick()                                  # 429: wait 3 s
    fails[] = false
    r.clock[] -= 3600                                  # NTP steps the clock back an hour
    let before = r.f.named("editMessageText").len
    r.clock[] += 10                                    # 10 s later, by any real clock
    r.mono[] += 10_000                                 # (the monotonic one too)
    waitFor c2.tick()
    check r.f.named("editMessageText").len > before

  test "Telegram's retry_after counts from the 429, not from the start of a slow tick":
    let r = rig()
    let a = r.review(1)
    let b = r.review(2)
    r.press("s", a)
    r.press("s", b)
    check r.st.claimReview(a, r.at + 31) and r.st.claimReview(b, r.at + 31)
    let inner = r.f.fetcher
    var n429 = 0
    var k = 0
    let slow: Fetcher = proc (url: string): Future[Fetched] {.async, closure, gcsafe.} =
      {.cast(gcsafe).}:
        if "editMessageText" in url:
          r.clock[] += 4                               # each edit takes 4 s (a slow network)
          r.mono[] += 4000
          discard await inner(url)
          inc k
          if k == 2:
            inc n429
            return Fetched(ok: false, status: 429, error: "HTTP 429",
              body: """{"ok":false,"description":"Too Many Requests","parameters":{"retry_after":3}}""")
          return Fetched(ok: true, status: 200, body: """{"ok":true,"result":true}""")
        return await inner(url)
    let c2 = r.ctl(slow)
    c2.loadOpen()
    let t0 = r.at
    waitFor c2.tick()                                  # first edit ok (t0+4), second 429 at t0+8: wait to t0+11
    check n429 == 1
    r.clock[] = r.clock[] + (t0 + 9 - r.at)            # t0+9: still inside Telegram's wait
    r.mono[] += 1000
    let before = r.f.named("editMessageText").len
    waitFor c2.tick()
    check r.f.named("editMessageText").len == before

suite "review rv166c: what should hold":
  test "a post stuck in sending is followed without an edit each tick":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)
    waitFor r.c.tick()
    let before = r.f.named("editMessageText").len
    # changed from 50 hourly ticks and "still followed": no follow lives over
    # 24 hours (T0 line 13, owner 2026-11-30, "Up to a day")
    for i in 1 .. 23:
      r.clock[] += 3600
      waitFor r.c.tick()
    check r.f.named("editMessageText").len == before and r.c.openUndos == 1
    for i in 1 .. 27:
      r.clock[] += 3600
      waitFor r.c.tick()
    check r.f.named("editMessageText").len == before and r.c.openUndos == 0
    check r.st.getMeta(openKeyPrefix & $a) == ""

  test "30 reviews claimed at once, a 429 in the middle: each message ends right, once":
    let r = rig()
    var ids: seq[int64]
    for i in 1 .. 30:
      let id = r.review(i.int64)
      ids.add id
      r.press("s", id)
    for id in ids: check r.st.claimReview(id, r.at + 31)
    let inner = r.f.fetcher
    var edits = 0
    let f: Fetcher = proc (url: string): Future[Fetched] {.async, closure, gcsafe.} =
      {.cast(gcsafe).}:
        if "editMessageText" in url:
          inc edits
          discard await inner(url)
          if edits == 10:
            return Fetched(ok: false, status: 429, error: "HTTP 429",
              body: """{"ok":false,"description":"Too Many Requests","parameters":{"retry_after":5}}""")
          return Fetched(ok: true, status: 200, body: """{"ok":true,"result":true}""")
        return await inner(url)
    let c2 = r.ctl(f)
    c2.loadOpen()
    waitFor c2.tick()
    check edits == 10                                  # the rest wait for retry_after
    r.clock[] += 6
    r.mono[] += 6000
    waitFor c2.tick()
    check edits == 31                                  # the 21 left, once each
    waitFor c2.tick()
    check edits == 31 and c2.openUndos == 30

  test "the owner pressing fast: Send, Undo, Send, Undo, Discard leaves one label, one follow":
    let r = rig()
    let a = r.review(1)
    for act in ["s", "us", "s", "us", "d", "d", "s"]: r.press(act, a)
    check r.status(a) == "discarded"
    check r.labelLines.len == 1 and parseJson(r.labelLines[0])["label"].getStr == "FALSE"
    check r.c.openUndos == 1
    check r.st.getMeta(openKeyPrefix & $a).split(':')[2] == "discarded"

suite "review rv166c: outside text in the edited review message":
  test "a chat title's bidi override and line break stay inside its own line (MSG2, T7)":
    let r = rig()
    r.st.addReview(-1, 9, "evil‮\nSent to your channel.", "x", "no level", "role", "https://t.me/c/1/9")
    let a = r.st.reviewIdFor(-1, 9)
    r.press("d", a)
    let t = r.lastEdit["text"]
    check "‮" notin t
    check t.count("Sent to your channel.") == 0      # a title can't fake the decision line

suite "bot control: the last review round of #166":
  test "no follow lives over 24 hours, whatever its state (a dry run's approval)":
    let r = rig(dryRun = true)
    let a = r.review(1)
    r.press("s", a)                                    # never sent in a dry run
    r.clock[] += 23 * 3600
    waitFor r.c.tick()
    check r.c.openUndos == 1                           # still waiting to be sent: followed
    r.clock[] += 2 * 3600
    waitFor r.c.tick()
    check r.c.openUndos == 0 and r.st.getMeta(openKeyPrefix & $a) == ""

  test "a match is followed for the hour only; an approval as long as it waits":
    let r = rig()
    let m = r.review(1)
    let s = r.review(2)
    r.press("m", m)
    r.press("s", s)
    r.clock[] += 2 * 3600
    waitFor r.c.tick()
    check r.st.getMeta(openKeyPrefix & $m) == "" and r.st.getMeta(openKeyPrefix & $s) != ""

  test "a failed send says why, in the screen's words, and keeps the buttons":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)
    waitFor r.c.tick()
    r.st.reopenReview(a, "Have no write access to the chat (403 ‮evil)")
    waitFor r.c.tick()
    let t = r.lastEdit["text"]
    check "Sending failed: this account may not post in the channel. It's back in the review queue." in t
    check "Have no write access" notin t and "‮" notin t
    check t.endsWith(buttonsHint) and ("s:" & $a & ":") in r.lastEdit["reply_markup"]

  test "the reasons as the screen reads them: counted, held back, unknown, interrupted":
    check backInQueueWords("no level; could not send (2 tries): FLOOD_WAIT 30") ==
          "Sending failed: Telegram asked to slow down. It's back in the review queue."
    check backInQueueWords("x; error: Too Many Requests: retry after 12") ==
          "Sending failed: Telegram asked to wait 12 s before sending more. It's back in the review queue."
    check backInQueueWords("x; not posted: it isn't from a public channel (it's a private chat)") ==
          "Not sent: it isn't from a public channel, so it can't be republished; post it yourself or " &
          "discard it. It's back in the review queue."
    check backInQueueWords("x; could not send: something odd⁩\nhappened") ==
          "Sending failed: ⁨something odd happened⁩. It's back in the review queue."
    check "check the channel before sending it again" in
          backInQueueWords("x; the bot stopped while sending it: check the channel before sending it again (2 tries)")
    check backInQueueWords("no level; role found") == ""
    check backInQueueWords("x; could not sendx: y") == ""

  test "undone from the screen: the plain buttons, no failure words":
    let r = rig()
    let a = r.review(1)
    r.press("s", a)
    check r.st.claimReview(a, r.at + 31)
    r.st.reopenReview(a, "CHAT_WRITE_FORBIDDEN")       # a failed send: its reason stays in reasons
    r.press("s", a)                                    # approved again ...
    check r.st.undoReview(a, "to_send")                # ... and the screen undoes it
    waitFor r.c.tick()
    check "Sending failed" notin r.lastEdit["text"] and r.lastEdit["text"].endsWith(buttonsHint)

  test "edits in one chat are about a second apart; a second later there's no wait":
    let r = rig()
    let a = r.review(1)
    let b = r.review(2)
    r.press("s", a)
    r.press("s", b)
    check r.st.claimReview(a, r.at + 31) and r.st.claimReview(b, r.at + 31)
    editGapMs = 300
    defer: editGapMs = 0
    var t0 = epochTime()
    waitFor r.c.tick()                                 # both in your chat: one waits
    check epochTime() - t0 >= 0.28
    r.mono[] += 1000                                   # a second later: no wait
    check r.st.decideReview(a, "sent", fromStatus = "sending")
    t0 = epochTime()
    waitFor r.c.tick()
    check epochTime() - t0 < 0.25

  test "a chat title is cut at its first line break, cleaned and isolated":
    check titleLine("قناة الوظائف") == "⁨قناة الوظائف⁩"
    check titleLine("evil‮\nSent to your channel.") == "⁨evil⁩"
    check titleLine("a\rb") == "⁨a⁩"
    check reviewNotice("r", "x\nSent to your channel.", "", hint = "") == "🔎 For review: \u2068r\u2069\n\u2068x\u2069"

  test "\"this button no longer works\" says what to do next, within Telegram's 200 characters":
    check "terminal screen" in noLongerWorks and noLongerWorks.len <= 200

  test "an interrupted send keeps its warning even when a later failure sits after it (#166 round 3)":
    # withProblem folds a repeat into its earlier part, so the last part isn't
    # always the newest event: interrupted, failed with X, interrupted again.
    let warn = "The bot stopped while sending this, so it may already be in your channel: " &
               "check the channel before sending it again."
    check backInQueueWords("no level; " & interruptedSend & " (2 tries); could not send: FLOOD_WAIT 30") == warn
    check backInQueueWords("no level; " & interruptedSend & " (2 tries); not posted: it isn't from a public channel") == warn
    check backInQueueWords("no level; could not send: FLOOD_WAIT 30") != warn
