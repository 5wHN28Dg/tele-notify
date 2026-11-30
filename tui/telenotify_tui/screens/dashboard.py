"""Dashboard: is the bot alive, what is it doing, and does anything need a look (issue #10).

Top: the bot panel (service state, alive, connection, pending reviews, and
start / stop / restart for the service of the mode this screen shows) and
the activity panel: a period picker (today, last 7 / 30 days, this month,
this year, all time, or a custom range of days), the totals for that period
and a chart of it by day, week, month or year. Below, three views: the live
feed of judged messages, per-chat numbers for the same period, and alerts
with chat health.

`reload()` never blocks: the state file is read in a thread and systemctl
runs as a subprocess, both in workers; the widgets are updated when they
finish. A missing state file, table, or systemctl shows a muted note.
"""

from __future__ import annotations

import asyncio
import math
import sqlite3
import time
from dataclasses import dataclass, field
from datetime import date, datetime
from pathlib import Path
from typing import ClassVar

from rich.text import Text
from textual import events, on, work
from textual.app import ComposeResult
from textual.binding import Binding, BindingType
from textual.color import Color, ColorParseError
from textual.containers import Horizontal, Vertical, VerticalScroll
from textual.content import Content
from textual.screen import ModalScreen
from textual.widget import Widget
from textual.widgets import (
    Button,
    ContentSwitcher,
    DataTable,
    Input,
    Label,
    OptionList,
    Select,
    Static,
    TabbedContent,
    Tabs,
)
from textual.widgets.data_table import CellDoesNotExist
from textual.widgets.option_list import Option

from .. import bot
from ..clean import clean
from ..dropdown import Dropdown
from ..postview import PostView
from ..rtl import Block, visual
from ..store import BUSY_NOTE, Alert, ChatStats, Judged, Store, is_busy, unreadable_note
from ..tones import tone
from . import dashboard_data as dd
from . import search_data
from .armed import Armed

ALIVE_SECONDS = 120
FEED_ROWS = 50
CHART_WIDTH = 46    # the activity panel's width (50) less its border and padding
CHART_HEIGHT = 3
# each series has its own fill as well as its colour (colour is never the only signal): solid,
# quadrant checker, left half; the totals header above the chart names them. The owner's picks
# (#95, #115, #102, #118): ▓ and ▒ looked alike and ░ was too faint, and VTE draws every shade
# (░ ▒ ▓) as one flat tone, too faint (▒) or looking like a second solid █ (▓); ▌ keeps its shape
SERIES_MARK = {"publish": "█", "review": "▚", "reject": "▌"}
# A period whose numbers took longer than this to count (all time on a big
# state file) is counted again at most every SLOW_REUSE_SECONDS, not on every
# refresh tick; choosing a period always counts it afresh.
SLOW_SECONDS = 0.25
SLOW_REUSE_SECONDS = 60
CUSTOM_SHOWN = "custom-shown"   # the picker entry naming the custom range shown now
VERDICT_STYLE = {"publish": "green", "review": "yellow", "reject": "dim"}
STAT_COLUMNS = ("chat", "total", "publish", "review", "reject", "forwarded")
# A failed read is retried on the next refresh tick; these say so where the numbers would be.
# Said once, in the Bot box; the other boxes only point to it.
BUSY_ELSEWHERE = "Not shown while the state file is busy (see Bot)."
UNREADABLE_NOTE = "Not shown: the state file can't be read (see Bot)."
# the Alerts & health view after a failed read: the rows read last stay (#96)
KEPT_ALERTS = "Alerts, as last read (see Bot)"
KEPT_HEALTH = "Chat health, as last read"
NOT_SHOWN_NOTE = "Not shown (see Bot)"   # nothing read yet


# ------------------------------------------------------------- helpers

def fmt_age(seconds: float) -> str:
    s = max(0, int(seconds))
    if s < 60:
        return f"{s}s"
    m = s // 60
    if m < 60:
        return f"{m}m"
    h, m = divmod(m, 60)
    if h < 24:
        return f"{h}h {m}m" if m else f"{h}h"
    d, h = divmod(h, 24)
    return f"{d}d {h}h" if h else f"{d}d"


def fmt_time(at: int, now: float) -> str:
    if not at:
        return "?"
    try:
        t = datetime.fromtimestamp(at)
    except (OverflowError, ValueError, OSError, TypeError):   # a broken time in the state file
        return "?"
    if t.date() == datetime.fromtimestamp(now).date():
        return t.strftime("%H:%M")
    return t.strftime("%d %b %H:%M")


def first_reason(reasons: str) -> str:
    return search_data.main_reason(reasons)


def bar_label(day: str, bucket: str) -> str:
    """How a chart bar is named under the chart: "18 Nov", "Nov 2026", "2026"."""
    d = date.fromisoformat(day)
    if bucket == "year":
        return f"{d.year}"
    if bucket == "month":
        return f"{d:%b %Y}"
    return dd.fmt_day(d, short=True)


def _merge(bars: list[dd.DayCount], width: int) -> list[dd.DayCount]:
    """Join neighbouring bars until they fit in `width` columns (only a very long custom range needs it)."""
    if len(bars) <= width:
        return bars
    k = math.ceil(len(bars) / width)
    return [dd.DayCount(group[0].day, sum(b.publish for b in group), sum(b.review for b in group),
                        sum(b.reject for b in group))
            for group in (bars[i:i + k] for i in range(0, len(bars), k))]


# the theme's colours for the three series: fixed ones (green, yellow, grey50) are below 3:1 in the
# light theme (#102, #75); text-success / text-warning / foreground pass in both themes
SERIES_THEME = {"publish": "text-success", "review": "text-warning", "reject": "foreground"}
SERIES_FALLBACK = {"publish": "green", "review": "yellow", "reject": "grey50"}


def series_colours(theme: dict[str, str]) -> dict[str, str]:
    """The chart's colours from the theme's variables. In a dark theme reject is a grey mixed from
    the text and background colours (41 % text): the text colour itself is as light as publish and
    review, so where one-column bars touch (24+ bars) a ▌ ran into a █ beside it (#118, the owner's
    pick); this grey is 3:1 from the background and from both other series."""
    colours = {k: theme.get(n, SERIES_FALLBACK[k]) for k, n in SERIES_THEME.items()}
    try:
        bg, fg = Color.parse(theme["background"]), Color.parse(theme["foreground"])
    except (KeyError, ColorParseError):
        return colours
    if bg.brightness < 0.5:
        colours["reject"] = bg.blend(fg, 0.41).with_alpha(1.0).hex   # no alpha: Rich can't draw #RRGGBBAA
    return colours


