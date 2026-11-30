## Managing tele-notify from your notification bot's chat (#160).
##
## With `notify_bot_token` (and `bot_control`, on by default for the real
## bot), the running bot also reads its own bot's chat:
##
## * **Review buttons.** Each "🔎 For review" message comes with Send, Match
##   (a match, not sent) and Discard. A press records your decision as
##   `telenotify review` and the terminal screen do: the same state call
##   (`decideReview`, with `undo_seconds`), the same corpus label
##   (labels.nim), and in a dry run nothing is ever sent. The message then
##   says what you decided, with an Undo button for as long as the screen
##   could undo it (#76): an approval until the bot claims it to send it
##   (`undo_seconds` after the decision at the earliest), a match or a
##   discard at any time. Undo puts the post back in the queue as the
##   screen's undo does (`undoReview`: only if nothing else changed it, and
##   never once the bot has started sending it). `undo_seconds` is read from
##   config.json at each decision, as the screen reads it. A decided
##   message is followed for an hour, or while its post waits to be sent
##   or is being sent, never more than 24 hours (`review_undo:<id>` in meta,
##   so across a restart too): when the bot claims or sends the post, or the
##   screen undoes it, the message is edited to match; a post back in the
##   queue after a send attempt says why first (the screen's words: a failed
##   send, a post held back, a stop mid-send that may already have reached
##   the channel). An edit that fails for now (a timeout, a 5xx, a 429) is
##   tried again by the next tick, after a 429 once `retry_after` is over by
##   the monotonic clock; one Telegram will never take (a 4xx: the message is
##   gone, can't be edited, or the bot was blocked) ends the follow at once.
##   The loop's edits in one chat are about a second apart. A press on a
##   post already decided
##   (twice, or elsewhere) is answered "already decided", and the message
##   shows what it is now.
## * **Commands.** /status (running and connected, dry run or real, the
##   version, what's waiting for review, the last alert), /stats (today and
##   the last 7 days, the counts `telenotify stats` gives) and /help. They're
##   listed in the bot's menu, for your chat only.
## * **Only you.** A message or a press is taken only from your own account
##   (`from.id` is the user id kept as `notify_chat_id`) in your private chat
##   with the bot. Anyone else gets no answer, and only how many were
##   ignored is logged, never what they wrote.
##
## Updates come by long polling (`getUpdates`, 25 s at a time) in the
## background, so the bot never waits for them. The next update's number is
## kept in the state's meta table, per bot (`bot_updates_offset:<bot id>`,
## the token's part before ":"), saved before each update is handled, and
## cleared once a poll has confirmed everything (an empty answer). The
## first poll of a run asks without it: updates below the saved number
## that include the last one handled are skipped (handled before the stop);
## if the last one handled isn't among them and none is at or above the
## number, Telegram's numbering isn't ours any more (a new bot, or new
## numbers after a quiet week), so the number is dropped, said once in the
## log, and they're handled. A failed poll is
## tried again after 1 s, then 2, 4 ... up to 60 s (a 429's `retry_after`,
## at most 60 s), said once in the log until a poll works again. Telegram
## gives a bot's updates to one reader only (a second one gets 409
## Conflict), so a dry run beside the real bot leaves this off unless
## `"bot_control": true`.
##
## Button data is `<action>:<review id>:<token>`: `s`, `m` or `d` decides,
## `us`, `um` or `ud` undoes that decision. The token is 12 random hex
## characters made for that review and kept in the meta table
## (`review_button:<id>`), so a press can only act on the review its
## message is about: a made-up id or token is refused ("this button no
## longer works"). Tokens of reviews sent more than 7 days ago (or gone)
## are cleared at start-up.

import std/[asyncdispatch, json, strutils, strformat, uri, times, sysrand, os, monotimes, tables]
import config, fetch, state, notify, listener, labels, summary

const
  offsetKey* = "bot_updates_offset"   ## the next update to read, in the meta table (`offsetKeyFor`)
  openKeyPrefix* = "review_undo:"     ## a review message whose decision is followed, in the meta table
  followSeconds* = 3600               ## a decided review's message is followed this long ...
  maxFollowSeconds* = 86400           ## ... or while its post waits to be sent or is being sent, never longer than this
  noLongerWorks* = "This button no longer works. Review the post in the terminal screen's Review tab, " &
                   "or with telenotify review"
  buttonKeyPrefix* = "review_button:" ## a review's button token, in the meta table
  defaultPollSeconds* = 25            ## how long Telegram holds one getUpdates open
  pollFetchMs* = (defaultPollSeconds + 10) * 1000
  firstBackoffMs* = 1000              ## the wait after a failed poll, doubled each time
  maxBackoffMs* = 60_000              ## up to this
  keepTokensDays = 7
  maxReply = 4000                     ## a reply's length, under Telegram's 4096
  statsChats = 10                     ## /stats names the busiest chats, at most this many

var editGapMs* = 1000
  ## the least time between two edits of followed messages in one chat
  ## (Telegram's Bot FAQ: about one message a second per chat; tests set 0)

const builtVersion* = staticExec("git -C " & quoteShell(currentSourcePath.parentDir) &
                                 " describe --tags --always 2>/dev/null").strip
  ## the version this program was built from (`git describe`, as releases are tagged)

