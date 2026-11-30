<div align="center">

# tele-notify

**Watches Telegram job channels and forwards only the posts that fit you.**

[![License: AGPL v3](https://img.shields.io/badge/License-AGPL_v3-blue.svg)](https://www.gnu.org/licenses/agpl-3.0)
[![Nim](https://img.shields.io/badge/Nim-2.2-yellow)](https://nim-lang.org)
[![CI](https://github.com/5wHN28Dg/tele-notify/actions/workflows/nim.yml/badge.svg)](https://github.com/5wHN28Dg/tele-notify/actions/workflows/nim.yml)

</div>

In Iraq, most jobs are posted on Telegram, in hundreds of channels and hundreds of posts a day. Finding the few entry-level IT, control and computer engineering jobs in Basra in that stream is a needle in a haystack. tele-notify reads the channels for you and forwards only the matches, to a channel of your own ([this one](https://t.me/BQTechJobs), for example). The story behind it: [*A Needle in a Haystack*](https://medium.com/@TogataMirio/a-needle-in-a-haystack-and-the-deadly-pursuit-to-prove-your-worth-88c34f1df79f).

It is built around that one need, but the keywords, places and channels are yours to set.

[![asciicast](https://asciinema.org/a/h8qYjhK6LsRqMchP6L93N1qu5.svg)](https://asciinema.org/a/h8qYjhK6LsRqMchP6L93N1qu5)

## Status: rewritten in Nim

| | What it is | State |
|---|---|---|
| **v4, Nim** (`src/`) | The bot that runs today | Done: the filter, OCR, job-board reading, the Telegram listener, review queue and stats |
| **v3, Python** ([`legacy/`](legacy/)) | The old bot | Retired after a side-by-side trial; kept for reference |

The rewrite exists because the Python filter published far too many wrong posts: on a test with 196 real posts, 96 of its 115 publications were wrong, against 4 for the new filter. The [problems report](docs/problems-report.md) explains what was wrong; the [rewrite guide](docs/rewrite-guide.md) explains how the new code works.

## How the new filter decides

Every post gets one of three verdicts, **with the reasons**:

| Verdict | When |
|---|---|
| ✅ `publish` | Your role, in Basra (or remote), *and* a sign it's for beginners: "fresh graduate", "intern", "0–1 years", help desk… |
| 🤔 `review` | Role and place fit, but nothing says the level, or it looks like a course you pay for. You decide |
| ❌ `reject` | Not a job advert (a job seeker, a course advert…), wrong city, needs years of experience, senior title, mandatory certificate… |

Before deciding, it gathers everything there is to read:
- the post text;
- text in its pictures (OCR, Arabic and English);
- the job page when the post links to exactly one job on a known job board: Khana, Taeen, Yadanoo, LinkedIn, Shift, Workable, mselect. With several links it's usually several jobs, so none is followed.

Posts listing several jobs are split, and each job is judged on its own.

```
$ ./telenotify check --config:config.json post.txt
note: read Khana (2952 characters)
verdict: publish
  - role (rkTitle): مهندس كهرباء
  - location line: 'location: البصره - basra'
  - entry level: حديث التخرج
```

## Try the new filter

You need [Nim](https://nim-lang.org/install.html) 2.2 and tesseract with Arabic:

```bash
sudo apt install tesseract-ocr tesseract-ocr-ara tesseract-ocr-eng   # Ubuntu/Debian
git clone https://github.com/5wHN28Dg/tele-notify.git && cd tele-notify
nimble build -d:release
```

Then:

```bash
./telenotify check --config:config.json post.txt                  # one post
./telenotify check --config:config.json --image:ad.jpg post.txt   # with a picture
./telenotify check --config:config.json --show-text post.txt      # see everything it read
./telenotify eval --config:config.json posts.jsonl                # a labelled collection
```

`nimble test` runs the tests.

## Run the bot

The Nim bot talks to Telegram through [TDLib](https://core.telegram.org/tdlib), Telegram's official library. Build it once (needs cmake, a C++ compiler, zlib and OpenSSL headers). Each parallel job needs about 4 GB of RAM:

```bash
JOBS=2 deploy/build-tdlib.sh      # 8 GB of RAM or more: about 20–40 minutes
JOBS=1 deploy/build-tdlib.sh      # 4 GB of RAM (the smallest supported machine): about an hour
```

Either puts `lib/libtdjson.so` next to the program.

Then install it (no sudo; run it again after each `git pull` to update):

```bash
deploy/install.sh
```

It puts `telenotify` and `telenotify-tui` in `~/.local/bin`, and the systemd service in place. Everything lives in the usual places for your user:

| What | Where |
|---|---|
| Programs | `~/.local/bin/telenotify`, `~/.local/bin/telenotify-tui` (TDLib and the screen's Python in `~/.local/lib/tele-notify/`) |
| Your settings | `~/.config/tele-notify/config.json` (keep it private: `chmod 600`) |
| State and the Telegram login | `~/.local/share/tele-notify/` |

Then:

```bash
telenotify login                           # once: phone number, code, 2FA password
systemctl --user enable --now tele-notify  # run it now and on every boot
telenotify-tui                             # the terminal screen: dashboard, review queue, search, settings
telenotify review                          # or review unclear posts on the command line
telenotify stats --days:7                  # what each channel brought
telenotify run --dry-run                   # try changes: judge everything, forward nothing
```

Every command finds the config by itself; `--config:FILE` (or `$TELENOTIFY_CONFIG`) picks another one. The service always uses `~/.config/tele-notify/config.json`.

What's different from the Python bot:
- Unclear posts wait in tele-notify's own review queue (`telenotify review`) instead of your Saved Messages.
- Every message is remembered (in `~/.local/share/tele-notify/state.sqlite3`), so nothing is judged or forwarded twice, even across restarts.
- Duplicates are checked against everything published in the last 14 days, by link and by text.
- If the bot was down or offline for more than 10 minutes, it tells you in Saved Messages when it's back.
- If a watched channel or group bans you, you leave it, or it can't be read any more, it tells you in Saved Messages (once), since that chat's posts would otherwise just stop.

**Your own notification bot.** Make a bot with @BotFather, press Start in its chat, and put its token in `config.json` as `notify_bot_token`: tele-notify then tells you there (a normal phone notification) when a post goes to review, when one is published, and for every alert. You can also manage it from that chat (#160):
- Each post for review comes with **Send**, **Match, don't send** and **Discard** buttons. They record your decision exactly as `telenotify review` and the screen do. Send waits for the undo window (`undo_seconds`, 30 s). An **Undo** button stays on the message as long as the screen could undo it: until the bot starts sending the post, and for a match or a discard, any time.
- `/status`: is it running and connected, dry run or real, its version, what's waiting for review, the last alert. `/stats`: today's and the last 7 days' numbers. `/help`: the list.
- Only your own Telegram account can use them: the bot ignores everyone else without answering.
- `"bot_control": false` turns the buttons and commands off (the notifications stay). They're on for the real bot by default and off for a dry run, since Telegram lets only one program read a bot's chat. `"bot_control": true` turns them on for a dry run that runs alone.

More about the terminal screen: [`tui/README.md`](tui/README.md).

![The dashboard: bot status, numbers for a chosen period and a live feed of what was judged](docs/screenshots/dashboard.png)

![The review queue: unsure posts to send, discard or keep](docs/screenshots/review.png)

![Search: every judged post and why it got its verdict](docs/screenshots/search.png)

*Screenshots use made-up posts and chats.*

## The old Python bot

The Python version (v3) is in [`legacy/`](legacy/), with its own README. It reads the same `config.json`.

## Configuration

The bot reads `config.json` (the old Python bot read the same file):

| Key | What |
|---|---|
| `api_id`, `api_hash` | Your Telegram API credentials. **Keep them private** |
| `chats` | IDs of the channels/groups to watch |
| `target_chat` | ID of the chat matches are forwarded to |
| `level_keywords_en/_ar` | Words that mean "for beginners": intern, حديث التخرج… |
| `entry_level_role_en/_ar` | Roles that are entry-level by nature: help desk, فني دعم… |
| `mid_level_general_role_en/_ar` | Your job titles and fields: electrical engineer, هندسة حاسبات… |
| `location_keywords_en/_ar` | Places that count: Basra and its districts, oil fields, "remote"… |
| `certifications` | Certificates that disqualify a post when they are *required* |
| `recent_messages` | Used only by the old Python bot; the Nim bot ignores it |

The Nim version adds optional keys, such as `publish_when_unsure`, `max_experience_years`, `data_dir`, `dry_run`, `alerts`, `notify_bot_token`, `bot_control` and `forward_fallback` (`"link"` or `"summary"`: what goes to your channel when a chat doesn't allow forwarding). They are listed in the [rewrite guide](docs/rewrite-guide.md#5-changing-the-filter-without-breaking-it). My own keywords are in [`example_keywords.txt`](example_keywords.txt).

## Log out of Telegram

`telenotify` has no log-out command. You end its session from Telegram itself:

1. Stop the bot first. Otherwise systemd keeps restarting it, and it keeps telling you it was logged out:

   ```bash
   systemctl --user stop tele-notify
   ```

2. In a Telegram app, open Settings → Devices (in some apps: Settings → Privacy and Security → Active sessions). Find the session with the device name `tele-notify` and end it ("Terminate session").

That logs the bot out on Telegram's side. If the bot is still running then, it notices, records an alert for the terminal screen, and sends it through your notification bot if you set one up (`notify_bot_token`): "Logged out of Telegram. To log in again: …".

The login itself is stored on your machine, in TDLib's folder `~/.local/share/tele-notify/tdlib` (or `tdlib` under your `data_dir`), next to `tdlib-files`, where TDLib keeps the files it downloaded (pictures it read). Deleting these two folders removes the login from this machine, but **does not end the session on Telegram**: it stays in Devices until you end it there. So do both: end the session in Telegram, then delete the folders if you don't want to log in again:

```bash
rm -r ~/.local/share/tele-notify/tdlib ~/.local/share/tele-notify/tdlib-files
```

To log in again later: `telenotify login`, then `systemctl --user start tele-notify`.

## Uninstall

Nothing here needs sudo, except removing kittygram. Every command runs as the user the bot runs as (on a server, the bot's account). The paths are the defaults; if you set `data_dir` in config.json, your state and login are there instead of `~/.local/share/tele-notify`.

**1. Stop the bot and turn off its services:**

```bash
systemctl --user disable --now tele-notify
systemctl --user disable --now tele-notify-update.timer   # on a server only: the nightly self-update
```

`deploy/install.sh` doesn't install the self-update timer, so on a laptop the second line only says the unit doesn't exist.

If you made a `tele-notify-dryrun` service yourself (the terminal screen starts and stops it for the dry run, but no script installs it), disable it the same way.

**2. Remove the programs and services.** These hold nothing of yours; they are what `deploy/install.sh` (laptop) or `deploy/push-to-server.sh` and the nightly self-update (server) put in place:

| Path | What it is | Made by |
|---|---|---|
| `~/.local/bin/telenotify` | the bot | both |
| `~/.local/bin/telenotify-tui` | the terminal screen (a link into `~/.local/lib/tele-notify`) | both |
| `~/.local/lib/tele-notify/` | TDLib (`libtdjson.so`), the screen's Python (`tui-venv`); on a server also the self-update script, the installed `version`, the previous version's copies (`*.prev`, `tui-venv.build-*`) and a lock file | both |
| `~/.local/bin/telenotify.prev` | the previous bot, kept for a rollback | server |
| `~/.config/systemd/user/tele-notify.service` | the bot's service | both |
| `~/.config/systemd/user/tele-notify.service.prev` | the previous service, kept for a rollback | server |
| `~/.config/systemd/user/tele-notify-update.service`, `tele-notify-update.timer` | the nightly self-update | server |

```bash
rm -f ~/.local/bin/telenotify ~/.local/bin/telenotify-tui ~/.local/bin/telenotify.prev
rm -rf ~/.local/lib/tele-notify
rm -f ~/.config/systemd/user/tele-notify.service ~/.config/systemd/user/tele-notify.service.prev \
      ~/.config/systemd/user/tele-notify-update.service ~/.config/systemd/user/tele-notify-update.timer
systemctl --user daemon-reload
```

If you added your own settings to the service in `~/.config/systemd/user/tele-notify.service.d/`, remove that folder too.

**3. Remove your data.** These are yours. Keep any of them if you may come back (a new install never overwrites them):

| Path | What it holds |
|---|---|
| `~/.config/tele-notify/config.json` | your settings: keywords, chats, **your Telegram API keys**. Its backups `config.json.bak-*` (one per save in the screen's Settings) and the screen's own `screen.json` are beside it |
| `~/.local/share/tele-notify/state.sqlite3` (and `state-dryrun.sqlite3` for the dry run, `*.bak-*` copies kept before an upgrade) | every post the bot judged and why, the review queue, alerts, your chats' names, the numbers |
| `~/.local/share/tele-notify/tdlib/`, `tdlib-files/` | the Telegram login and TDLib's cache (see [Log out](#log-out-of-telegram): end the session in Telegram as well) |
| `~/.local/share/tele-notify-corpus/review-labels.jsonl` | your review choices, saved by the screen as test labels (made only if you reviewed in the screen; `$TELENOTIFY_LABELS` if you set it) |

```bash
rm -rf ~/.config/tele-notify                  # settings and API keys
rm -rf ~/.local/share/tele-notify             # state and the Telegram login
rm -rf ~/.local/share/tele-notify-corpus      # review labels (check first: it may hold your own test posts too)
```

**4. The rest:**

- The checkout you installed from (with `lib/libtdjson.so` and the built `telenotify` in it): delete its folder.
- If you ran `loginctl enable-linger` only for the bot (so it runs while you're logged out), `loginctl disable-linger` turns that off.
- On a server with a dedicated account for the bot, removing that account removes everything above at once.

**kittygram** (only if you ran `deploy/install-kittygram.sh`, on a server, as root):

```bash
sudo systemctl disable --now kittygram
sudo rm /etc/systemd/system/kittygram.service /usr/local/libexec/kittygram-start
sudo systemctl daemon-reload
sudo userdel -r kittygram        # its account and /opt/kittygram, where everything else of it is
```

Then remove `"instagram_frontend"` from config.json if you keep the bot. The script also installed packages from apt: the cache (`valkey-server`, or `redis-server`), and build tools and libraries (`build-essential`, `lua5.1`, `git`, `git-lfs` and others listed in the script). Remove them with `apt-get remove` only if nothing else on the server uses them.

## Accessibility

The terminal screen (`telenotify-tui`) is built to work without a mouse and without colour, but it has not been checked with a screen reader. What it supports today:

- **Keyboard and mouse:** every tab and action works with either. The footer and the keys panel show the keys.
- **Letter keys can be turned off** (Settings → Screen): single-letter shortcuts stop acting, and every action stays in the command palette (`ctrl+p`). See [`tui/README.md`](tui/README.md).
- **Two themes**, `textual-dark` and `textual-light` (`ctrl+p`), whose text colours are checked for contrast. The theme isn't remembered between runs yet.
- **`NO_COLOR`:** with `NO_COLOR=1` set the screen draws in grey only, and its warnings and states stay readable; chart series also differ by fill, not only by colour.
- **Motion:** nothing flashes or blinks. Textual's own animations turn off with `TEXTUAL_ANIMATIONS=none`, but the screen doesn't follow your desktop's reduced-motion setting yet, and the Dashboard's auto-refresh can't be paused.
- **Arabic and other right-to-left text** is put in reading order, with three display modes for different terminals (`full`, `words`, `off`).
- **Double taps and held keys** can't decide the next review post or confirm a dialog by accident.

What isn't checked or doesn't work yet:

- **Screen readers:** the screen has not been tried with Orca. The command line (`telenotify review`, `telenotify stats`, `systemctl --user status tele-notify`) covers some tasks without the screen, not all of them.
- The known gaps are the issues labelled [`ux`](https://github.com/5wHN28Dg/tele-notify/issues?q=is%3Aissue+label%3Aux), and the [UX profile](docs/ux-profile.md) lists who and what the screen is checked for. If something stops you from using it, please [report it](#report-a-problem).

## Report a problem

Open an issue: [github.com/5wHN28Dg/tele-notify/issues](https://github.com/5wHN28Dg/tele-notify/issues/new). Please include:

- **The version.** `telenotify` has no `--version` option yet. On a server (installed by `deploy/push-to-server.sh` or the self-update): `cat ~/.local/lib/tele-notify/version`. On a laptop installed with `deploy/install.sh`: `git -C path/to/your/checkout describe --tags --always`.
- **What you did, what you expected, and what happened.** For the terminal screen, your terminal and its size.
- **The bot's log** around the time it happened: `journalctl --user -u tele-notify --since "1 hour ago"` (the nightly self-update's: `journalctl --user -u tele-notify-update`). Read it first and remove chat names or post texts you don't want public.

**Never paste** your `config.json` (it holds your Telegram API keys and your notification bot's token, `notify_bot_token`), any token or password, or anything from `~/.local/share/tele-notify/` (the `tdlib` folder is your Telegram login; the state file holds your chats and posts). If a setting matters, copy just that key, without the keys and tokens.

## More

- [Wiki](https://github.com/5wHN28Dg/tele-notify/wiki): FAQ, Android, the new filter, supported job boards
- [Issues](https://github.com/5wHN28Dg/tele-notify/issues): plans and known problems

**Disclaimer:** this is a personal tool, built for one person's job hunt. It isn't meant for high-volume use or anything that would approach Telegram's limits. Use your own account responsibly.

## License

[AGPL-3.0](LICENSE)