def render_chart(bars: list[dd.DayCount], bucket: str = "day", width: int = CHART_WIDTH,
                 height: int = CHART_HEIGHT, colours: dict[str, str] | None = None) -> Text:
    """A small stacked bar chart: publish (█) at the bottom, then review (▚), then
    reject (▌), in the theme's colours (`colours`, see series_colours). A full cell shows its series' mark; the top cell of a bar keeps the eighth-block
    shape, so the height stays exact, and is told apart by colour only (tracked in #117).

    Bars are two columns wide with a gap while they fit, then one column,
    then without gaps. Up to 15 days each bar is labelled with its day of the
    month; otherwise the first and last bars are named at the two ends."""
    bars = _merge(bars, width)
    n = len(bars)
    bar_w, gap = (2, 1) if n * 3 - 1 <= width else (1, 1) if n * 2 - 1 <= width else (1, 0)
    top = max((d.total for d in bars), default=0)
    out = Text()
    units = height * 8
    eighths = " ▁▂▃▄▅▆▇█"
    scaled = []
    for d in bars:
        if top == 0:
            scaled.append((0, 0, 0))
            continue
        p = round(d.publish * units / top)
        r = round((d.publish + d.review) * units / top)
        t = round(d.total * units / top)
        if d.total and t < 8:
            # a bar within one partial cell (any activity shows at least a sliver): one series fits,
            # so it takes the colour of the series that has most
            biggest = max(("publish", d.publish), ("review", d.review), ("reject", d.reject), key=lambda x: x[1])[0]
            t = max(t, 1)
            p, r = (t, t) if biggest == "publish" else (0, t) if biggest == "review" else (0, 0)
        scaled.append((p, max(r, p), max(t, r, p)))
    for row in range(height - 1, -1, -1):
        lo = row * 8
        for i, (p, r, t) in enumerate(scaled):
            fill = min(8, max(0, t - lo))
            mid = lo + max(fill, 1) / 2
            series = "publish" if mid < p else "review" if mid < r else "reject"
            style = (colours or SERIES_FALLBACK)[series]
            glyph = SERIES_MARK[series] if fill == 8 else eighths[fill]
            out.append(glyph * bar_w, style=style)
            if gap and i < n - 1:
                out.append(" ")
        out.append("\n")
    if not bars:
        return out
    if bucket == "day" and bar_w == 2:
        for i, d in enumerate(bars):
            out.append(d.day[-2:], style="bold" if i == n - 1 else "dim")
            if i < n - 1:
                out.append(" ")
        return out
    span = n * (bar_w + gap) - gap
    first, last = bar_label(bars[0].day, bucket), bar_label(bars[-1].day, bucket)
    out.append(first, style="dim")
    if n > 1:
        out.append(" " * max(1, span - len(first) - len(last)))
        out.append(last, style="dim")
    return out


# ------------------------------------------------------------ snapshot

# below this many columns the Bot and Activity boxes don't fit side by side (#57): one at a time
NARROW = 100
# below this many rows the post's details shrink so the live feed keeps some rows
SHORT = 30

# the Bot box's width from which "Not logged in to Telegram. Stop, run telenotify login, then Start." (66) fits a line
LOGIN_WIDE = 66


@dataclass
class Snapshot:
    """Everything the dashboard shows from the state file, read in one go."""
    exists: bool = False
    now: float = 0.0
    last_alive: int | None = None
    started_at: int | None = None
    mode: str = ""
    connection: str = ""
    login_needed: bool = False   # Telegram logged the account out (the bot sets it, a login clears it)
    pending: int = 0
    period: dd.PeriodStats | None = None
    period_cost: float = 0.0   # seconds it took to count `period`
    stats: list[ChatStats] = field(default_factory=list)
    feed: list[Judged] = field(default_factory=list)
    alerts: list[Alert] = field(default_factory=list)
    problems: list[dd.ChatProblem] = field(default_factory=list)
    error: str = ""
    busy: bool = False   # the error is another program's lock on the file: it passes


def _int(v: str) -> int | None:
    v = v.strip()
    return int(v) if v.isascii() and v.isdigit() else None


def load_snapshot(path: Path, choice: dd.PeriodChoice, reuse: dd.PeriodStats | None = None) -> Snapshot:
    """Read the state file. `reuse`: numbers counted a moment ago for the same
    choice, used again unless the day changed since."""
    now = time.time()
    snap = Snapshot(now=now)
    try:
        with Store(path) as s:
            snap.exists = s.exists
            if not s.exists:
                return snap
            snap.last_alive = s.last_alive()
            snap.started_at = _int(s.meta("started_at"))
            snap.mode = s.meta("mode")
            snap.connection = s.meta("connection")
            snap.login_needed = s.meta("login_needed") == "1"
            snap.pending = s.review_counts().get("pending", 0)
            day = dd.today(now)
            if reuse is not None and (choice.kind == "custom" or reuse.period.last == day):
                snap.period = reuse
            else:
                started = time.perf_counter()
                first, known = dd.first_judged(s) if choice.kind == "all" else (None, True)
                snap.period = dd.period_stats(s, dd.resolve(choice, day, first, known), CHART_WIDTH)
                snap.period_cost = time.perf_counter() - started
            snap.stats = snap.period.chats
            snap.feed = s.recent(FEED_ROWS)
            snap.alerts = s.alerts(100)
            snap.problems = dd.chat_problems(s, now)
    except (sqlite3.Error, OSError, ValueError, OverflowError) as e:  # a locked or half-written file: say so, try again next tick
        snap.error = clean(f"{type(e).__name__}: {e}")
        snap.busy = is_busy(e)
    return snap


def problem_note(snap: Snapshot) -> str:
    """What to show in place of data the last read couldn't get ("" when it could)."""
    if not snap.error:
        return ""
    return BUSY_ELSEWHERE if snap.busy else UNREADABLE_NOTE


# --------------------------------------------------------------- modal