type
  Clock* = proc (): int64 {.closure, gcsafe.}
  OpenUndo = object
    chat, message, review: int64
    decision: string
    since: int64             # when it was decided
    shownDue: bool           # an approval's "goes to your channel now" is shown
  Controller* = ref object
    token: string
    st: State
    cfg: Config
    dryRun: bool
    fetch: Fetcher           ## answers, edits, replies (5 s)
    pollFetch: Fetcher       ## getUpdates (35 s)
    log: LogProc
    version*: string         ## for /status
    labelsFile*: string      ## the corpus labels ("": `labelsPath()`)
    now*: Clock              ## Unix seconds (tests set their own)
    stop*: ref bool
    pollSeconds*: int
    backoffMs: int
    failing: bool            # the last poll failed: said once until one works
    ignored*: int            ## updates from anyone but you
    commandsSet: bool
    commandsFailing: bool    # setting the menu failed: said once until it works
    offKey: string           # this bot's offset key
    peeked: bool             # the first poll of this run (no offset) has been made
    configPath*: string      ## config.json, read for `undo_seconds` at each decision ("": `cfg`)
    open: seq[OpenUndo]      # decided review messages followed until they settle
    editsPausedUntil: int64  # a 429 on an edit: the followed messages wait until then (`mono`, ms)
    mono*: Clock             ## a monotonic clock in ms (tests set their own)
    lastEdit: Table[int64, int64]   # per chat: when (`mono`) a followed message was last edited
    busy: bool               # handling an update

proc offsetKeyFor*(token: string): string =
  ## The offset's meta key for this bot: its id is the token's part before ":",
  ## so another bot (a new `notify_bot_token`) starts without one.
  offsetKey & ":" & token.split(':')[0]

proc newController*(token: string, st: State, cfg: Config, dryRun: bool, fetch, pollFetch: Fetcher,
                    log: LogProc, stop: ref bool = nil): Controller =
  Controller(token: token, st: st, cfg: cfg, dryRun: dryRun, fetch: fetch, pollFetch: pollFetch,
             log: log, version: (if builtVersion != "": builtVersion else: "unknown"),
             now: proc (): int64 {.closure, gcsafe.} = getTime().toUnix,
             mono: proc (): int64 {.closure, gcsafe.} = getMonoTime().ticks div 1_000_000,
             stop: (if stop != nil: stop else: new bool), pollSeconds: defaultPollSeconds,
             backoffMs: firstBackoffMs, offKey: offsetKeyFor(token))

proc controlFetchers*(): tuple[short, poll: Fetcher] =
  ## The Bot API downloads: 5 s for a call, 35 s for a long poll.
  let short: Fetcher = proc (url: string): Future[Fetched] {.closure, gcsafe.} =
    fetch(url, timeoutMs = sendTimeoutMs, keepAddressMs = keepBotAddressMs)
  let poll: Fetcher = proc (url: string): Future[Fetched] {.closure, gcsafe.} =
    fetch(url, timeoutMs = pollFetchMs, keepAddressMs = keepBotAddressMs)
  (short, poll)

proc say(c: Controller, line: string) =
  try: c.log hide(line, c.token)
  except CatchableError: discard

proc call(c: Controller, meth: string, params: seq[(string, string)], poll = false): Future[Fetched] {.async.} =
  let url = "https://api.telegram.org/bot" & c.token & "/" & meth & "?" & encodeQuery(params)
  if poll: result = await c.pollFetch(url)
  else: result = await c.fetch(url)

proc callChecked(c: Controller, meth: string, params: seq[(string, string)]): Future[Fetched] {.async.} =
  ## A call whose failure is logged, and returned: `ok` is false then.
  ## "message is not modified" (an edit to the same text) isn't a failure.
  try:
    result = await c.call(meth, params)
    if not result.ok:
      if "not modified" in reason(result): result.ok = true
      else: c.say &"   (bot: {meth} failed: {reason(result)})"
  except CatchableError as e:
    c.say &"   (bot: {meth} failed: {e.msg.splitLines()[0]})"
    result = Fetched(ok: false, error: e.msg.splitLines()[0])

proc callQuietly(c: Controller, meth: string, params: seq[(string, string)]) {.async.} =
  ## A call whose failure is only logged.
  discard await c.callChecked(meth, params)

proc undoSeconds*(c: Controller): int =
  ## `undo_seconds` as the screen reads it at each decision (settings_data.py
  ## `undo_seconds`): config.json read again, the default (30) when it's
  ## missing, not a whole number from 0 to 600, or the file can't be read.
  if c.configPath == "": return c.cfg.undoSeconds
  try:
    let v = parseFile(c.configPath){"undo_seconds"}
    if v != nil and v.kind == JInt and v.getBiggestInt in 0'i64 .. maxUndoSeconds.int64: return v.getInt
  except CatchableError: discard
  undoWindowSeconds

proc ownerId*(c: Controller): int64 =
  ## Your user id (`notify_chat_id`), 0 when it isn't known yet.
  try:
    let v = c.st.getMeta(chatIdKey)
    if v != "": return parseBiggestInt(v)
  except CatchableError: discard
  0

# ------------------------------------------------------------- the buttons

