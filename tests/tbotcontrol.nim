## Managing tele-notify from the notification bot's chat (#160), against a
## fake Bot API: no network, no real bot.

import std/[unittest, asyncdispatch, json, os, strutils, uri, times, tables]
import telenotify/[botcontrol, state, config, notify, fetch, labels, listener]
import db_connector/db_sqlite

const owner = 42'i64

type FakeApi = ref object
  calls: seq[(string, Table[string, string])]   # method, parameters
  updates: seq[JsonNode]                         # every update, by update_id
  polls: seq[Fetched]                            # answers to give getUpdates first

proc params(url: string): Table[string, string] =
  for (k, v) in decodeQuery(parseUri(url).query): result[k] = v

proc fetcher(f: FakeApi): Fetcher =
  result = proc (url: string): Future[Fetched] {.async, closure, gcsafe.} =
    {.cast(gcsafe).}:
      let meth = parseUri(url).path.split('/')[^1]
      let p = params(url)
      f.calls.add (meth, p)
      if meth == "getUpdates":
        if f.polls.len > 0:
          let r = f.polls[0]
          f.polls.delete 0
          return r
        # like Telegram: the updates from `offset` on (all of them without one)
        let off = parseBiggestInt(p.getOrDefault("offset", "0"))
        var list = newJArray()
        for u in f.updates:
          if u["update_id"].getBiggestInt >= off: list.add u
        return Fetched(ok: true, status: 200, body: $(%*{"ok": true, "result": list}))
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
    check "Undo below takes it back for 30 s." in e["text"]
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

  test "Undo outside the window is refused, the decision and its label stay":
    let r = rig()
    let id = r.review(1)
    let d = r.review(2)
    r.press("s", id)
    r.press("d", d)
    r.clock[] += 30
    r.press("us", id)
    check r.status(id) == "to_send" and r.lastAnswer == "The undo time is over"
    check "the undo time is over, so it goes to your channel now" in r.lastEdit["text"]
    check not r.lastEdit.hasKey("reply_markup")       # the Undo button goes
    r.press("ud", d)
    check r.status(d) == "discarded" and r.lastAnswer == "The undo time is over"
    check "History (h)" in r.lastEdit["text"]
    check r.labelLines.len == 2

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
    check r.status(other) == "pending" and r.lastAnswer == "This button no longer works"
    r.pressData("s:" & $id & ":000000000000")
    r.pressData("s:" & $id)
    r.pressData("x:" & $id & ":" & r.c.buttonToken(id))
    r.pressData("s:0" & $id & ":" & r.c.buttonToken(id))
    r.pressData("")
    check r.status(id) == "pending" and r.f.named("answerCallbackQuery").len == 6
    check r.f.named("editMessageText").len == 0
    check r.st.getMeta(buttonKeyPrefix & "999") == ""
    r.pressData("s:999:abcdefabcdef")                           # no token was ever made for it
    check r.lastAnswer == "This button no longer works"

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
    check r.status(id) == "to_send" and not r.lastEdit.hasKey("reply_markup")
    check "undo_seconds is 0" in r.lastEdit["text"] and r.c.openUndos == 0

  test "when the window closes, the Undo button goes":
    let r = rig()
    let a = r.review(1)
    let b = r.review(2)
    r.press("s", a)
    r.clock[] += 10
    r.press("m", b)
    # the state keeps the real time: b was decided 10 s after a
    let db = open(r.dir / "state.sqlite3", "", "", "")
    db.exec(sql"UPDATE reviews SET decided_at = ? WHERE id = ?", r.at, b)
    db.exec(sql"UPDATE reviews SET decided_at = ?, send_after = ? WHERE id = ?", r.at - 10, r.at + 20, a)
    db.close()
    let edits = r.f.named("editMessageText").len
    r.clock[] += 20                                     # a's window is over, b's isn't
    waitFor r.c.tick()
    check r.f.named("editMessageText").len == edits + 1 and r.c.openUndos == 1
    check not r.lastEdit.hasKey("reply_markup")
    check "the undo time is over" in r.lastEdit["text"]
    r.clock[] += 10
    waitFor r.c.tick()
    check r.c.openUndos == 0 and "History (h)" in r.lastEdit["text"]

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
    check r.st.getMeta(offsetKey) == "502"
    check not r.f.named("getUpdates")[0].hasKey("offset")
    let p = r.f.named("getUpdates")[0]
    check p["timeout"] == "25" and "callback_query" in p["allowed_updates"]
    # a restart: a new controller on the same state file
    let again = newController("123:SECRET", r.st, r.cfg, false, r.f.fetcher, r.f.fetcher,
                              proc (line: string) {.closure, gcsafe.} = discard)
    check waitFor(again.pollOnce()) == 0
    check r.f.named("getUpdates")[^1]["offset"] == "502"
    check r.f.named("sendMessage").len == 2

  test "the offset is saved before each update is handled":
    let r = rig()
    r.f.updates.add %*{"update_id": 7, "message": {"message_id": 1, "from": {"id": owner},
                                                   "chat": {"id": owner}, "text": "/help"}}
    r.f.updates.add %*{"update_id": 8, "edited_message": {"message_id": 1}}   # not ours: skipped
    discard waitFor r.c.pollOnce()
    check r.st.getMeta(offsetKey) == "9"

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
    check r.st.getMeta(offsetKey) == "" and r.f.named("sendMessage").len == 0

  test "old button tokens are cleared, current ones kept":
    let r = rig()
    let a = r.review(1)
    let b = r.review(2)
    let c = r.review(3)
    for id in [a, b, c]: discard r.c.buttonToken(id)
    check r.st.decideReview(b, "discarded")
    check r.st.decideReview(c, "discarded")
    r.st.setMeta(buttonKeyPrefix & "777", "abcdefabcdef")    # its review is gone
    r.clock[] += 8 * 86400
    let db = open(r.dir / "state.sqlite3", "", "", "")
    db.exec(sql"UPDATE reviews SET decided_at = ? WHERE id = ?", r.at - 86400, c)
    db.close()
    r.c.pruneTokens()
    check r.st.getMeta(buttonKeyPrefix & $a) != ""     # pending
    check r.st.getMeta(buttonKeyPrefix & $b) == ""     # decided 8 days ago
    check r.st.getMeta(buttonKeyPrefix & $c) != ""     # decided yesterday
    check r.st.getMeta(buttonKeyPrefix & "777") == ""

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