class ConfirmScreen(Armed, ModalScreen[bool]):
    YES_ID = "confirm-yes"
    """A question with a button that names its action and Cancel; Escape, `n` or
    Cancel answers no. Cancel has the focus; presses in the first ARM_DELAY
    seconds are ignored (a click where the opening button was, a held key)."""


    DEFAULT_CSS = """
    ConfirmScreen { align: center middle; }
    ConfirmScreen > Vertical {
        width: 60; height: auto; padding: 1 2;
        border: thick $warning; background: $surface;
    }
    ConfirmScreen Label { width: 100%; margin-bottom: 1; }
    ConfirmScreen Horizontal { height: auto; align-horizontal: right; }
    ConfirmScreen Button { margin-left: 2; }
    /* the stock -error button's text is 4.47:1; these pass 4.5:1 in both themes */
    ConfirmScreen Button.-style-default.-error, ConfirmScreen Button.-style-default.-error:hover,
    ConfirmScreen Button.-style-default.-error.-active, ConfirmScreen Button.-style-default.-error:focus {
        background: $error-muted; color: $text-error; background-tint: $foreground 0%;
    }
    /* pressed: Textual tints by 30 %, which drops any variant under 4.5:1 */
    ConfirmScreen Button.-style-default.-active { tint: $background 0%; }
    ConfirmScreen #confirm-wait { color: $text-muted; height: 1; }
    """
    BINDINGS: ClassVar[list[BindingType]] = [Binding("escape", "answer(False)", "Cancel"), Binding("y", "answer(True)", "Confirm", show=False),
                Binding("n", "answer(False)", "Cancel", show=False)]

    def __init__(self, question: str, action: str = "Yes", destructive: bool = False):
        super().__init__()
        self.question, self.action = question, action
        self.variant = "error" if destructive else "warning"

    def compose(self) -> ComposeResult:
        with Vertical():
            yield Label(self.question, id="confirm-question")
            yield Static("", id="confirm-wait")
            with Horizontal():
                yield Button(f"{self.action} (y)", id="confirm-yes", variant=self.variant)
                yield Button("Cancel (n)", id="confirm-no")

    def on_mount(self) -> None:
        self._arm()
        self.query_one("#confirm-no", Button).focus()



    def action_answer(self, yes: bool) -> None:
        self._answer(yes)                        # an early `y` was stopped in Armed.on_key

    @on(Button.Pressed)
    def _pressed(self, event: Button.Pressed) -> None:
        event.stop()
        if event.button.id == "confirm-yes" and self._too_soon(event.button):
            return
        self._answer(event.button.id == "confirm-yes")


class ServiceMenu(ModalScreen["str | None"]):
    """The service's actions, one key away (#83, the owner's option C): Start, Stop, Restart in a
    list. The arrows move, enter or a click picks (the pane then asks first, as the buttons do),
    escape closes with nothing done. While an action runs, the items are off and a line says why."""

    ACTIONS = (("start", "Start"), ("stop", "Stop"), ("restart", "Restart"))

    DEFAULT_CSS = """
    /* at the top, just under the tab bar, so no row of it can lie over the confirm's buttons, which
       open centred where the menu was: a double or triple click on a row can't fall through onto
       the action button (PR #137 review run 7); the confirm is at least 10 rows, centred, so its
       buttons start on row 12 or lower at 24 rows, and this menu ends by row 9 */
    ServiceMenu { align: center top; }
    ServiceMenu > Vertical { margin-top: 3; }
    ServiceMenu > Vertical {
        width: 40; height: auto;
        border: round $foreground; background: $surface; color: $foreground;
        border-title-color: $foreground; border-subtitle-color: $foreground;
    }
    ServiceMenu #service-why { width: 100%; height: auto; padding: 0 1; }
    ServiceMenu #service-why.-idle { display: none; }
    ServiceMenu OptionList, ServiceMenu OptionList:focus {
        border: none; padding: 0 1; background: $surface; background-tint: $foreground 0%;
    }
    /* the highlighted row in the theme's text pair, reversed (Textual's block cursor is 3.78:1 in
       textual-dark), focused or not, so the choice shows in both themes and NO_COLOR */
    ServiceMenu OptionList > .option-list--option-highlighted,
    ServiceMenu OptionList:focus > .option-list--option-highlighted {
        background: $foreground; color: $background; text-style: bold;
    }
    """
    BINDINGS: ClassVar[list[BindingType]] = [Binding("escape", "close", "Close")]

    def __init__(self, name: str, busy: str | None = None):
        super().__init__()
        self.service, self.busy = name, busy

    def compose(self) -> ComposeResult:
        box = Vertical()
        box.border_title = f"Service: {self.service}"
        box.border_subtitle = "↑↓ move · enter pick · esc close"
        with box:
            yield Static("", id="service-why")
            yield OptionList(*(Option(f" {label} ", id=action) for action, label in self.ACTIONS),
                             id="service-actions")

    def on_mount(self) -> None:
        self.set_busy(self.busy)
        self.query_one(OptionList).focus()

    def set_busy(self, busy: str | None) -> None:
        """`busy` names the action running (its items are off meanwhile), or None: all on again."""
        self.busy = busy
        menu = self.query_one(OptionList)
        for action, _label in self.ACTIONS:
            (menu.disable_option if busy else menu.enable_option)(action)
        why = self.query_one("#service-why", Static)
        why.set_class(not busy, "-idle")
        doing = {"start": "Starting", "stop": "Stopping", "restart": "Restarting"}.get(busy or "", busy)
        why.update(f"{doing} {self.service}: these are off until it's done." if busy else "")
        # no row looks picked while none can be; the first again once they're on
        menu.highlighted = None if busy else (menu.highlighted or 0)

    @on(OptionList.OptionSelected)
    def _picked(self, event: OptionList.OptionSelected) -> None:
        event.stop()
        if not self.busy:
            self.dismiss(event.option.id)

    def action_close(self) -> None:
        self.dismiss(None)


class RangeScreen(ModalScreen["tuple[date, date] | None"]):
    """Ask for a custom period: from / to as YYYY-MM-DD, both days included.
    Enter in "from" moves to "to"; Enter in "to" (or Show) checks and closes;
    Escape or Cancel closes without a change."""

    DEFAULT_CSS = """
    RangeScreen { align: center middle; }
    RangeScreen > Vertical {
        width: 64; height: auto; padding: 1 2;
        border: thick $primary; background: $surface;
    }
    RangeScreen Label { width: 100%; }
    RangeScreen #range-fields { height: auto; margin-top: 1; }
    RangeScreen #range-fields Label { width: auto; padding: 1 1 0 0; }
    RangeScreen Input { width: 18; margin-right: 1; }
    RangeScreen #range-error { color: $error; height: auto; margin-top: 1; }
    RangeScreen #range-buttons { height: auto; align-horizontal: right; margin-top: 1; }
    RangeScreen Button { margin-left: 2; }
    """
    BINDINGS: ClassVar[list[BindingType]] = [Binding("escape", "cancel", "Cancel")]

    def __init__(self, first: date, last: date):
        super().__init__()
        self.first, self.last = first, last

    def compose(self) -> ComposeResult:
        with Vertical():
            yield Label("Show the numbers for these days (both included, local time):")
            with Horizontal(id="range-fields"):
                yield Label("From")
                yield Input(self.first.isoformat(), placeholder="YYYY-MM-DD", id="range-from", max_length=10)
                yield Label("to")
                yield Input(self.last.isoformat(), placeholder="YYYY-MM-DD", id="range-to", max_length=10)
            yield Static("", id="range-error")
            with Horizontal(id="range-buttons"):
                yield Button("Show", id="range-ok", variant="primary")
                yield Button("Cancel", id="range-cancel")

    def on_mount(self) -> None:
        self.query_one("#range-from", Input).focus()

    def action_cancel(self) -> None:
        self.dismiss(None)

    def _apply(self) -> None:
        try:
            got = dd.parse_range(self.query_one("#range-from", Input).value,
                                 self.query_one("#range-to", Input).value)
        except ValueError as e:
            self.query_one("#range-error", Static).update(Text(str(e)))
            return
        self.dismiss(got)

    @on(Input.Submitted)
    def _submitted(self, event: Input.Submitted) -> None:
        event.stop()
        if event.input.id == "range-from":
            self.query_one("#range-to", Input).focus()
        else:
            self._apply()

    @on(Button.Pressed)
    def _pressed(self, event: Button.Pressed) -> None:
        event.stop()
        if event.button.id == "range-ok":
            self._apply()
        else:
            self.dismiss(None)