proc randomToken(): string =
  for b in urandom(6): result.add b.toHex(2).toLowerAscii

proc buttonToken*(c: Controller, id: int64): string =
  ## The review's button token: made once, then kept.
  let key = buttonKeyPrefix & $id
  result = c.st.getMeta(key)
  if result == "":
    result = randomToken()
    c.st.setMeta(key, result)

proc decisionOf(letter: char): string =
  case letter
  of 's': "to_send"
  of 'm': "kept"
  of 'd': "discarded"
  else: ""

proc letterOf(decision: string): string =
  case decision
  of "to_send": "s"
  of "kept": "m"
  of "discarded": "d"
  else: ""

proc reviewKeyboard*(c: Controller, id: int64): string =
  ## Send, Match and Discard for review `id`, as `reply_markup` JSON. Discard
  ## sits furthest from Send.
  let t = c.buttonToken(id)
  $(%*{"inline_keyboard": [[
    {"text": "Send", "callback_data": &"s:{id}:{t}"},
    {"text": "Match, don't send", "callback_data": &"m:{id}:{t}"},
    {"text": "Discard", "callback_data": &"d:{id}:{t}"}]]})

proc undoKeyboard(c: Controller, id: int64, decision: string): string =
  let t = c.buttonToken(id)
  $(%*{"inline_keyboard": [[{"text": "Undo", "callback_data": &"u{letterOf(decision)}:{id}:{t}"}]]})

proc buttonsFor*(c: Controller): proc (reviewId: int64): string {.closure, gcsafe.} =
  ## For the listener (`reviewButtons`): a review message's buttons.
  result = proc (reviewId: int64): string {.closure, gcsafe.} =
    {.cast(gcsafe).}: c.reviewKeyboard(reviewId)

type Press* = object
  ## A button's data, read.
  undo*: bool
  decision*: string    ## "to_send", "kept" or "discarded"
  id*: int64
  token*: string

proc parsePress*(data: string): tuple[ok: bool, press: Press] =
  ## `s:12:<token>` and the like; anything else isn't one of ours.
  let parts = data.split(':')
  if parts.len != 3 or parts[0].len notin 1 .. 2 or parts[2].len != 12: return
  var p = Press(undo: parts[0].len == 2, token: parts[2])
  if p.undo and parts[0][0] != 'u': return
  p.decision = decisionOf(parts[0][^1])
  if p.decision == "": return
  for ch in p.token:
    if ch notin HexDigits: return
  try: p.id = parseBiggestInt(parts[1])
  except ValueError: return
  if p.id <= 0 or $p.id != parts[1]: return
  (true, p)

proc plain*(status: string): string =
  ## A review's status in plain words.
  case status
  of "pending": "waiting for review"
  of "to_send": "approved, waiting to be sent"
  of "sending": "being sent to your channel"
  of "sent": "sent to your channel"
  of "discarded": "discarded"
  of "kept": "kept as a match, not sent"
  else: "gone from the review queue"

proc windowEnd*(c: Controller, r: Review): int64 =
  ## When an approval's undo window closes (Unix seconds): `send_after`.
  if r.sendAfter > 0: r.sendAfter else: r.decidedAt

const backInQueue = "\nUndo below puts it back in the review queue."

proc decisionLine(c: Controller, r: Review): string =
  case r.status
  of "to_send":
    let secs = c.windowEnd(r) - c.now()
    let undo = "\nUndo below takes it back until the bot starts sending it."
    if c.dryRun: "Approved (dry run: recorded, never sent)." & backInQueue
    elif secs > 0:
      (if c.st.botSending(c.now()): &"Approved: it goes to your channel in {secs} s." & undo
       else: "Approved: the bot is still starting, so it goes to your channel once it has caught up." & undo)
    elif r.sendAfter <= r.decidedAt: "Approved: undo_seconds is 0, so the bot sends it right away." & undo
    else: "Approved: it goes to your channel now." & undo
  of "sending": "Approved: being sent to your channel now."
  of "sent": "Sent to your channel."
  of "kept": "Kept as a match, not sent." & backInQueue
  of "discarded": "Discarded." & backInQueue
  of "pending": "Waiting for review."
  else: "It is no longer in the review queue."

const sendErrors = [
  ("Have no write access to the chat", "this account may not post in the channel"),
  ("CHAT_WRITE_FORBIDDEN", "this account may not post in the channel"),
  ("Need administrator rights in the channel chat", "this account isn't an admin of the channel"),
  ("CHAT_ADMIN_REQUIRED", "this account isn't an admin of the channel"),
  ("Message has protected content and can't be forwarded",
   "the source doesn't allow forwarding, and the post has no link to share"),
  ("no link to the post", "the post has no link to share"),
  ("FLOOD_WAIT", "Telegram asked to slow down")]
  ## why a send failed, in the screen's words (review.py SEND_ERRORS)
const heldBackWords = [
  ("it isn't from a public channel", "it isn't from a public channel, so it can't be republished; " &
                                     "post it yourself or discard it"),
  ("the summary would say nothing", "a summary would say nothing (no role or way to apply found)")]
  ## held back on purpose (#80), in the screen's words (review.py HELD_BACK)

