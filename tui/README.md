# tele-notify terminal screen

A live screen for the bot, built with [Textual](https://github.com/Textualize/textual): open it any time from a terminal and close it again; the bot keeps running either way. Keyboard and mouse both work.

| Tab | Key | What it does |
|---|---|---|
| Dashboard | `1` | Is the bot running and connected, dry run or real; start / stop / restart it (`s` opens the Service menu, named under the Bot box: the arrows and `enter` or a click pick Start, Stop or Restart, `esc` closes it; or the buttons; each asks first, and while one runs the menu's items are off and it says why); how many posts were judged, published, sent for review, rejected and forwarded over a period you pick, with a chart and the numbers per channel (see below); a live feed of what it just judged; alerts; channels that blocked you or went silent |
| Review | `2` | The review queue: read each unsure post and send (`s`) or discard (`d`) it, or press `k` ("match, don't send") for a post that is a match but already reached your channel another way, for example the old bot forwarded it: it is labelled a match and the bot never sends it. For a moment after a post appears these keys wait (Send, Match and Discard are greyed meanwhile), so a double tap can't decide the next post unread. An approved post waits 30 seconds before the bot sends it (`undo_seconds` in Settings → Bot: 0 turns this off, at most 600), counted down at the top ("sent to the channel in 23 s (u undoes)"); `u` undoes the last choice until the bot starts sending it, and once the bot has handed it to Telegram the screen says so ("handed to Telegram for the channel"; a later refusal comes as an alert) and offers no undo. If the bot isn't running, the screen says the post will be sent when the bot starts, and counts nothing down. In History (`h`), `u` undoes the choice under the cursor, any that isn't sent yet (a discard, a match, or an approval still waiting: "sends in N s", "sending soon", or "waits for bot" in the status column), including choices made with `telenotify review`; the cursor and the scroll position stay put when the list changes, and when another row comes under the cursor (after an undo, say) `u` waits a moment, as `s` and `d` do, so a double tap undoes one choice only; `o` opens the link, `r` shows what the filter read from links, `y` copies the post's text. Every choice is also saved as a test label (`~/.local/share/tele-notify-corpus/review-labels.jsonl`): send and `k` as a match, discard as not a match. If a label can't be saved (on a server whose `~/.local/share` belongs to root, say), your decision still is, and the note says which folder, why and what to do. If a discard's or a match's label couldn't be saved, fix the folder, then undo it in History and decide again; an approval's label is lost (it is sent long before the folder is fixed), and the next ones are kept once it is. Labels saved on a server reach this machine with `telenotify labels pull USER@HOST [ssh options]`. A pull doesn't carry undos made on the server, and keeps the label here when both were decided in the same second. In a dry run nothing is ever forwarded: send only records your choice, and the screen says so |
| Search | `3` | Search everything the bot judged and see why; re-judge a post with the current settings (`j`, or `J` to follow links); paste any post to try it (`p`); `y` copies the selected post's text. Searching a very large state file shows "searching…" and never freezes the screen; keys typed meanwhile (`down`, `j`) act on the results when they arrive |
| Settings | `4` | Edit keywords, places, watched chats (by name), the target chat and the bot options; test a change on the corpus before saving (`t`); save (`ctrl+s`) with a backup, then restart the bot to apply it (offered only while it runs). Lists are explained below |

`ctrl+r` refreshes the tab, `ctrl+q` quits (it asks first if Settings has unsaved changes). With the focus on the tab bar, the shown tab's own keys still work (on the Dashboard `s`, `p`, `v`...; on Review `s` is still Send). On Dashboard and Review, pressing the key of the tab already shown moves the focus to its main list (the live feed; the review queue or History) instead of the tab bar; on the Dashboard, focus already inside the tab stays where it is. `y` (in Review and Search, listed in the keys panel) copies the open post's text as a mouse selection of it would: in reading order, without direction controls, direction marks or invisible characters such as the soft hyphen (so a link pastes exactly). It goes to the terminal's clipboard (OSC 52) and, unless the screen runs over ssh, also through `wl-copy`, `xclip` or `xsel`. The note says "Copied" only when that program took it and your terminal is on this machine; inside tmux, which can be attached from elsewhere, it asks tmux who attached (with two clients attached at once, the one that attached last), and if tmux can't say, the note says "Copied to this computer's desktop clipboard". Otherwise it says the text was sent to your terminal, which may block it. The command palette (`ctrl+p`) offers the two themes whose colours are checked, `textual-dark` and `textual-light`.

**Letter keys can be turned off** (Settings, the Screen tab, "letter keys"): then no single-letter shortcut (such as `s`, `p`, `y`, `D`) does anything, and the footer, the keys panel and the buttons stop naming them. The ctrl keys, the number keys, `esc`, `enter`, `space`, the arrows and the dialogs' `y` / `n` keep working, and boxes you type in still take every letter. Each letter key's action is also in the command palette (`ctrl+p`, for example "Search: Paste a post"), so nothing is out of reach, and so is the switch itself ("Letter keys: turn off" / "Letter keys: turn on"). While they're off, the header starts with "letter keys off (ctrl+p)", the notes name buttons instead of keys (Review's "(Undo undoes)"), and the first letter press that would have been a shortcut says "Letter keys are off: ctrl+p → Letter keys: turn on" (once, not on every press). It is on by default. If a Textual version ever stops letting the screen turn them off, the switch is greyed and says so, and the letter keys stay on. This is the screen's own setting, not the bot's: it applies at once and is kept in `screen.json` beside `config.json` (not saved with `ctrl+s`).

**Questions before something happens** (stop, start or restart the bot, quit with unsaved changes, throw away edits): the dialog opens on Cancel, so `enter` or `esc` never acts by accident. The button that acts says what it does ("Stop the bot", "Quit") and is red when it loses something. A press in the first half second after the dialog appears is ignored, with "Ignored, too soon. Read the question, then confirm.", so a double click or a key held from the step before can't confirm. The Service menu (`s`) opens at the top of the screen, so a double or triple click on one of its rows can't land on the confirm's button that acts.

### The tab table

What each tab is for, used by the [UI and UX policy](../docs/UI-UX-POLICY.md) (rules R1, R2, R13 and R14). Approved by the owner on 2026-11-18. Rows say what must be true; today's gaps are listed in the first audit.

| Tab | Main tasks | Must be visible at 80 × 24 (no scrolling, no focus change) | Main action: key / click |
|---|---|---|---|
| Dashboard | see whether the bot is healthy; start / stop / restart it; check alerts; read the numbers for a period (pick it) | service state (running / stopped) and the Start, Stop and Restart buttons; dry run or real; Telegram connection; pending reviews; alert count and age of the last one (or "no alerts"); the period name and its judged / publish / review / reject / forwarded counts. Amended 2026-11-20: under 100 columns (so at 80 × 24) the period name and counts are one `v` away, because the Bot box takes the whole width; the owner's answer, asked how narrow windows should work: "One box, v flips (Recommended)" | `p` picks the period (in a narrow window it shows the Activity box first) / click the period picker |
| Review | read the next unsure post and decide: send, discard, match no send (`k`), undo; open its link | dry run or real; how many are waiting; the post's chat, reasons and the start of its text; the Send, Match no send and Discard buttons, and Undo after a decision | `s` sends / click Send |
| Search | find a judged post and see why it got its verdict; re-judge it | the search box; the first results with their verdicts; the chosen result's verdict and reasons | typing in the search box searches / click a result row opens it |
| Settings | add, edit or delete a keyword; watch or unwatch a chat; save or revert; test on the corpus | the saved / unsaved marker and the problem and warning counts in the status bar ("no problems" when there are none; missing API keys count as a problem and are listed under Bot; the bar names the section when all the problems are in one, as in "1 problem (Bot)", and a section with problems or warnings has " !" on its tab); Save, Test, Revert; in the list sections: the list picker, the chosen list, Edit / Delete / Add; in Chats: the chat table | `ctrl+s` saves / click Save |

### Numbers over a period

In a window under 100 columns the Bot and Activity boxes don't fit side by side, so the Dashboard shows one at a time, full width: the Bot box first, and `v` flips to Activity and back. `p` and `d` show the Activity box first, and it stays shown afterwards so you see the result. `s` shows the Bot box first, where the service action's result appears. If the box you flip away from had the focus, the focus moves to the box now shown. In a window under 30 rows the post details under the live feed take less room, so the feed keeps some rows. Both sizes are the window's. Reading the numbers in a narrow window costs one more step (`v`, or `p` straight away): that is the owner's choice, so that every Bot row and the Start / Stop / Restart buttons fit at 80 × 24.

The Activity box on the Dashboard counts posts over a period: today, the last 7 days (the default), the last 30 days, this month, this year, all time (since the first post the bot judged; the date is shown under the box) or a custom range. Press `p` (or click the picker) to choose one; press `d` (or click `Dates…`, or pick "Custom range…") to type a start and end day as `YYYY-MM-DD`. Both days are included, whole, in local time. Every period is made of whole local days: "the last 7 days" is today and the 6 days before it, from midnight, so it can cover up to a day more than `telenotify stats 7`, which counts the last 7 × 24 hours. If the first post's time in the state file is unreadable, all time says "start unknown" and starts at the earliest readable one. Picking "Custom range…" again while a custom range is shown opens the dates form again. The per-channel table (`c`) follows the same period.

"Forwarded" is what reached your channel: posts published straight away plus reviews you approved once the bot has sent them (not pending, discarded or only kept ones). A dry run forwards nothing. An album counts as one post.

The chart shows one bar per day while the period fits (up to 46 days), then per week, month or year. Each series has its own fill as well as its colour, in the theme's colours: █ publish, ▚ review, ▌ reject (the header above the numbers repeats them); a bar's top cell keeps its exact height and is told apart by colour only. The numbers come from the bot's state file, which keeps a row for every judged post for good (only the post text is cleared after `keep_text_days`), so they survive restarts. Over a long period on a very large state file (a million posts takes about a second) the numbers are counted again at most once a minute instead of every few seconds.

### Editing a keyword list (Settings)

Pick a list on the left, then work in the list on the right:

- **Pick an item**: click it, or use the arrow keys. In the filter box, type part of a word to narrow the list, then press down or enter to move into it (in the filter box, delete and backspace only edit the filter text).
- **Delete**: `del` or `x` on the picked item, or the Delete button.
- **Edit**: `enter` or a double click on the item, or the Edit button; change the text in the bottom box and press enter (`esc` cancels).
- **Add**: `a` or the Add button (or click the bottom box), type the word and press enter.
- **Duplicates**: a list with the same word twice (ignoring case and spacing) gets a warning naming the list and the word. `D` (shift+d, outside a text box) or the Remove duplicates button keeps the first spelling of each word in every list (except the job sites list, where only the lower-case spelling works: delete the wrong one yourself).

Nothing is written until you save with `ctrl+s`.

## Install and run

`deploy/install.sh` (at the top of the repository) installs it with the bot. Then:

```bash
telenotify-tui             # the real bot
telenotify-tui --dry-run   # the dry run
```

It finds the config the way the bot does: `--config FILE` if given, else `$TELENOTIFY_CONFIG`, else `~/.config/tele-notify/config.json`, else `./config.json`. For working on the screen itself: `cd tui && python3 -m venv .venv && .venv/bin/pip install -e '.[dev]'`, then `.venv/bin/telenotify-tui`.

To remove it, see [Uninstall](../README.md#uninstall) in the main README; what the screen does and doesn't support for accessibility is in its [Accessibility](../README.md#accessibility) section.

`"dry_run": true` in config.json also means the dry run, as it does for the bot. The state file is worked out once at start from `data_dir` (blank means `~/.local/share/tele-notify`; a relative path is relative to the config file's folder), so after changing `data_dir` or `dry_run` in Settings, reopen the screen.

### Arabic and other right-to-left text

Terminals draw each line left to right in the order the characters are stored, so on its own an Arabic sentence would come out with its words in the wrong order. The screen puts right-to-left text in order itself: each paragraph is wrapped first and then reordered line by line, Arabic paragraphs are right-aligned, mixed Arabic / English / numbers land in the right places, brackets are mirrored, and emoji and accents stay whole. Terminals differ in what they do with Arabic, so there are three modes:

| Mode | For | What the screen does |
|---|---|---|
| `full` | most terminals: Alacritty, xterm, GNOME Terminal, Ptyxis (VTE) | puts every line in visual order and joins the letters itself. While it is open it switches the terminal to *explicit* bidi mode (`ESC [ 8 l`, from the [Terminal-WG BiDi recommendation](https://terminal-wg.pages.freedesktop.org/bidi/)) so VTE doesn't reverse the text again, and back to the usual *implicit* mode (`ESC [ 8 h`) when it closes, also after a crash. Terminals that don't know the mode ignore it |
| `words` | kitty | kitty joins the letters and draws each Arabic word right to left by itself, but keeps the words in stored order (its `force_ltr` docs: "HELLO WORLD" in an RTL script shows as "WORLD HELLO"). So only the word order is changed, and each word is left for kitty to draw. Nothing is sent to the terminal |
| `off` | a terminal whose own bidi you prefer | text as stored, the terminal left alone |

The mode is picked by itself: `words` in kitty (`TERM=xterm-kitty`, which ssh passes on, or `$KITTY_WINDOW_ID` inside a tmux or screen started from kitty; another terminal started from a kitty shell inherits `$KITTY_WINDOW_ID` too, so on its own it doesn't count), `full` anywhere else. An unknown `TELENOTIFY_BIDI` value is reported when the screen starts, and the automatic choice is used. To choose:

```bash
TELENOTIFY_BIDI=words .venv/bin/telenotify-tui --config:/path/to/config.json   # full, words, off or auto
.venv/bin/telenotify-tui --config:/path/to/config.json --bidi=words            # the flag wins over the variable
.venv/bin/telenotify-tui --config:/path/to/config.json --no-bidi               # the same as --bidi=off
```

- With `force_ltr yes` in kitty.conf kitty draws cells as they are: use `--bidi=full` there.
- Inside tmux or screen the `ESC [ 8 l` switch doesn't reach the outer terminal, and the auto choice only sees tmux's `TERM`. In tmux inside GNOME Terminal or Ptyxis, VTE then reorders the screen's already-ordered text again: use `--bidi=off` there and let VTE do it. Elsewhere, if Arabic looks reversed, pick the mode yourself.
- kitty shapes the text between spaces and emoji as one piece in one direction, so a word that starts with Arabic and ends with Latin letters with no space between ("بايثونPython" in an Arabic sentence) can't come out right there.
- If the screen is killed hard (`kill -9`) in `full` mode and Arabic in that terminal looks wrong afterwards, `printf '\e[8h'` restores it.
- Selecting a post with the mouse and copying it gives the text as stored (reading order, plain letters), not the drawn order. Short values in tables and headers copy as drawn.
- Fields you type into (keyword entry, the paste box) are not reordered: they show text in stored order so the cursor stays where you type.

It finds the `telenotify` program at `$TELENOTIFY_BIN`, next to the config (a build you're trying out), or on `$PATH` (`~/.local/bin` after `deploy/install.sh`). Start and stop use the systemd user services `tele-notify` and `tele-notify-dryrun` (see `deploy/`).

## How it fits with the bot

The Nim bot does all the work. This screen only reads and writes what the bot already keeps on disk:

- the bot's SQLite state (`state.sqlite3`, or `state-dryrun.sqlite3`): what was judged, the review queue, alerts, your chats, status values;
- `config.json`;
- the `telenotify` program itself, for anything that needs the filter (explain, re-judge, corpus test), so the screen and the bot can't disagree about a verdict.

Approving a post here does what `telenotify review` does: it marks the post, and the running bot sends it once its undo window (30 seconds unless `undo_seconds` says otherwise) is over.

## Tests

```bash
.venv/bin/pip install -e '.[dev]'
.venv/bin/pytest -q
.venv/bin/ruff check --target-version py311 .
```

Tests never touch the real services, config or data: they use a temporary state file and a fake `systemctl`. Tests that run the real filter need `telenotify` built in the repository root (`nimble build -d:release`) and are skipped otherwise.