# ---------------------------------------------------------------- pane

class DashboardPane(Vertical):
    live = True  # reload every few seconds while visible

    DEFAULT_CSS = """
    DashboardPane #dash-top { height: 9; }
    DashboardPane #dash-bot { width: 1fr; border: round $primary; padding: 0 1; }
    DashboardPane #dash-activity { width: 50; border: round $primary; padding: 0 1; }
    DashboardPane #svc-buttons { height: 1; width: auto; }
    DashboardPane #svc-buttons Button { margin-right: 1; min-width: 0; }
    DashboardPane #svc-row { height: 1; }
    DashboardPane #svc-name { width: 1fr; padding-left: 1; }
    DashboardPane #dash-nav { height: 1; margin-top: 1; }
    DashboardPane #dash-nav Button { margin-right: 1; }
    DashboardPane #dash-nav Button.-active { text-style: bold reverse; }
    DashboardPane #dash-nav #dash-note { width: 1fr; padding-left: 1; }
    DashboardPane #dash-views { height: 1fr; }
    DashboardPane #view-feed, DashboardPane #view-chats { height: 1fr; }
    DashboardPane #feed { height: 1fr; }
    DashboardPane #feed-detail-box { height: 7; border-top: solid $primary-darken-2; }
    DashboardPane #period-row { height: 1; }
    DashboardPane #period { width: 22; }
    DashboardPane #period-range { margin-left: 1; min-width: 0; }
    DashboardPane #period-name { width: 1fr; padding-left: 1; }
    DashboardPane #chats-period { height: 1; }
    DashboardPane #chat-stats { height: 1fr; }
    DashboardPane #view-alerts { height: 1fr; }
    DashboardPane #view-alerts > Vertical { width: 3fr; height: 1fr; }
    DashboardPane #view-alerts > #health-box { width: 2fr; margin-left: 1; }
    DashboardPane #alerts, DashboardPane #health { height: 1fr; }
    DashboardPane .section { text-style: bold; height: 1; }
    /* narrow (under NARROW columns): one top box at a time, full width; v flips them (#57) */
    DashboardPane.-narrow #dash-activity { display: none; width: 1fr; }
    DashboardPane.-narrow.-show-activity #dash-activity { display: block; }
    DashboardPane.-narrow.-show-activity #dash-bot { display: none; }
    /* short (under SHORT rows): the post's details take less, so the feed keeps rows */
    DashboardPane.-short #feed-detail-box { height: 4; }
    """

    BINDINGS: ClassVar[list[BindingType]] = [
        Binding("f", "view('feed')", "Feed", show=False),
        Binding("c", "view('chats')", "Chats", show=False),
        Binding("a", "view('alerts')", "Alerts", show=False),
        Binding("p", "pick_period", "Period"),
        Binding("d", "custom_range", "Dates"),
        Binding("v", "flip_top", "Flip"),
        # one key opens the service's actions (#83, the owner's option C); each then asks first, as
        # the buttons do. Named under the Bot box and in the keys panel, not in the footer (at 80
        # columns it would push the tab keys off it). On this pane only: Review's `s` is Send
        Binding("s", "service_menu", "Service", show=False),
    ]

    def __init__(self) -> None:
        super().__init__()
        self.snapshot: Snapshot | None = None
        self.services: dict[str, str] = {}
        self.choice = dd.PeriodChoice("7d")
        # the last numbers counted: (choice, when (monotonic), numbers, seconds it took)
        self._counted: tuple[dd.PeriodChoice, float, dd.PeriodStats, float] | None = None
        self._sort: tuple[str, bool] = ("total", True)
        self._chat_names: dict[str, str] = {}   # chat name as drawn -> as read, for sorting
        self._busy: str | None = None   # the service action running, if one is
        self._reading = False
        self._read_again = False   # asked for a fresh read while one was running
        self._feed: dict[str, Judged] = {}
        self._feed_keep: str | None = None   # the feed row selected before a failed read emptied it (#97)
        self._problems_shown = 0   # chats in the health table

    # ------------------------------------------------------------ layout

    def compose(self) -> ComposeResult:
        with Horizontal(id="dash-top"):
            with Vertical(id="dash-bot"):
                yield Static("loading…", id="status", classes="muted")
                with Horizontal(id="svc-row"):
                    with Horizontal(id="svc-buttons"):
                        yield Button("Start", id="svc-start", compact=True, variant="success")
                        yield Button("Stop", id="svc-stop", compact=True, variant="error")
                        yield Button("Restart", id="svc-restart", compact=True, variant="warning")
                    yield Static("", id="svc-name", classes="muted")
                yield Static("", id="svc-result", classes="muted")
            with Vertical(id="dash-activity"):
                with Horizontal(id="period-row"):
                    yield Dropdown([(name, kind) for kind, name in dd.PERIODS], value=self.choice.kind,
                                   allow_blank=False, compact=True, id="period")
                    yield Button("Dates…", id="period-range", compact=True)
                yield Static("", id="totals")
                yield Static("", id="chart")
        with Horizontal(id="dash-nav"):
            yield Button("Live feed [f]", id="nav-feed", compact=True, classes="-active")
            yield Button("Chats [c]", id="nav-chats", compact=True)
            yield Button("Alerts & health [a]", id="nav-alerts", compact=True)
            yield Static("", id="dash-note", classes="muted")
        with ContentSwitcher(initial="view-feed", id="dash-views"):
            with Vertical(id="view-feed"):
                yield DataTable(id="feed", cursor_type="row", zebra_stripes=True)
                with VerticalScroll(id="feed-detail-box"):
                    yield PostView("Select a message to see why it got its verdict.", id="feed-detail",
                                 classes="muted")
            with Vertical(id="view-chats"):
                yield Static("", id="chats-period", classes="muted")
                yield DataTable(id="chat-stats", cursor_type="row", zebra_stripes=True)
            with Horizontal(id="view-alerts"):
                with Vertical():
                    yield Label("Alerts", id="alerts-title", classes="section")
                    yield DataTable(id="alerts", cursor_type="row")
                with Vertical(id="health-box"):
                    yield Label("Chat health", id="health-title", classes="section")
                    yield DataTable(id="health", cursor_type="row")

    def on_mount(self) -> None:
        self.query_one("#feed", DataTable).add_columns("time", "chat", "verdict", "role", "reason")
        stats = self.query_one("#chat-stats", DataTable)
        for col in STAT_COLUMNS:
            stats.add_column(col, key=col)
        self.query_one("#alerts", DataTable).add_columns("when", "alert")
        self.query_one("#health", DataTable).add_columns("chat", "status", "detail")
        self.query_one("#dash-activity").border_title = "Activity"
        bot_box = self.query_one("#dash-bot")
        bot_box.border_title = "Bot"
        self.show_key_hints()
        self.query_one("#svc-name", Static).update(bot.SERVICES[self.mode])
        # the chart is drawn in the theme's colours (#102): draw it again when the theme changes
        self.app.theme_changed_signal.subscribe(self, self._theme_changed)

    def _theme_changed(self, _theme) -> None:
        if self.snapshot is not None:
            self._show_activity(self.snapshot)
            self._show_alerts(self.snapshot)   # the health table's status colour too
        self._show_status()   # its error and warning colours come from the theme too (#139)

    def on_resize(self, event: events.Resize) -> None:
        # NARROW and SHORT are the window's size, as the README says (this pane is 2 columns
        # narrower); a panel docked beside it (Textual's keys panel) narrows the pane too
        window = self.app.size
        narrow = window.width < NARROW or event.size.width < NARROW - 2
        if narrow != self.has_class("-narrow"):
            self.set_class(narrow, "-narrow")
            self._top_titles()
            self.refresh_bindings()
            self._focus_shown_box()
        self.set_class(window.height < SHORT, "-short")
        # the login line has a short and a long form: pick again once the new layout is in place
        self.call_after_refresh(self._show_status)

    def _top_titles(self) -> None:
        narrow = self.has_class("-narrow")
        if self.app.letter_keys:
            keys = "s service"   # the service's actions (#83)
            self.query_one("#dash-bot").border_subtitle = keys + ("  ·  v: activity" if narrow else "")
            self.query_one("#dash-activity").border_title = "Activity" + ("  (v: bot)" if narrow else "")
        else:   # the letter keys are off (#140): their actions are in the command palette
            self.query_one("#dash-bot").border_subtitle = "ctrl+p: Service" + (", Flip" if narrow else "")
            self.query_one("#dash-activity").border_title = "Activity" + ("  (ctrl+p: Flip)" if narrow else "")

    NAV: ClassVar[dict[str, str]] = {"feed": "Live feed", "chats": "Chats", "alerts": "Alerts & health"}

    def show_key_hints(self) -> None:
        """The keys named in this tab: the letter ones only while they work (#140)."""
        for view, label in self.NAV.items():
            # Content, not markup: as markup, "[f]" was taken for a style and never drawn
            self.query_one(f"#nav-{view}", Button).label = Content(label + self.app.key_hint(f" [{view[0]}]"))
        self._top_titles()
        self._show_status()
        if self.snapshot is not None:
            self._show_activity(self.snapshot)   # the Chats view's line names p and d

    def check_action(self, action: str, parameters: tuple[object, ...]) -> bool | None:
        if action == "flip_top":
            return self.has_class("-narrow")   # only while the two boxes don't fit side by side
        return True

    def action_flip_top(self) -> None:
        self.toggle_class("-show-activity")
        self._focus_shown_box()
        # the Bot box's wording depends on its width, which is 0 while it's hidden: pick it again
        self.call_after_refresh(self._show_status)

    def _show_top(self, which: str) -> None:
        """In a narrow window, show the top box `which` ("bot" or "activity"); both show in a wide one."""
        if self.has_class("-narrow"):
            self.set_class(which == "activity", "-show-activity")
            self._focus_shown_box()
            self.call_after_refresh(self._show_status)

    def _focus_shown_box(self) -> None:
        """If the focused widget is in a top box that is now hidden, move focus to the shown box's
        first focusable widget, or else to the feed, so focus is never on something unseen (#57)."""
        focused = self.screen.focused
        if focused is None:
            return
        boxes = [self.query_one("#dash-bot"), self.query_one("#dash-activity")]
        hidden = next((b for b in boxes if b in focused.ancestors and not self._top_box_shown(b)), None)
        if hidden is None:
            return
        shown = next(b for b in boxes if b is not hidden)
        target = next((w for w in shown.query("*") if w.focusable), None) if self._top_box_shown(shown) else None
        (target or self.query_one("#feed", DataTable)).focus()

    def _top_box_shown(self, box: Widget) -> bool:
        if not self.has_class("-narrow"):
            return True
        return (box.id == "dash-activity") == self.has_class("-show-activity")

    def on_show(self) -> None:
        self.focus_main()

    def focus_main(self) -> None:
        """Focus the feed when the tab is shown (or its key pressed again), so f / c / a and
        the arrow keys work at once; focus already in this tab stays where it is."""
        focused = self.screen.focused
        if focused is None or self not in focused.ancestors:
            self.query_one("#feed", DataTable).focus()

    def on_descendant_focus(self, event: events.DescendantFocus) -> None:
        # When another tab is shown while a widget here has focus, Textual hands focus to a
        # sibling of that widget, which is still in this (now hidden) tab, and TabbedContent
        # then switches back to this tab: the number keys would never leave the dashboard.
        # Don't let a focus change in a hidden tab switch tabs; give focus to the tab bar.
        tabs = next((a for a in self.ancestors if isinstance(a, TabbedContent)), None)
        pane = self.parent
        if tabs is not None and pane is not None and pane.id and tabs.active != pane.id:
            event.stop()
            bar = self.screen.query(Tabs)
            self.screen.set_focus(bar.first() if bar else None)

    # ------------------------------------------------------------ state

    @property
    def paths(self):
        return self.app.paths  # type: ignore[attr-defined]

    @property
    def mode(self) -> str:
        """The service this screen controls: the one matching the state file it shows."""
        return "dry-run" if self.paths.dry_run else "real"

    def reload(self) -> None:
        self._request_state(again=False)
        self._load_services()

    def _request_state(self, again: bool = True) -> None:
        """Read the state file, unless a read is already running: a read stuck on
        a locked file must not pile up threads. With `again` (the period or the
        service changed), one more read follows the running one."""
        if not self._reading:
            self._load_state()
        elif again:
            self._read_again = True

    def _live(self) -> bool:
        """Mounted and still running. Defensive (#143): removing this pane takes its widgets
        away before it stops its workers, and so does the test harness's shutdown, while
        `is_mounted` stays true. A read that ends in between must not touch the widgets
        already gone. A real quit stops the workers first, so it never hits this."""
        return self.is_mounted and self.is_running

    @work(exclusive=True, group="dash-state")
    async def _load_state(self) -> None:
        self._reading = True
        try:
            choice = self.choice
            reuse = None
            if self._counted is not None:
                was, at, numbers, cost = self._counted
                if was == choice and cost > SLOW_SECONDS and time.monotonic() - at < SLOW_REUSE_SECONDS:
                    reuse = numbers
            snap = await asyncio.to_thread(load_snapshot, self.paths.state, choice, reuse)
            if snap.period is not None and snap.period is not reuse:
                self._counted = (choice, time.monotonic(), snap.period, snap.period_cost)
        finally:
            self._reading = False
        if self._live():
            self._apply(snap)
            if self._read_again:
                self._read_again = False
                self._load_state()

    @work(exclusive=True, group="dash-services")
    async def _load_services(self) -> None:
        async def one(mode: str) -> str:
            try:
                return await bot.service_state(mode)
            except OSError:
                return "unknown"
        states = await asyncio.gather(*(one(m) for m in bot.SERVICES))
        self.services = dict(zip(bot.SERVICES, states))
        if self._live():
            self._show_status()

    # ---------------------------------------------------------- render

    def _apply(self, snap: Snapshot) -> None:
        old = self.snapshot
        self.snapshot = snap
        self._show_status()
        self._show_activity(snap)
        if old is None or old.feed != snap.feed or old.error != snap.error:
            self._show_feed(snap)
        if old is None or old.stats != snap.stats:
            self._show_stats(snap)
        if old is None or old.alerts != snap.alerts or old.problems != snap.problems or old.error != snap.error:
            self._show_alerts(snap)

    def _show_status(self) -> None:
        status = self.query_one("#status", Static)
        out = self._status_text(show_service=True)
        snap = self.snapshot
        if snap is not None and snap.exists and not snap.busy and not snap.error and snap.login_needed:
            # the owner's choice B (#100): where the login line leaves no room (80 x 24), the Service
            # row gives way, so Mode and the pending count stay in the box; it stays wherever it fits
            width = status.content_region.width
            room = self.query_one("#dash-bot").content_region.height - 1   # the buttons' row
            if width > 0 and len(out.wrap(self.app.console, width)) > room:
                out = self._status_text(show_service=False)
        status.remove_class("muted")
        status.update(out)

    def _status_text(self, show_service: bool) -> Text:
        snap = self.snapshot
        out = Text()

        def row(label: str, *parts: tuple[str, str]) -> None:
            out.append(f"{label:<9}", style="bold")
            for text, style in parts:
                out.append(text, style=style)
            out.append("\n")

        def svc(mode: str) -> tuple[str, str]:
            st = self.services.get(mode, "…")
            style = "green" if st == "active" else tone(self.app, "error") if st == "failed" else "dim"
            if st == "unknown":
                st = "unknown (no systemctl?)" if all(v == "unknown" for v in self.services.values()) else st
            return st, style

        login_line = snap is not None and snap.exists and not snap.busy and not snap.error and snap.login_needed
        narrow = self.query_one("#status", Static).content_region.width < LOGIN_WIDE
        if login_line:
            # first, so it shows even when the box is too short for the rest (80 x 24), and
            # short there; bold, in words (no new colour: red reads below 4.5:1 in the dark theme)
            # "not logged in": true after a log-out and on a first start before `telenotify login`
            out.append("Not logged in: " if narrow else "Not logged in to Telegram. ", style="bold")
            # Stop first: `telenotify login` can't share TDLib's folder with the bot systemd keeps restarting
            out.append("Stop, run ")
            out.append("telenotify login", style="bold")
            out.append(", then Start.\n")

        label = {"real": "real", "dry-run": "dry run"}
        parts: list[tuple[str, str]] = []
        for i, m in enumerate(bot.SERVICES):
            if i:
                parts.append((" · ", "dim"))
            parts.append((f"{label[m]}: ", "bold" if m == self.mode else ""))
            parts.append(svc(m))
        if show_service:
            row("Service", *parts)

        if snap is None:
            out.append("reading the state file…", style="dim")
        elif snap.busy:
            out.append(BUSY_NOTE, style="bold")   # words, theme colours: readable in both themes
        elif snap.error:
            # words, not the exception (#98), in a colour readable in both themes and NO_COLOR (#139)
            out.append(unreadable_note(bot.SERVICES[self.mode]), style=tone(self.app, "error"))
        elif not snap.exists:
            out.append(f"No state file yet ({clean(self.paths.state.name)}).\n", style="dim")
            out.append("Start the bot in this mode to see it here.", style="dim")
        else:
            now = snap.now
            mode = snap.mode or self.mode
            if snap.last_alive is None:
                alive = ("never seen", "dim")
            elif now - snap.last_alive < ALIVE_SECONDS:
                alive = (f"alive (seen {fmt_age(now - snap.last_alive)} ago)", "green")
            else:
                alive = (f"not seen for {fmt_age(now - snap.last_alive)}", tone(self.app, "error"))
            row("Mode", (mode, "bold"), ("  ·  ", "dim"), alive)
            stale = snap.last_alive is None or now - snap.last_alive >= ALIVE_SECONDS
            if stale:
                # the stored connection is whatever the bot last wrote: after a crash it still says "ready"
                conn, conn_style = "not running", "dim"
            else:
                conn = snap.connection or "unknown"
                conn_style = "green" if conn == "ready" else "dim" if conn == "unknown" else tone(self.app, "warning")
            up = []
            if snap.started_at and not stale:
                up = [("  ·  ", "dim"), (f"up {fmt_age(now - snap.started_at)}", "")]
            if not snap.login_needed:   # the first line already says it: keep the box short enough for the buttons
                row("Telegram", (conn, conn_style), *up)
            if snap.pending:
                row("Review", (f"{snap.pending} pending", f"bold {tone(self.app, 'warning')}"), ("  press 2 to review", "dim"))
            else:
                row("Review", ("nothing pending", "dim"))
            if snap.alerts:
                a = snap.alerts[0]
                row("Alerts", (f"{len(snap.alerts)}", ""),
                    (f"  last {fmt_age(now - a.at)} ago{self.app.key_hint(', press a')}", "dim"))
        out.rstrip()
        return out

    def _show_activity(self, snap: Snapshot) -> None:
        totals = self.query_one("#totals", Static)
        chart = self.query_one("#chart", Static)
        box = self.query_one("#dash-activity")
        note = self.query_one("#chats-period", Static)
        ps = snap.period
        if not snap.exists or snap.error or ps is None:
            totals.update(Text(problem_note(snap) or "No activity to show.", style="dim"))
            chart.update("")
            box.border_subtitle = ""
            note.update(Text(problem_note(snap), style="dim"))
            return
        by = {"day": "by day", "week": "by week", "month": "by month", "year": "by year"}[ps.bucket]
        box.border_subtitle = f"{ps.period.describe()} · {by}"
        whole = "   whole days, today included" if ps.period.kind in ("7d", "30d") else ""
        keys = "p: change the period, d: pick dates" if self.app.letter_keys else "ctrl+p: Period, Dates"
        note.update(Text(f"{ps.period.describe()}{whole}   ({keys})", style="dim"))
        tot = ps.totals
        t = Text()
        m = SERIES_MARK
        t.append(f"{'judged':>8}{m['publish'] + 'publish':>9}{m['review'] + 'review':>8}"
                 f"{m['reject'] + 'reject':>8}{'forwarded':>11}\n", style="bold")
        # the numbers in the text colour: the marks above name the series (#118)
        t.append(f"{tot.judged:>8}{tot.publish:>9}{tot.review:>8}{tot.reject:>8}")
        t.append(f"{tot.forwarded:>11}", style="bold")
        totals.update(t)
        if tot.judged:
            chart.update(render_chart(ps.bars, ps.bucket, colours=series_colours(self.app.theme_variables)))
        else:
            chart.update(Text("nothing judged in this period", style="dim"))

    def _show_feed(self, snap: Snapshot) -> None:
        table = self.query_one("#feed", DataTable)
        keep = None
        if table.row_count and table.cursor_row is not None:
            try:
                keep = table.coordinate_to_cell_key((table.cursor_row, 0)).row_key.value
            except CellDoesNotExist:
                keep = None
        if keep is None:   # emptied by a failed read: the row selected before it
            keep = self._feed_keep
        self._feed_keep = keep if snap.error else None
        table.clear()
        self._feed = {}
        for j in snap.feed:
            key = f"{j.chat_id}:{j.msg_id}"
            if key in self._feed:
                continue
            self._feed[key] = j
            style = VERDICT_STYLE.get(j.verdict, "")
            table.add_row(fmt_time(j.at, snap.now), Text(visual(j.chat_title), overflow="ellipsis"),
                          Text(j.verdict, style=style), Text(visual(j.role)),
                          Text(visual(first_reason(j.reasons)), style=style), key=key)
        if not snap.feed:
            self._detail(None, problem_note(snap) or ("Nothing judged yet." if snap.exists else "No state file yet."))
            return
        if keep in self._feed:
            table.move_cursor(row=table.get_row_index(keep))
        else:
            self._detail(snap.feed[0])

    def _detail(self, j: Judged | None, note: str = "") -> None:
        box = self.query_one("#feed-detail", Static)
        if j is None:
            box.update(Text(note, style="dim"))
            return
        t = Text()
        t.append(f"{j.verdict}", style="bold " + VERDICT_STYLE.get(j.verdict, ""))
        t.append(f"  {visual(j.chat_title)}  ·  {visual(j.action)}", style="dim")
        if j.role:
            t.append(f"  ·  role: {visual(j.role)}")
        for r in [r.strip() for r in j.reasons.split(";") if r.strip()] or ["(no reasons recorded)"]:
            t.append(f"\n  - {visual(r)}")
        if not j.text.strip():
            box.update(t)
            return
        t.append("\n")   # a blank line, then the post
        box.update(Block(j.text.strip(), style="italic", head=t))

    @on(DataTable.RowHighlighted, "#feed")
    @on(DataTable.RowSelected, "#feed")
    def _feed_row(self, event: DataTable.RowHighlighted | DataTable.RowSelected) -> None:
        if event.row_key is None:   # an empty feed (e.g. the state file was locked): nothing to show
            return
        j = self._feed.get(event.row_key.value)
        if j is not None:
            self._detail(j)

    def _show_stats(self, snap: Snapshot) -> None:
        table = self.query_one("#chat-stats", DataTable)
        table.clear()
        self._chat_names = {}
        for s in snap.stats:
            shown = visual(s.chat or "?")
            self._chat_names[shown] = (s.chat or "?").casefold()   # sorted by the name as read, not as drawn
            table.add_row(Text(shown), s.total, s.publish, s.review, s.reject, s.forwarded)
        self._sort_stats()

    def _sort_stats(self) -> None:
        table = self.query_one("#chat-stats", DataTable)
        if not table.row_count:
            return
        col, reverse = self._sort
        key = (lambda v: self._chat_names.get(str(v), str(v).casefold())) if col == "chat" else None
        table.sort(col, key=key, reverse=reverse)

    @on(DataTable.HeaderSelected, "#chat-stats")
    def _sort_by(self, event: DataTable.HeaderSelected) -> None:
        col = str(event.column_key.value)
        cur, rev = self._sort
        self._sort = (col, not rev) if col == cur else (col, col != "chat")
        self._sort_stats()

    # --------------------------------------------------------- period

    def _set_choice(self, choice: dd.PeriodChoice) -> None:
        """Show `choice` and count it. A custom range gets its own entry in the
        picker (CUSTOM_SHOWN), so picking "Custom range…" again is a change
        that opens the dates form."""
        self.choice = choice
        sel = self.query_one("#period", Select)
        options = [(name, kind) for kind, name in dd.PERIODS]
        value = choice.kind
        if choice.kind == "custom" and choice.first and choice.last:
            p = dd.Period("custom", choice.first, choice.last)
            options.insert(-1, (p.describe(), CUSTOM_SHOWN))
            value = CUSTOM_SHOWN
        with sel.prevent(Select.Changed):
            sel.set_options(options)
            sel.value = value
        self._request_state()

    @on(Select.Changed, "#period")
    def _period_changed(self, event: Select.Changed) -> None:
        event.stop()
        kind = str(event.value)
        if kind == CUSTOM_SHOWN or (kind == self.choice.kind and kind != "custom"):
            return
        if kind == "custom":
            self.action_custom_range()
        else:
            self._set_choice(dd.PeriodChoice(kind))

    @on(Button.Pressed, "#period-range")
    def _range_button(self, event: Button.Pressed) -> None:
        event.stop()
        self.action_custom_range()

    def action_pick_period(self) -> None:
        self._show_top("activity")   # in a narrow window the picker is in the box shown on the right
        sel = self.query_one("#period", Select)
        sel.focus()
        sel.expanded = True

    def action_custom_range(self) -> None:
        """Ask for the days; the form starts with the period shown now. The answer shows in the
        Activity box, so a narrow window shows that box first and keeps it shown afterwards."""
        self._show_top("activity")
        ps = self.snapshot.period if self.snapshot is not None else None
        if ps is not None:
            first, last = ps.period.first, ps.period.last
        else:
            first = last = dd.today()

        def answered(days: tuple[date, date] | None) -> None:
            if days is None:   # cancelled: the picker goes back to what is shown
                self._set_choice(self.choice)
            else:
                self._set_choice(dd.PeriodChoice("custom", *days))

        self.app.push_screen(RangeScreen(first, last), answered)

    def _show_alerts(self, snap: Snapshot) -> None:
        note = self.query_one("#dash-note", Static)
        alerts_title = self.query_one("#alerts-title", Label)
        health_title = self.query_one("#health-title", Label)
        if snap.error:   # a failed read keeps the rows read last and says they are from then (#96)
            if self._problems_shown or self.query_one("#alerts", DataTable).row_count:
                alerts_title.update(KEPT_ALERTS)
                health_title.update(KEPT_HEALTH)
            else:   # no rows to keep (nothing read yet): the titles don't promise any
                alerts_title.update("Alerts")
                health_title.update("Chat health")
                note.update(NOT_SHOWN_NOTE)   # short: the note shares its row with the buttons (80 columns)
            return
        alerts_title.update("Alerts")
        health_title.update("Chat health")
        alerts = self.query_one("#alerts", DataTable)
        alerts.clear()
        for a in snap.alerts:
            alerts.add_row(fmt_time(a.at, snap.now), Text(visual(a.text)))
        health = self.query_one("#health", DataTable)
        health.clear()
        for p in snap.problems:
            style = "dim" if p.status == "silent" else tone(self.app, "error")
            health.add_row(Text(visual(p.title)), Text(visual(p.status), style=style), Text(visual(p.detail)))
        self._problems_shown = len(snap.problems)
        bits = []
        if snap.problems:
            bits.append(f"{len(snap.problems)} chat(s) need a look")
        note.update(Content.styled("  ".join(bits), "$tn-warning") if bits else "")   # readable in NO_COLOR (#139)

    # ---------------------------------------------------------- views

    def action_view(self, view: str) -> None:
        self.query_one("#dash-views", ContentSwitcher).current = f"view-{view}"
        for b in self.query("#dash-nav Button"):
            b.set_class(b.id == f"nav-{view}", "-active")
        target = {"feed": "#feed", "chats": "#chat-stats", "alerts": "#alerts"}[view]
        self.query_one(target).focus()

    @on(Button.Pressed, "#dash-nav Button")
    def _nav(self, event: Button.Pressed) -> None:
        event.stop()
        self.action_view(str(event.button.id).removeprefix("nav-"))

    # -------------------------------------------------------- service

    @on(Button.Pressed, "#svc-buttons Button")
    def _service_button(self, event: Button.Pressed) -> None:
        event.stop()
        self.action_service(str(event.button.id).removeprefix("svc-"))

    def action_service_menu(self) -> None:
        """`s`: the service's actions in a menu; the one picked asks first, as its button does."""
        self._show_top("bot")   # a narrow window shows the Bot box, where the answer appears

        def picked(action: str | None) -> None:
            if action:
                self.action_service(action)

        self.app.push_screen(ServiceMenu(bot.SERVICES[self.mode], self._busy), picked)

    def action_service(self, action: str) -> None:
        """Start, stop or restart this mode's service (a button, or picked in the `s` menu), after asking."""
        if self._busy:
            return
        self._show_top("bot")   # a narrow window shows the Bot box, where the answer appears
        name = bot.SERVICES[self.mode]

        def answered(yes: bool | None) -> None:
            if yes:
                self._run_service(action)
            else:
                self.query_one("#svc-result", Static).update(Text(f"{action} cancelled", style="dim"))

        if self.mode == "dry-run":
            what = {"start": "It starts judging the watched chats' posts (a dry run forwards nothing).",
                    "stop": "It stops judging posts until you start it again (a dry run forwards nothing).",
                    "restart": "It reconnects; posts that arrive meanwhile are judged when it's back."}.get(action, "")
        else:
            what = {"start": "It starts reading the watched chats and forwarding matches.",
                    "stop": "It stops reading chats and forwarding matches until you start it again.",
                    "restart": "It reconnects; posts that arrive meanwhile are handled when it's back."}.get(
                action, "")
        label = {"start": "Start the bot", "stop": "Stop the bot", "restart": "Restart the bot"}.get(
            action, action.capitalize())
        self.app.push_screen(ConfirmScreen(f"{action.capitalize()} {name} ({self.mode})? {what}".strip(),
                                           label, destructive=action == "stop"), answered)

    @work(exclusive=True, group="dash-action")
    async def _run_service(self, action: str) -> None:
        result = self.query_one("#svc-result", Static)
        name = bot.SERVICES[self.mode]
        self._busy = action
        for b in self.query("#svc-buttons Button"):
            b.disabled = True
        self.refresh_bindings()
        result.update(Text(f"{action} {name}…", style="dim"))
        try:
            ok, msg = await bot.service_action(self.mode, action)
        except (OSError, ValueError) as e:
            ok, msg = False, str(e)
        finally:
            self._busy = None
            for b in self.query("#svc-buttons Button"):
                b.disabled = False
            self.refresh_bindings()
            for screen in self.app.screen_stack:   # a menu opened meanwhile: its items on again
                if isinstance(screen, ServiceMenu):
                    screen.set_busy(None)
        if ok:
            result.update(Content.styled(f"{action} {name}: done", "$tn-success"))
        else:   # Content with the theme's variable: right again after a theme change (#139)
            result.update(Content.styled(f"{action} {name} failed: {msg or 'no reason given'}", "$tn-error"))
        self._load_services()
        self._request_state()