proc afterLead(part, lead: string): string =
  ## "lead: x" or "lead (2 tries): x" -> "x"; "" when `part` isn't one.
  if not part.startsWith(lead): return ""
  var rest = part[lead.len .. ^1]
  if rest.startsWith(" ("):
    let close = rest.find("): ")
    if close < 0: return ""
    let inside = rest[2 ..< close]
    if not (inside.endsWith(" try") or inside.endsWith(" tries")): return ""
    rest = rest[close + 1 .. ^1]
  if not rest.startsWith(": "): return ""
  rest[2 .. ^1]

proc sendErrorWords(why: string): string =
  ## The screen's `send_error_words`: Telegram's own strings mapped, a flood
  ## wait said as such, anything else shortened (as inert text).
  let i = why.find("Too Many Requests: retry after ")
  if i >= 0:
    var n = ""
    for ch in why[i + "Too Many Requests: retry after ".len .. ^1]:
      if ch in Digits: n.add ch else: break
    if n != "": return "Telegram asked to wait " & n & " s before sending more"
  for (k, v) in sendErrors:
    if k in why: return v
  "\u2068" & plainField(why, 60) & "\u2069"

proc backInQueueWords*(reasons: string): string =
  ## Why a post is back in the queue after a send attempt, in the screen's
  ## words (review.py `_back_in_queue`): the newest reason part that says so.
  ## "" when none does. A send the bot was stopped in comes first, wherever its
  ## part sits: `withProblem` folds a repeat into its earlier part, so a later
  ## failure can sit after a newer interruption, and missing this warning could
  ## send the post twice.
  let parts = reasons.split("; ")
  for p in parts:
    if "the bot stopped while sending it" in p:
      return "The bot stopped while sending this, so it may already be in your channel: " &
             "check the channel before sending it again."
  for i in countdown(parts.high, 0):
    let part = parts[i].strip
    let held = part.afterLead("not posted")
    if held != "":
      var words = "\u2068" & plainField(held, 60) & "\u2069"
      for (k, v) in heldBackWords:
        if held.startsWith(k): words = v
      return "Not sent: " & words & ". It's back in the review queue."
    var failed = part.afterLead("could not send")
    if failed == "": failed = part.afterLead("error")
    if failed != "":
      return "Sending failed: " & sendErrorWords(failed) & ". It's back in the review queue."
  ""

proc render*(c: Controller, r: Review): tuple[text, markup: string] =
  ## The review message as it should look now: buttons while it waits, then
  ## the decision, with Undo as long as the screen could undo it: an approval
  ## the bot hasn't started sending, a match or a discard (#76).
  if r.status == "pending":
    # pending with a decision time: back from a send attempt (an undo clears
    # it), so say why before Send is offered again
    let back = if r.decidedAt != 0: backInQueueWords(r.reasons) else: ""
    if back == "": return (reviewNotice(r.role, r.chatTitle, r.link, buttonsHint), c.reviewKeyboard(r.id))
    return (reviewNotice(r.role, r.chatTitle, r.link, hint = "") & "\n\n" & back & "\n" & buttonsHint,
            c.reviewKeyboard(r.id))
  let undoable = r.status in ["to_send", "kept", "discarded"]
  (reviewNotice(r.role, r.chatTitle, r.link, hint = "") & "\n\n" & c.decisionLine(r),
   if undoable: c.undoKeyboard(r.id, r.status) else: "")

proc editChecked(c: Controller, chat, message: int64, look: tuple[text, markup: string]): Future[Fetched] {.async.} =
  var params = @{"chat_id": $chat, "message_id": $message, "text": clip(look.text, maxReply),
                 "disable_web_page_preview": "true"}
  # no reply_markup: Telegram takes the buttons away
  if look.markup != "": params.add ("reply_markup", look.markup)
  result = await c.callChecked("editMessageText", params)

proc edit(c: Controller, chat, message: int64, look: tuple[text, markup: string]) {.async.} =
  discard await c.editChecked(chat, message, look)

proc answer(c: Controller, queryId, text: string) {.async.} =
  await c.callQuietly("answerCallbackQuery", @{"callback_query_id": queryId, "text": text})

proc forget(c: Controller, review: int64) =
  var keep: seq[OpenUndo]
  for o in c.open:
    if o.review != review: keep.add o
  c.open = keep
  try: c.st.deleteMeta(openKeyPrefix & $review)
  except CatchableError: discard

proc keepOpen(c: Controller, o: OpenUndo) =
  ## Follow a decided review's message (kept in meta, so a restart follows it too).
  c.open.add o
  try: c.st.setMeta(openKeyPrefix & $o.review,
                    &"{o.chat}:{o.message}:{o.decision}:{o.since}:{(if o.shownDue: 1 else: 0)}")
  except CatchableError as e: c.say "   (bot: " & e.msg.splitLines()[0] & ")"

proc loadOpen*(c: Controller) =
  ## At start-up: the review messages the last run was following. A damaged
  ## row is logged and removed; one that can't be removed doesn't stop the
  ## rest. Never raises.
  var keys: seq[string]
  try: keys = c.st.metaKeys(openKeyPrefix)
  except CatchableError as e:
    c.say "   (bot: could not read the followed messages: " & e.msg.splitLines()[0] & ")"
    return
  for key in keys:
    try:
      let parts = c.st.getMeta(key).split(':')
      var o: OpenUndo
      var ok = parts.len == 5
      if ok:
        try:
          o = OpenUndo(review: parseBiggestInt(key[openKeyPrefix.len .. ^1]),
                       chat: parseBiggestInt(parts[0]), message: parseBiggestInt(parts[1]),
                       decision: parts[2], since: parseBiggestInt(parts[3]), shownDue: parts[4] == "1")
        except ValueError: ok = false
      if ok: c.open.add o
      else:
        c.say "   (bot: a damaged followed-message row was skipped: " & key & ")"
        c.st.deleteMeta(key)
    except CatchableError as e:
      c.say "   (bot: could not read or remove the followed-message row " & key & ": " &
            e.msg.splitLines()[0] & ")"

proc toast(decision: string, dryRun: bool): string =
  case decision
  of "to_send": (if dryRun: "Approved (dry run: never sent)" else: "Approved")
  of "kept": "Kept as a match, not sent"
  else: "Discarded"

proc permanent(r: Fetched): bool =
  ## An edit Telegram will never take: a 4xx other than 429 (the message is
  ## gone or can't be edited, the bot was blocked, the token revoked).
  r.status in 400 .. 499 and r.status != 429

proc waitAfter429(c: Controller, r: Fetched) =
  ## After a 429 on an edit: no followed message is edited before Telegram's
  ## wait is over, counted from when the answer came.
  if r.status == 429: c.editsPausedUntil = c.mono() + retryAfterMs(r, maxBackoffMs)

proc pressEdit(c: Controller, chat, message, review: int64, look: tuple[text, markup: string],
               since: int64) {.async.} =
  ## The edit after a press. If it fails for now, the message is followed
  ## with an unknown look (decision ""), so the next tick shows it again;
  ## if it can never work, the follow ends.
  let sent = await c.editChecked(chat, message, look)
  if sent.ok: return
  c.waitAfter429(sent)
  if sent.permanent:
    c.forget(review)
    return
  var mine = true
  for o in c.open:
    if o.review == review and o.since != since: mine = false   # a later press follows it now
  if mine:
    c.forget(review)
    c.keepOpen OpenUndo(chat: chat, message: message, review: review, decision: "", since: since)

proc decide(c: Controller, queryId: string, chat, message: int64, p: Press, r: Review) {.async.} =
  if not c.st.decideReview(p.id, p.decision, undoSeconds = c.undoSeconds()):
    let (found, now) = c.st.reviewById(p.id)
    await c.answer(queryId, "Already decided: it is " & (if found: plain(now.status) else: plain("")))
    if found: await c.edit(chat, message, c.render(now))
    return
  var note = ""
  try: writeLabel(r.chatId, r.msgId, r.text, p.decision, c.labelsFile)
  except CatchableError as e:
    note = " (its corpus label wasn't saved)"
    c.say &"   (bot: the corpus label for {r.chatTitle} #{r.msgId} wasn't saved: {e.msg.splitLines()[0]})"
  let (_, now) = c.st.reviewById(p.id)
  c.say &"🔘 {r.chatTitle} #{r.msgId}: {plain(now.status)} (from your bot's buttons)"
  let look = c.render(now)
  c.forget(p.id)
  c.keepOpen OpenUndo(chat: chat, message: message, review: p.id, decision: p.decision, since: now.decidedAt)
  await c.answer(queryId, toast(p.decision, c.dryRun) & note)
  await c.pressEdit(chat, message, p.id, look, now.decidedAt)

proc undo(c: Controller, queryId: string, chat, message: int64, p: Press, r: Review) {.async.} =
  if r.status != p.decision:
    c.forget(p.id)
    let why = if r.status in ["sending", "sent"]: "Too late to undo: it is " else: "Can't undo: it is now "
    await c.answer(queryId, why & plain(r.status))
    await c.edit(chat, message, c.render(r))
    return
  if not c.st.undoReview(p.id, p.decision):
    c.forget(p.id)
    let (found, now) = c.st.reviewById(p.id)
    await c.answer(queryId, "Too late to undo: it is " & (if found: plain(now.status) else: plain("")))
    if found: await c.edit(chat, message, c.render(now))
    return
  c.forget(p.id)
  var note = ""
  try: removeLabel(r.chatId, r.msgId, c.labelsFile)
  except CatchableError as e:
    note = " (its corpus label couldn't be removed)"
    c.say &"   (bot: the corpus label for {r.chatTitle} #{r.msgId} couldn't be removed: {e.msg.splitLines()[0]})"
  c.say &"🔘 {r.chatTitle} #{r.msgId}: back in the review queue (Undo in your bot)"
  let (_, now) = c.st.reviewById(p.id)
  await c.answer(queryId, "Back in the review queue" & note)
  await c.pressEdit(chat, message, p.id, c.render(now), c.now())

proc ignore(c: Controller) =
  ## Someone else: no answer, and only a count in the log (1, 2, 4, 8 ...).
  inc c.ignored
  if (c.ignored and (c.ignored - 1)) == 0:
    c.say &"   (bot: ignored {c.ignored} message(s) or button press(es) from other Telegram accounts so far)"

proc fromOwner(c: Controller, fromId, chat: int64): bool =
  let owner = c.ownerId
  owner != 0 and fromId == owner and chat == owner

proc handleCallback*(c: Controller, q: JsonNode) {.async.} =
  let chat = q{"message", "chat", "id"}.getBiggestInt
  if not c.fromOwner(q{"from", "id"}.getBiggestInt, chat):
    c.ignore()
    return
  let queryId = q{"id"}.getStr
  let message = q{"message", "message_id"}.getBiggestInt
  let (ok, p) = parsePress(q{"data"}.getStr)
  if not ok or c.st.getMeta(buttonKeyPrefix & $p.id) != p.token:
    await c.answer(queryId, noLongerWorks)
    return
  let (found, r) = c.st.reviewById(p.id)
  if not found:
    await c.answer(queryId, "This post is no longer in the review queue")
    return
  if p.undo: await c.undo(queryId, chat, message, p, r)
  else: await c.decide(queryId, chat, message, p, r)

proc following(c: Controller, review: int64): bool =
  for o in c.open:
    if o.review == review: return true

proc tick*(c: Controller) {.async.} =
  ## Bring each followed review message up to date: when its status changed
  ## (the bot claimed or sent the post, a send failed, the screen undid it),
  ## and once when an approval's window closes. Each row is read again just
  ## before its edit. A message is followed for an hour after its decision,
  ## and longer while its post is being sent. An edit that fails for now is
  ## tried again at the next tick (after a 429, once Telegram's wait is
  ## over), within that hour; one Telegram will never take (a 4xx: the
  ## message is gone or can't be edited, the bot was blocked) ends the follow.
  let at = c.now()
  var todo: seq[(OpenUndo, Review)]
  var keep: seq[OpenUndo]
  var drops: seq[int64]
  for o in c.open:
    var (found, r) = (false, Review())
    try: (found, r) = c.st.reviewById(o.review)
    except CatchableError:
      keep.add o                             # can't tell now: try again next tick
      continue
    let waiting = o.decision in ["to_send", "sending"] or r.status in ["to_send", "sending"]
    if not found: drops.add o.review
    elif at - o.since > maxFollowSeconds: drops.add o.review     # never longer than a day
    elif at - o.since > followSeconds and not waiting:
      drops.add o.review                     # the hour is over, failed edits included
    elif r.status != o.decision: todo.add (o, r)
    elif o.decision == "to_send" and not o.shownDue and at >= c.windowEnd(r): todo.add (o, r)
    else: keep.add o
  c.open = keep
  for id in drops: c.forget(id)
  for (o, before) in todo:
    try:
      discard before
      if c.following(o.review): continue     # a press meanwhile follows it afresh
      if c.mono() < c.editsPausedUntil:      # Telegram asked to wait: next tick
        c.keepOpen o
        continue
      # read again: an earlier edit's wait may have let the row change since `before`
      var (found, r) = (false, Review())
      try: (found, r) = c.st.reviewById(o.review)
      except CatchableError:
        c.keepOpen o                         # can't tell now: try again next tick
        continue
      if not found:
        c.forget(o.review)
        continue
      let wait = editGapMs - (c.mono() - c.lastEdit.getOrDefault(o.chat, low(int64) div 2)).int
      if wait > 0: await sleepAsync(min(wait, editGapMs))   # about one edit a second per chat
      let sent = await c.editChecked(o.chat, o.message, c.render(r))
      c.lastEdit[o.chat] = c.mono()
      if c.following(o.review): discard      # decided again during the edit
      elif not sent.ok:
        c.waitAfter429(sent)
        if sent.permanent: c.forget(o.review)   # Telegram will never take it
        else: c.keepOpen o                   # shown as before: tried again next tick
      else:
        var n = o
        n.decision = r.status
        if r.decidedAt != 0: n.since = r.decidedAt
        n.shownDue = r.status == "to_send" and at >= c.windowEnd(r)
        let age = at - n.since
        if age <= maxFollowSeconds and (r.status in ["to_send", "sending"] or
                                        (r.status != "sent" and age <= followSeconds)): c.keepOpen n
        else: c.forget(o.review)
    except CatchableError as e: c.say "   (bot: " & e.msg.splitLines()[0] & ")"

proc openUndos*(c: Controller): int = c.open.len

# ------------------------------------------------------------- the commands

proc clean(s: string, n: int): string =
  ## Outside text (a chat's name, an alert) as one inert line, isolated so its
  ## direction doesn't reorder ours (MSG2).
  "⁨" & plainField(s, n) & "⁩"

proc connectionWords(c: Controller): string =
  var conn, ready = ""
  try:
    conn = c.st.getMeta("connection")
    ready = c.st.getMeta("sending_ready")
  except CatchableError: discard
  result = case conn
    of "ready": "running, connected to Telegram"
    of "updating": "running, connected to Telegram and catching up on what it missed"
    of "connecting", "connectingtoproxy": "running, connecting to Telegram"
    of "waitingfornetwork": "running, waiting for the network"
    of "starting": "running, starting up"
    of "logged out": "running, but logged out of Telegram: run telenotify login"
    else: "running, not connected to Telegram yet"
  if not c.dryRun and conn in ["ready", "updating"] and ready != "1":
    result.add " (still reading the backlog: approved posts are sent once it's done)"

proc statusText*(c: Controller): string =
  ## /status: running and connected, the mode, the version, what's waiting,
  ## the last alert.
  var lines = @["tele-notify: " & c.connectionWords()]
  lines.add(if c.dryRun: "Mode: dry run (nothing is sent to your channel)"
            else: "Mode: real (matches go to your channel)")
  lines.add "Version: " & c.version
  let pending = c.st.pendingReviews().len
  let approved = c.st.approvedReviews().len
  lines.add &"Waiting for review: {pending}" &
            (if approved > 0: &" (and {approved} approved, waiting to be sent)" else: "")
  let a = c.st.lastAlert()
  if a.at == 0: lines.add "Last alert: none"
  else: lines.add "Last alert, " & fromUnix(a.at).local.format("yyyy-MM-dd HH:mm") & ": " & clean(a.text, 300)
  lines.join("\n")

proc counts(rows: seq[StatRow]): string =
  var t: array[4, int]
  for r in rows:
    for i in 0 .. 2: t[i] += r.verdicts[i]
    t[3] += r.forwarded
  &"{t[0]} publish, {t[1]} review, {t[2]} reject; {t[3]} forwarded"

proc statsText*(c: Controller): string =
  ## /stats: today's and the last 7 days' counts, as `telenotify stats`, and
  ## the busiest chats.
  let at = c.now()
  let day = fromUnix(at).local
  let midnight = dateTime(day.year, day.month, day.monthday, zone = local()).toTime.toUnix
  let today = c.st.statsSince(midnight)
  let week = c.st.statsSince(at - 7 * 86400)
  var lines = @["Numbers" & (if c.dryRun: " (dry run: nothing is forwarded)" else: "") & ":",
                "Today (since midnight): " & counts(today),
                "Last 7 days: " & counts(week),
                &"Waiting for review: {c.st.pendingReviews().len}"]
  if week.len > 0:
    lines.add "Last 7 days by chat:"
    for i, r in week:
      if i >= statsChats:
        lines.add &"… and {week.len - statsChats} more (telenotify stats lists them all)"
        break
      lines.add "• " & clean(r.chat, 40) & ": " & counts(@[r])
  lines.join("\n")

proc helpText*(c: Controller): string =
  let wait = c.undoSeconds()
  "This bot tells you about tele-notify's posts, and takes these commands:\n" &
  "/status: is it running, dry run or real, its version, what's waiting\n" &
  "/stats: today's and the last 7 days' numbers\n" &
  "/help: this list\n\n" &
  "Posts for review come with buttons. Send: it goes to your channel" &
  (if wait > 0: &" after {wait} s, and Undo takes it back until then" else: " right away") &
  ". Match, don't send: a match that's already in your channel. Discard: not a match.\n" &
  "Settings and keywords: the terminal screen. To turn these buttons and commands off: " &
  "\"bot_control\": false in config.json."

proc reply(c: Controller, chat: int64, text: string) {.async.} =
  await c.callQuietly("sendMessage", @{"chat_id": $chat, "text": clip(text, maxReply),
                                       "disable_web_page_preview": "true"})

proc handleMessage*(c: Controller, m: JsonNode) {.async.} =
  let chat = m{"chat", "id"}.getBiggestInt
  if not c.fromOwner(m{"from", "id"}.getBiggestInt, chat):
    c.ignore()
    return
  let words = m{"text"}.getStr.strip.splitWhitespace
  var cmd = if words.len > 0: words[0].toLowerAscii else: ""
  let at = cmd.find('@')                # /status@your_bot
  if at > 0: cmd = cmd[0 ..< at]
  let text = case cmd
    of "/status": c.statusText()
    of "/stats": c.statsText()
    of "/help", "/start": c.helpText()
    else: "I only know /status, /stats and /help."
  await c.reply(chat, text)

proc handleUpdate*(c: Controller, u: JsonNode) {.async.} =
  if u.hasKey("callback_query"): await c.handleCallback(u["callback_query"])
  elif u.hasKey("message"): await c.handleMessage(u["message"])

proc setCommands*(c: Controller) {.async.} =
  ## The bot's menu (MSG4), for your chat only; once your user id is known.
  if c.commandsSet: return
  let owner = c.ownerId
  if owner == 0: return
  let commands = %*[{"command": "status", "description": "Is it running, and what's waiting"},
                    {"command": "stats", "description": "Today's and the last 7 days' numbers"},
                    {"command": "help", "description": "What this bot does"}]
  let r = await c.call("setMyCommands", @{"commands": $commands,
                                          "scope": $(%*{"type": "chat", "chat_id": owner})})
  if r.ok:
    c.commandsSet = true
    c.commandsFailing = false
  elif not c.commandsFailing:          # once until it works (it's tried after each poll)
    c.commandsFailing = true
    c.say &"   (bot: could not set its command menu: {reason(r)}. Trying again after each poll)"

# ------------------------------------------------------------- the polling

proc pollOnce*(c: Controller): Future[int] {.async.} =
  ## One getUpdates, and each update handled. Returns how long to wait
  ## before the next one, in ms (0: at once).
  # The first poll of a run asks without an offset and without waiting: an
  # offset ahead of Telegram's numbering (another bot, or Telegram starting
  # again after a quiet week) would confirm, and so lose, every new update.
  let peek = not c.peeked
  var params = @{"timeout": (if peek: "0" else: $c.pollSeconds),
                 "allowed_updates": """["message","callback_query"]"""}
  let saved = c.st.getMeta(c.offKey)
  if not peek and saved != "": params.add ("offset", saved)
  let r = await c.call("getUpdates", params, poll = true)
  if c.stop[]: return 0       # stopping: these updates come again at the next start
  var updates: JsonNode
  var why = ""
  if r.ok:
    try:
      let j = parseJson(r.body)
      if j{"ok"}.getBool and j{"result"} != nil and j["result"].kind == JArray: updates = j["result"]
      else: why = "Telegram's answer wasn't a list of updates"
    except CatchableError: why = "Telegram's answer wasn't JSON"
  else:
    why = reason(r)
    if r.status == 409:
      why = "another program reads this bot's updates (a second telenotify run with the same " &
            "notify_bot_token, or a webhook): " & why
  if why != "":
    let wait = if r.status == 429: max(retryAfterMs(r, maxBackoffMs), c.backoffMs) else: c.backoffMs
    if not c.failing:
      c.say &"   (bot buttons and commands: could not read your bot's chat: {why}. Trying again, " &
            "less often while it fails)"
      c.failing = true
    c.backoffMs = min(c.backoffMs * 2, maxBackoffMs)
    return wait
  if c.failing:
    c.say "   (bot buttons and commands: reading your bot's chat again)"
    c.failing = false
  c.backoffMs = firstBackoffMs
  if not c.commandsSet: await c.setCommands()
  var skipBelow = 0'i64
  if peek:
    c.peeked = true
    if saved != "":
      var s = 0'i64
      try: s = parseBiggestInt(saved)
      except ValueError: discard
      # Updates below the saved number are ones handled before the last stop
      # but not confirmed yet; the last one handled (s - 1) is always among
      # them. Without it, and nothing at or above s, Telegram's numbering
      # isn't ours any more: drop the saved number and handle them.
      var lastHandled, above = false
      for u in updates:
        let id = u{"update_id"}.getBiggestInt
        if id == s - 1: lastHandled = true
        if id >= s: above = true
      if updates.len == 0:
        c.st.deleteMeta(c.offKey)          # nothing waiting: nothing to confirm
      elif s > 0 and not lastHandled and not above:
        c.say "   (bot buttons and commands: the saved update number " & $s & " was ahead of " &
              "Telegram's (a new bot, or Telegram numbering again after a quiet week): it was dropped)"
        c.st.deleteMeta(c.offKey)
      else: skipBelow = s
  elif updates.len == 0 and saved != "":
    c.st.deleteMeta(c.offKey)              # that poll confirmed everything handled
  for u in updates:
    if c.stop[]: break
    let id = u{"update_id"}.getBiggestInt
    if id < skipBelow: continue            # handled before the last stop
    c.st.setMeta(c.offKey, $(id + 1))   # first: an update that fails isn't handled again and again
    c.busy = true
    try: await c.handleUpdate(u)
    except CatchableError as e: c.say "   (bot: an update failed: " & e.msg.splitLines()[0] & ")"
    finally: c.busy = false
  return 0

proc pruneTokens*(c: Controller) =
  ## Forget the button tokens of reviews sent over 7 days ago, or gone.
  ## Never raises.
  try:
    let old = c.now() - keepTokensDays * 86400
    for key in c.st.metaKeys(buttonKeyPrefix):
      var id = 0'i64
      try: id = parseBiggestInt(key[buttonKeyPrefix.len .. ^1])
      except ValueError: discard
      let (found, r) = c.st.reviewById(id)
      # Undo stays possible for a match or a discard, as in the screen: only a
      # sent post's token goes
      if not found or (r.status == "sent" and r.decidedAt < old):
        c.st.deleteMeta(key)
  except CatchableError as e: c.say "   (bot: could not clear old button tokens: " & e.msg.splitLines()[0] & ")"

proc pause(c: Controller, ms: int) {.async.} =
  var left = ms
  while left > 0 and not c.stop[]:
    await sleepAsync(min(left, 500))
    left -= 500

proc windows(c: Controller) {.async.} =
  while not c.stop[]:
    try: await c.tick()
    except CatchableError: discard
    await c.pause(1000)

proc run*(c: Controller) {.async.} =
  ## Read your bot's chat until `stop`. Never raises.
  c.pruneTokens()
  c.loadOpen()        # what the last run was following: brought up to date by the first tick
  asyncCheck c.windows()
  while not c.stop[]:
    var wait = 0
    try: wait = await c.pollOnce()
    except CatchableError as e:
      if not c.failing:
        c.say "   (bot buttons and commands: " & e.msg.splitLines()[0] & ". Trying again, less often while it fails)"
        c.failing = true
      wait = c.backoffMs
      c.backoffMs = min(c.backoffMs * 2, maxBackoffMs)
    if wait > 0: await c.pause(wait)

proc finish*(c: Controller, timeoutMs = 3000) {.async.} =
  ## At a stop: let the update being handled finish (at most `timeoutMs`).
  c.stop[] = true
  var waited = 0
  while c.busy and waited < timeoutMs:
    await sleepAsync(20)
    waited += 20
