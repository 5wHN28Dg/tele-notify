import asyncio
import dataclasses
import sqlite3
import sys
import threading
import time
import traceback
from typing import Self

import pytest
from conftest import BAD, GOOD, UNCLEAR
from textual.widgets import Button, DataTable, Input, Select, Static, TextArea

from telenotify_tui import bot
from telenotify_tui.app import TeleNotifyApp
from telenotify_tui.postview import PostView
from telenotify_tui.screens import search_data
from telenotify_tui.screens.search import (
    JUDGE_CANCELLED_BOX,
    JUDGE_CANCELLED_CHANGED,
    SearchPane,
    cancel_note,
    row_key,
)
from telenotify_tui.store import Store


def search_bar(app) -> str:
    """The search bar's row as drawn (the cell grid of a screenshot)."""
    from audit import svg
    w, h = app.size
    lines = svg.text(app.export_screenshot(), w, h).splitlines()
    bar = app.query_one("#search-bar").region
    return "\n".join(lines[bar.y:bar.bottom])


def text_of(app, selector: str) -> str:
    """What the widget shows, in reading order (a post body is drawn right to
    left where it should be; test_rtl.py checks how it is drawn)."""
    w = app.query_one(selector, Static)
    return str(w.content) if isinstance(w, PostView) else str(w.render())


async def settle(app, pilot) -> None:
    """Let the search (read in a thread) finish and its results show."""
    for _ in range(3):
        await pilot.pause()
        await app.workers.wait_for_complete()
    await pilot.pause()


async def open_search(app, pilot):
    await pilot.press("3")
    await settle(app, pilot)
    return app.query_one(SearchPane)


def fake_binary(paths, tmp_path):
    b = tmp_path / "telenotify"
    b.write_text("#!/bin/sh\nexit 1\n")
    b.chmod(0o755)
    return dataclasses.replace(paths, binary=b)


async def test_lists_everything_then_typing_filters(paths):
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await open_search(app, pilot)
        table = app.query_one("#results", DataTable)
        assert table.row_count == 4
        assert "4 results" in text_of(app, "#count")
        app.query_one("#q", Input).focus()
        await pilot.press(*"محاسب")
        await pilot.pause(0.6)  # the typing pause triggers the search
        await settle(app, pilot)
        assert table.row_count == 1
        assert app.query_one(SearchPane)._selected.text == BAD
        app.query_one("#q", Input).value = ""
        await pilot.press(*"location", "enter")  # Enter searches right away
        await settle(app, pilot)
        assert table.row_count == 1 and "1 result" in text_of(app, "#count")


async def test_verdict_and_chat_filters(paths):
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await open_search(app, pilot)
        table = app.query_one("#results", DataTable)
        app.query_one("#verdict", Select).value = "reject"
        await settle(app, pilot)
        assert table.row_count == 2
        chat = app.query_one("#chat", Select)
        values = [v for _, v in chat._options]
        assert -1 in values and -2 in values and -3 in values  # judged chats plus known chats
        chat.value = -1
        await settle(app, pilot)
        assert table.row_count == 0 and "0 results" in text_of(app, "#count")
        app.query_one("#verdict", Select).value = "all"
        await settle(app, pilot)
        assert table.row_count == 2


async def test_selecting_a_row_shows_reasons_and_text(paths):
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await open_search(app, pilot)
        table = app.query_one("#results", DataTable)
        table.focus()
        await pilot.press("down")  # second newest: the review post
        await pilot.pause()
        reasons = text_of(app, "#detail-reasons")
        assert "• role" in reasons and "• no sign of level either way" in reasons
        assert "Basra Jobs" in text_of(app, "#search-detail-head") and "action: review" in text_of(app, "#search-detail-head")
        assert "ارسال السيرة الذاتية" in text_of(app, "#search-detail-text")


async def test_empty_text_says_so(paths, tmp_path):
    db = sqlite3.connect(paths.state)
    db.execute("UPDATE processed SET raw_text = NULL WHERE msg_id = 5")
    db.commit()
    db.close()
    paths = fake_binary(paths, tmp_path)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await open_search(app, pilot)
        app.query_one("#q", Input).value = "no matching role"
        await pilot.pause()
        app.query_one(SearchPane).run_search()
        await settle(app, pilot)
        assert app.query_one("#results", DataTable).row_count == 1
        assert "wasn't stored" in text_of(app, "#search-detail-text")
        assert app.query_one("#rejudge", Button).disabled


async def test_rejudge_shows_then_and_now_and_flags_a_change(paths, tmp_path, monkeypatch):
    calls = []

    async def fake_check(binary, config, text, scrape=False, show_text=False):
        calls.append((text, scrape, show_text))
        return bot.Verdict("publish", ["role: محاسب", "location: baghdad"], text="read: " + text)

    monkeypatch.setattr(bot, "check", fake_check)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        pane = await open_search(app, pilot)
        app.query_one("#verdict", Select).value = "reject"
        await settle(app, pilot)
        app.query_one("#results", DataTable).focus()
        await pilot.press("j")
        await app.workers.wait_for_complete()
        await pilot.pause()
        out = text_of(app, "#judge-result")
        assert "then: reject" in out and "now: publish" in out and "CHANGED" in out
        assert "• location: baghdad" in out
        assert calls == [(BAD, False, False)]
        await pilot.press("J")  # following links shows what was read
        await app.workers.wait_for_complete()
        await pilot.pause()
        assert calls[-1] == (BAD, True, True)
        assert "read: " + BAD in text_of(app, "#judge-result")
        assert pane._selected.text == BAD


async def test_rejudge_error_is_shown_not_raised(paths, tmp_path, monkeypatch):
    async def broken(*a, **k):
        raise RuntimeError("boom")

    monkeypatch.setattr(bot, "check", broken)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await open_search(app, pilot)
        await pilot.click("#rejudge")
        await app.workers.wait_for_complete()
        await pilot.pause()
        assert "Couldn't judge: boom" in text_of(app, "#judge-result")


async def test_missing_binary_disables_rejudge(paths):
    app = TeleNotifyApp(dataclasses.replace(paths, binary=None), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await open_search(app, pilot)
        assert app.query_one("#rejudge", Button).disabled
        assert "wasn't found" in text_of(app, "#judge-note")


async def test_missing_state_file(paths, tmp_path):
    app = TeleNotifyApp(dataclasses.replace(paths, state=tmp_path / "nope.sqlite3"), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await open_search(app, pilot)
        assert app.query_one("#results", DataTable).row_count == 0
        assert "no state file" in text_of(app, "#count")


async def test_paste_mode_returns_a_verdict(paths, tmp_path, monkeypatch):
    async def fake_check(binary, config, text, scrape=False, show_text=False):
        return bot.Verdict("review", ["no sign of level"]) if "test" in text else bot.Verdict("reject")

    monkeypatch.setattr(bot, "check", fake_check)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        pane = await open_search(app, pilot)
        app.query_one("#results", DataTable).focus()
        await pilot.press("p")
        assert pane.has_class("pasting")
        area = app.query_one("#paste-text", TextArea)
        assert area.has_focus
        await pilot.press(*"a test post")
        await pilot.click("#paste-judge")
        await app.workers.wait_for_complete()
        await pilot.pause()
        out = text_of(app, "#paste-result")
        assert "verdict: review" in out and "• no sign of level" in out
        await pilot.press("escape")
        assert not pane.has_class("pasting")


async def test_rejudge_good_post_with_the_real_binary(paths, binary):
    app = TeleNotifyApp(dataclasses.replace(paths, binary=binary), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        pane = await open_search(app, pilot)
        app.query_one("#q", Input).focus()
        await pilot.press(*"entry level", "enter")  # Enter also moves to the results
        await settle(app, pilot)
        assert pane._selected.text == GOOD
        assert app.query_one("#results", DataTable).has_focus
        await pilot.press("j")
        await app.workers.wait_for_complete()
        await pilot.pause()
        out = text_of(app, "#judge-result")
        assert "now: publish" in out and "(same)" in out, out


def test_search_data_chat_filter_and_chats(state):
    with Store(state) as s:
        assert [j.msg_id for j in search_data.search(s, "", chat_id=-2)] == [5, 6]
        assert [j.msg_id for j in search_data.search(s, "", verdict="publish", chat_id=-1)] == [10]
        titles = [t for _, t in search_data.judged_chats(s)]
        assert titles == ["Basra Jobs", "Blocked Channel", "Family", "Iraq Jobs"]
    assert search_data.split_reasons("a; b ;; c") == ["a", "b", "c"]



def test_main_reason_skips_gather_notes():
    from telenotify_tui.screens import search_data as sd
    assert sd.main_reason("read 34 characters from an image; no matching role") == "no matching role"
    assert sd.main_reason("LinkedIn job download failed: 404; role (rkTitle): it support") == "role (rkTitle): it support"
    assert sd.main_reason("read 0 characters from an image") == "read 0 characters from an image"
    assert sd.main_reason("") == ""


# ------------------------------------------------- issue #56: no freezes

SLOW_QUERY = 1.0   # a blocking query would stall the loop this long; the limit is half of it


class LoopWatch:
    """Measures how late a 20 ms ticker on the event loop runs: the longest the loop was blocked."""

    def __init__(self) -> None:
        self.worst = 0.0
        self._task: asyncio.Task | None = None

    async def _tick(self) -> None:
        while True:
            t = time.monotonic()
            await asyncio.sleep(0.02)
            self.worst = max(self.worst, time.monotonic() - t - 0.02)

    def __enter__(self) -> Self:
        self._task = asyncio.get_running_loop().create_task(self._tick())
        return self

    def __exit__(self, *exc: object) -> None:
        if self._task is not None:
            self._task.cancel()


def slow_queries(monkeypatch, secs: float = SLOW_QUERY) -> list[str]:
    """Make the search screen's two queries slow, and record the thread each ran on."""
    threads: list[str] = []
    search, chats = search_data.search, search_data.judged_chats

    def slow_search(*a, **k):
        threads.append(threading.current_thread().name)
        time.sleep(secs)
        return search(*a, **k)

    def slow_chats(*a, **k):
        threads.append(threading.current_thread().name)
        time.sleep(secs)
        return chats(*a, **k)

    monkeypatch.setattr(search_data, "search", slow_search)
    monkeypatch.setattr(search_data, "judged_chats", slow_chats)
    return threads


async def test_slow_search_never_blocks_the_screen(paths, monkeypatch):
    """Showing Search, typing and changing a filter on a big state file: the queries
    run off the event loop, a loading note shows meanwhile, then the results."""
    threads = slow_queries(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        with LoopWatch() as watch:
            await pilot.press("3")
            await pilot.pause(0.1)
            assert "searching" in text_of(app, "#count")
            await settle(app, pilot)
            assert "4 results" in text_of(app, "#count")
            app.query_one("#q", Input).focus()
            await pilot.press(*"location", "enter")
            await settle(app, pilot)
            assert "1 result" in text_of(app, "#count")
            app.query_one("#verdict", Select).value = "reject"
            await settle(app, pilot)
            assert "0 results" in text_of(app, "#count")
        assert watch.worst < SLOW_QUERY / 2, f"event loop blocked {watch.worst:.2f} s"
        assert threads and threading.main_thread().name not in threads


async def test_start_up_runs_no_search_before_the_tab_is_shown(paths, monkeypatch):
    """The filters' first Changed messages at mount must not search the hidden tab (it held up the first tab)."""
    threads = slow_queries(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await settle(app, pilot)
        assert threads == []
        await pilot.press("3")
        await settle(app, pilot)
        assert len(threads) == 2   # the chat list and one search


async def until(pilot, ready, what: str) -> None:
    """Wait until `ready()` holds. Pilot's own waits can return early on a busy
    machine (they judge "idle" by CPU time), so a step that must have happened
    is waited for by its result."""
    for _ in range(200):
        if ready():
            return
        await pilot.pause(0.01)
    raise AssertionError(f"never happened: {what}")


async def test_a_newer_search_wins_over_a_slower_older_one(paths, monkeypatch):
    search = search_data.search
    queries: list[str] = []
    release = threading.Event()   # the slow search waits for this, so it is surely still running
    slow_done = threading.Event()

    def slow_for_location(store, query, *a, **k):
        queries.append(query)
        if query == "location":
            release.wait(10)
            slow_done.set()
        return search(store, query, *a, **k)

    monkeypatch.setattr(search_data, "search", slow_for_location)
    # Only Enter searches here: a pause of 0.35 s on a busy runner would let the
    # typing debounce search a half-typed or empty box and move the focus.
    from telenotify_tui.screens import search as search_mod
    monkeypatch.setattr(search_mod, "DEBOUNCE_SECONDS", 3600)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            await open_search(app, pilot)
            await settle(app, pilot)
            box = app.query_one("#q", Input)
            table = app.query_one("#results", DataTable)
            box.focus()
            await pilot.press(*"location", "enter")    # slow
            # pilot.press can return before Enter reaches the pane. Clearing the box
            # then would make that late Enter search the empty box and move the
            # focus to the table after box.focus() below, so "Iraq" went to the
            # table and all 4 rows showed (#134). Wait for the slow search itself.
            await until(pilot, lambda: "location" in queries and app.focused is table,
                        "the slow search started and Enter moved to the results")
            box.value = ""
            box.focus()                                # (Enter moved focus to the results table)
            await until(pilot, lambda: app.focused is box, "the box has the focus again")
            await pilot.press(*"Iraq", "enter")        # fast, typed while the slow one runs
            await until(pilot, lambda: "Iraq" in queries, "the newer search started")
            assert not slow_done.is_set()              # the slow one was still running then
            await until(pilot, lambda: "2 results" in text_of(app, "#count"), "the newer results show")
            release.set()                              # now the older, slower one finishes
            await until(pilot, slow_done.is_set, "the slow search finished")
            await settle(app, pilot)
            assert queries.index("location") < queries.index("Iraq")
            assert app.query_one("#results", DataTable).row_count == 2
            assert "2 results" in text_of(app, "#count")
        finally:
            release.set()                              # never leave the slow thread waiting at teardown


def gated_location(monkeypatch, slow: str = "location") -> tuple[list[str], threading.Event]:
    """Make the search for `slow` with no verdict filter wait for the returned
    event, so it is surely still running while the test acts; record every
    query searched."""
    search = search_data.search
    queries: list[str] = []
    release = threading.Event()

    def slow_for_location(store, query, verdict=None, *a, **k):
        queries.append(query)
        if query == slow and verdict is None:
            release.wait(10)
        return search(store, query, verdict, *a, **k)

    monkeypatch.setattr(search_data, "search", slow_for_location)
    return queries, release


def no_typing_search(monkeypatch) -> None:
    """Only Enter (or ctrl+r) searches: see test_a_newer_search_wins_over_a_slower_older_one."""
    from telenotify_tui.screens import search as search_mod
    monkeypatch.setattr(search_mod, "DEBOUNCE_SECONDS", 3600)


async def test_typing_after_a_replaced_enter_keeps_the_focus_in_the_box(paths, monkeypatch):
    """Enter on a slow query, back to the box, type again and pause: the typing
    search must not inherit the older Enter's move to the results (#149)."""
    queries, release = gated_location(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane = await open_search(app, pilot)
            box = app.query_one("#q", Input)
            table = app.query_one("#results", DataTable)
            box.focus()
            await pilot.press(*"location", "enter")    # slow; rows are shown, so Enter moves at once
            await until(pilot, lambda: "location" in queries and app.focused is table,
                        "the slow search started and Enter moved to the results")
            box.value = ""
            box.focus()
            await until(pilot, lambda: app.focused is box, "the box has the focus again")
            await pilot.press(*"Iraq")                 # no Enter: the typing debounce searches
            await until(pilot, lambda: "Iraq" in queries and pane._pending is None
                        and "2 results" in text_of(app, "#count"),
                        "the typing search ran and its results show")
            assert app.focused is box
            await pilot.press("x")
            await until(pilot, lambda: box.value == "Iraqx", "the next letter reached the box")
            assert app.focused is box
        finally:
            release.set()                              # never leave the slow thread waiting at teardown


async def test_an_enter_during_a_slow_search_still_moves_to_the_results(paths, monkeypatch):
    """With an empty table, Enter on a slow query, then Enter on another while it
    runs: the newer Enter's results arrive and the focus moves to them. The
    letters typed just before each Enter must not cancel that Enter's own move."""
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane = await open_search(app, pilot)
            box = app.query_one("#q", Input)
            table = app.query_one("#results", DataTable)
            box.focus()
            await pilot.press(*"zzz", "enter")
            await until(pilot, lambda: "zzz" in queries and pane._pending is None
                        and "0 results" in text_of(app, "#count"), "the empty results show")
            assert app.focused is box
            box.value = ""
            await pilot.press(*"location", "enter")    # slow; the table is empty, so the focus stays
            await until(pilot, lambda: "location" in queries, "the slow search started")
            assert app.focused is box
            box.value = ""
            await pilot.press(*"Iraq", "enter")        # while the slow one runs
            await until(pilot, lambda: pane._pending is None and "2 results" in text_of(app, "#count"),
                        "the newer results show")
            assert app.focused is table and row_ids(app) == [5, 6]
            release.set()
            await settle(app, pilot)
            assert app.focused is table and row_ids(app) == [5, 6]
        finally:
            release.set()


async def test_typing_after_enter_before_its_results_keeps_the_focus_in_the_box(paths, monkeypatch):
    """Enter on a slow query, back to the box and type; the Enter's results arrive
    before any typing search: they must not take the focus either (#149)."""
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane = await open_search(app, pilot)
            box = app.query_one("#q", Input)
            table = app.query_one("#results", DataTable)
            box.focus()
            await pilot.press(*"location", "enter")    # slow; rows are shown, so Enter moves at once
            await until(pilot, lambda: "location" in queries and app.focused is table,
                        "the slow search started and Enter moved to the results")
            box.value = ""
            box.focus()
            await until(pilot, lambda: app.focused is box, "the box has the focus again")
            await pilot.press(*"Ir")
            await until(pilot, lambda: box.value == "Ir", "the letters reached the box")
            release.set()                              # the Enter's search finishes, still the newest
            await until(pilot, lambda: pane._pending is None and "1 result" in text_of(app, "#count"),
                        "the Enter's results show")
            await pilot.press("a")
            await until(pilot, lambda: box.value == "Ira" or app.focused is not box, "the next letter landed")
            assert app.focused is box and box.value == "Ira"
        finally:
            release.set()


async def test_ctrl_r_after_enter_keeps_the_move_to_the_results(paths, monkeypatch):
    """Enter on a slow query with rows shown, then ctrl+r before its results: the
    same search again keeps Enter's move, so 0 results put the focus back in the box."""
    queries, release = gated_location(monkeypatch, "zzz")
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane = await open_search(app, pilot)
            box = app.query_one("#q", Input)
            table = app.query_one("#results", DataTable)
            box.focus()
            await pilot.press(*"zzz", "enter")         # slow; rows are shown, so Enter moves at once
            await until(pilot, lambda: "zzz" in queries and app.focused is table,
                        "the slow search started and Enter moved to the results")
            await pilot.press("ctrl+r")                # the same search again, with the chat list
            await until(pilot, lambda: pane._pending is not None and pane._pending[1],
                        "ctrl+r started the same search again")
            release.set()
            await until(pilot, lambda: pane._pending is None and "0 results" in text_of(app, "#count"),
                        "the empty results show")
            assert app.focused is box
        finally:
            release.set()


async def test_a_filter_changed_after_enter_does_not_inherit_its_move(paths, monkeypatch):
    """With an empty table, Enter on a slow query (the focus stays in the box),
    then a changed verdict filter: that newer search, with other filters, must
    not move the focus to its results."""
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane = await open_search(app, pilot)
            box = app.query_one("#q", Input)
            box.focus()
            await pilot.press(*"zzz", "enter")
            await until(pilot, lambda: "zzz" in queries and pane._pending is None
                        and "0 results" in text_of(app, "#count"), "the empty results show")
            box.value = ""
            await pilot.press(*"location", "enter")    # slow; the table is empty, so the focus stays
            await until(pilot, lambda: "location" in queries, "the slow search started")
            app.query_one("#verdict", Select).value = "publish"   # a newer, fast search
            box.focus()
            await until(pilot, lambda: app.focused is box, "the box has the focus again")
            release.set()
            await until(pilot, lambda: pane._pending is None and "1 result" in text_of(app, "#count"),
                        "the filtered results show")
            await settle(app, pilot)
            assert app.focused is box
        finally:
            release.set()


async def test_results_landing_before_a_typed_letter_is_handled_keep_the_focus(paths, monkeypatch):
    """A letter is in the box but its Changed hasn't reached the pane when the
    Enter's results are applied: they must not take the focus (#149). With an
    empty table Enter leaves the focus in the box (going back to the box by click
    or shift+tab cancels the move by itself, #156)."""
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane = await open_search(app, pilot)
            box = app.query_one("#q", Input)
            rows = list(pane._rows.values())
            box.focus()
            await pilot.press(*"zzz", "enter")
            await until(pilot, lambda: "zzz" in queries and pane._pending is None
                        and "0 results" in text_of(app, "#count"), "the empty results show")
            box.value = ""
            await pilot.press(*"location", "enter")    # slow; the table is empty, so the focus stays
            await until(pilot, lambda: "location" in queries and pane._pending is not None
                        and pane._pending[2], "the slow search started, its move still on")
            assert app.focused is box
            box.insert_text_at_cursor("x")             # what a key press does; its Changed is only queued
            pane._apply(pane._generation, None, rows, "")   # the worker's results land first
            assert app.focused is box
            release.set()                              # (settle waits for the slow thread)
            await settle(app, pilot)
            assert app.focused is box
        finally:
            release.set()


def move_cancelled(pane) -> bool:
    """The box got the focus back and the pane has handled it: Enter's move is off."""
    return pane._pending is not None and not pane._pending[2]


async def enter_on_slow_location(app, pilot, queries):
    """Rows are shown, so Enter on the slow "location" moves to the results at once."""
    pane = await open_search(app, pilot)
    box = app.query_one("#q", Input)
    table = app.query_one("#results", DataTable)
    box.focus()
    await pilot.press(*"location", "enter")
    await until(pilot, lambda: "location" in queries and app.focused is table,
                "the slow search started and Enter moved to the results")
    return pane, box, table


async def shift_tab_to(app, pilot, widget) -> None:
    """shift+tab until `widget` has the focus (from the results: chat, verdict, box)."""
    for _ in range(6):
        was = app.focused
        await pilot.press("shift+tab")
        await until(pilot, lambda was=was: app.focused is not was, "shift+tab moved the focus")
        if app.focused is widget:
            return
    raise AssertionError(f"shift+tab never reached {widget}")


async def test_a_click_back_into_the_box_keeps_the_focus_there(paths, monkeypatch):
    """Enter on a slow query, then a click back into the box with no typing: when
    the results land, the focus stays in the box, and the next j goes into it (#156)."""
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane, box, _table = await enter_on_slow_location(app, pilot, queries)
            await pilot.click("#q")
            await until(pilot, lambda: app.focused is box and move_cancelled(pane),
                        "the click put the focus back in the box")
            release.set()
            await until(pilot, lambda: pane._pending is None and "1 result" in text_of(app, "#count"),
                        "the Enter's results show")
            assert app.focused is box
            await pilot.press("j")
            await until(pilot, lambda: "j" in box.value or app.focused is not box, "the j landed")
            assert app.focused is box and "j" in box.value
        finally:
            release.set()


async def test_shift_tab_back_into_the_box_keeps_the_focus_there(paths, monkeypatch):
    """The same with shift+tab from the results back to the box (#156)."""
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane, box, _table = await enter_on_slow_location(app, pilot, queries)
            await shift_tab_to(app, pilot, box)
            await until(pilot, lambda: app.focused is box and move_cancelled(pane),
                        "shift+tab put the focus back in the box")
            release.set()
            await until(pilot, lambda: pane._pending is None and "1 result" in text_of(app, "#count"),
                        "the Enter's results show")
            assert app.focused is box
        finally:
            release.set()


async def test_enter_again_after_going_back_to_the_box_moves_to_the_results(paths, monkeypatch):
    """Back in the box after Enter, a second Enter still moves to the results:
    only going back without Enter cancels the move."""
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane, box, table = await enter_on_slow_location(app, pilot, queries)
            await pilot.click("#q")
            await until(pilot, lambda: app.focused is box and move_cancelled(pane),
                        "the click put the focus back in the box")
            await pilot.press("enter")                 # the same query again
            await until(pilot, lambda: app.focused is table and pane._pending is not None
                        and pane._pending[2], "Enter moved to the results again")
            release.set()
            await until(pilot, lambda: pane._pending is None and "1 result" in text_of(app, "#count"),
                        "the results show")
            assert app.focused is table
        finally:
            release.set()


def judge_calls(monkeypatch) -> list[str]:
    calls: list[str] = []

    async def fake_check(binary, config, text, scrape=False, show_text=False):
        calls.append(text)
        return bot.Verdict("publish", ["fake"])

    monkeypatch.setattr(bot, "check", fake_check)
    return calls


async def test_a_queued_rejudge_is_dropped_when_you_go_back_and_type(paths, tmp_path, monkeypatch):
    """Enter on a slow query, j in the results (it waits for them), then back to
    the box and type: no re-judge runs, and the note says it was cancelled (#155)."""
    calls = judge_calls(monkeypatch)
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane, box, _table = await enter_on_slow_location(app, pilot, queries)
            await pilot.press("j")
            await until(pilot, lambda: pane._deferred_judge is False, "the j waits for the results")
            await pilot.click("#q")
            await until(pilot, lambda: app.focused is box, "the click put the focus back in the box")
            await pilot.press("x")
            await until(pilot, lambda: "x" in box.value, "the letter reached the box")
            release.set()
            await until(pilot, lambda: pane._pending is None and "1 result" in text_of(app, "#count"),
                        "the Enter's results show")
            assert "Re-judge cancelled" in text_of(app, "#judge-dropped")
            await settle(app, pilot)
            assert calls == []
            assert "Re-judge cancelled" in text_of(app, "#judge-dropped")
        finally:
            release.set()


async def test_a_queued_rejudge_is_dropped_when_a_filter_changes(paths, tmp_path, monkeypatch):
    """Enter, j, then a changed verdict filter while the focus stays in the
    results: the newer search doesn't re-judge, and the note says why (#155)."""
    calls = judge_calls(monkeypatch)
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane, _box, table = await enter_on_slow_location(app, pilot, queries)
            await pilot.press("j")
            await until(pilot, lambda: pane._deferred_judge is False, "the j waits for the results")
            app.query_one("#verdict", Select).value = "publish"   # a newer, fast search
            await until(pilot, lambda: pane._pending is None and "1 result" in text_of(app, "#count"),
                        "the filtered results show")
            assert text_of(app, "#judge-dropped") == cancel_note(JUDGE_CANCELLED_CHANGED, False)
            assert app.focused is table
            release.set()
            await settle(app, pilot)
            assert calls == []
            assert app.focused is table
        finally:
            release.set()


async def test_a_queued_rejudge_still_runs_for_the_same_search(paths, tmp_path, monkeypatch):
    """Enter, j, then ctrl+r (the same search again): the re-judge waits and runs
    on the first result once it lands, and the focus moves to the results."""
    calls = judge_calls(monkeypatch)
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane, _box, table = await enter_on_slow_location(app, pilot, queries)
            await pilot.press("j")
            await until(pilot, lambda: pane._deferred_judge is False, "the j waits for the results")
            await pilot.press("ctrl+r")
            await until(pilot, lambda: pane._pending is not None and pane._pending[1],
                        "ctrl+r started the same search again")
            release.set()
            await until(pilot, lambda: len(calls) == 1 and "now: publish" in text_of(app, "#judge-result"),
                        "the queued re-judge ran")
            assert calls == [pane._selected.text]
            assert app.focused is table
        finally:
            release.set()


@pytest.mark.parametrize("how", ["click", "shift+tab"])
@pytest.mark.parametrize("key", ["j", "J"])
async def test_a_queued_rejudge_is_dropped_when_you_go_back_to_the_box(paths, tmp_path, monkeypatch, how, key):
    """Enter, j or J (it waits), then back to the box by a click and, separately, by
    shift+tab, without typing: no re-judge runs, and the note says why and names
    the key that was dropped, so J's link-following isn't lost (#155)."""
    calls = judge_calls(monkeypatch)
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane, box, _table = await enter_on_slow_location(app, pilot, queries)
            await pilot.press(key)
            await until(pilot, lambda: pane._deferred_judge is (key == "J"), "the key waits for the results")
            if how == "click":
                await pilot.click("#q")
            else:
                await shift_tab_to(app, pilot, box)
            await until(pilot, lambda: app.focused is box and move_cancelled(pane),
                        "going back put the focus back in the box")
            release.set()
            await until(pilot, lambda: pane._pending is None and "1 result" in text_of(app, "#count"),
                        "the Enter's results show")
            await settle(app, pilot)
            assert calls == []
            assert text_of(app, "#judge-dropped") == cancel_note(JUDGE_CANCELLED_BOX, key == "J")
            assert text_of(app, "#judge-result").strip() == ""
            assert app.focused is box
        finally:
            release.set()


async def test_a_cancel_note_never_covers_a_later_rejudge(paths, tmp_path, monkeypatch):
    """Enter, j (it waits), back to the box (the j is dropped), back to the
    results and j again on post 10 (it judges at once): when the search lands
    with post 10 still selected, its verdict stays and the old cancel note
    doesn't cover it."""
    calls = judge_calls(monkeypatch)
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane, box, table = await enter_on_slow_location(app, pilot, queries)
            await pilot.press("j")
            await until(pilot, lambda: pane._deferred_judge is False, "the j waits for the results")
            await pilot.click("#q")
            await until(pilot, lambda: app.focused is box and move_cancelled(pane),
                        "the click put the focus back in the box")
            table.focus()
            await until(pilot, lambda: app.focused is table, "the results have the focus again")
            await pilot.press("down", "down")          # post 10, the one "location" finds
            await until(pilot, lambda: pane._selected.msg_id == 10, "post 10 is selected")
            await pilot.press("j")                     # the move is off: it judges the shown post now
            await until(pilot, lambda: len(calls) == 1 and "now: publish" in text_of(app, "#judge-result"),
                        "the re-judge ran")
            release.set()
            await until(pilot, lambda: pane._pending is None and "1 result" in text_of(app, "#count"),
                        "the Enter's results show")
            await settle(app, pilot)
            assert "now: publish" in text_of(app, "#judge-result")
            assert "cancelled" not in text_of(app, "#judge-result") + text_of(app, "#judge-dropped")
        finally:
            release.set()


async def test_the_window_getting_the_focus_back_keeps_enters_move(paths, monkeypatch):
    """Enter on an empty table leaves the focus in the box; leaving the terminal
    window and coming back gives the box the focus again. That isn't going back
    to the box, so the results still take the focus when they land."""
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane = await open_search(app, pilot)
            box = app.query_one("#q", Input)
            table = app.query_one("#results", DataTable)
            box.focus()
            await pilot.press(*"zzz", "enter")
            await until(pilot, lambda: "zzz" in queries and pane._pending is None
                        and "0 results" in text_of(app, "#count"), "the empty results show")
            box.value = ""
            await pilot.press(*"location", "enter")    # slow; the table is empty, so the focus stays
            await until(pilot, lambda: "location" in queries and pane._pending is not None
                        and pane._pending[2], "the slow search started, its move still on")
            app.app_focus = False                      # the window loses the focus
            await until(pilot, lambda: app.focused is None, "the focus left with the window")
            app.app_focus = True                       # and gets it back
            await until(pilot, lambda: app.focused is box, "the box has the focus again")
            await pilot.pause()                        # (let the Focus messages through)
            release.set()
            await until(pilot, lambda: pane._pending is None and "1 result" in text_of(app, "#count"),
                        "the Enter's results show")
            await until(pilot, lambda: app.focused is table, "the results took the focus")
        finally:
            release.set()


def two_gates(monkeypatch) -> tuple[list, threading.Event, threading.Event]:
    """The search for "location" waits for the first event with no verdict filter
    and for the second one with a filter; every (query, verdict) is recorded."""
    search = search_data.search
    queries: list = []
    plain, filtered = threading.Event(), threading.Event()

    def gated(store, query, verdict=None, *a, **k):
        queries.append((query, verdict))
        if query == "location":
            (plain if verdict is None else filtered).wait(10)
        return search(store, query, verdict, *a, **k)

    monkeypatch.setattr(search_data, "search", gated)
    return queries, plain, filtered


@pytest.mark.parametrize("move_to_post_10", [True, False])
async def test_a_newer_j_replaces_a_waiting_one_quietly(paths, tmp_path, monkeypatch, move_to_post_10):
    """Enter, j (it waits), a changed verdict filter (a slow newer search; the focus
    stays in the results), then j again: it judges at once and replaces the waiting
    one. When the filtered search lands, no cancel note shows, and with post 10
    (which it finds) selected, the verdict stays."""
    calls = judge_calls(monkeypatch)
    queries, plain, filtered = two_gates(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane = await open_search(app, pilot)
            box = app.query_one("#q", Input)
            table = app.query_one("#results", DataTable)
            box.focus()
            await pilot.press(*"location", "enter")
            await until(pilot, lambda: app.focused is table and ("location", None) in queries,
                        "the slow search started and Enter moved to the results")
            await pilot.press("j")
            await until(pilot, lambda: pane._deferred_judge is False, "the j waits for the results")
            app.query_one("#verdict", Select).value = "publish"
            await until(pilot, lambda: ("location", "publish") in queries, "the filtered search started")
            if move_to_post_10:
                await pilot.press("down", "down")
                await until(pilot, lambda: pane._selected.msg_id == 10, "post 10 is selected")
            await pilot.press("j")
            await until(pilot, lambda: len(calls) == 1 and "now: publish" in text_of(app, "#judge-result"),
                        "the second j judged at once")
            plain.set()
            filtered.set()
            await until(pilot, lambda: pane._pending is None and "1 result" in text_of(app, "#count"),
                        "the filtered results show")
            await settle(app, pilot)
            assert len(calls) == 1
            assert "cancelled" not in text_of(app, "#judge-dropped") + text_of(app, "#judge-result")
            if move_to_post_10:
                assert "now: publish" in text_of(app, "#judge-result")
            assert app.focused is table
        finally:
            plain.set()
            filtered.set()


async def dropped_by_a_click(app, pilot, queries, release, slow: str = "location"):
    """Enter, j (it waits), a click back into the box, and the results land."""
    pane = await open_search(app, pilot)
    box = app.query_one("#q", Input)
    table = app.query_one("#results", DataTable)
    box.focus()
    await pilot.press(*slow, "enter")
    await until(pilot, lambda: slow in queries and app.focused is table,
                "the slow search started and Enter moved to the results")
    await pilot.press("j")
    await until(pilot, lambda: pane._deferred_judge is False, "the j waits for the results")
    await pilot.click("#q")
    await until(pilot, lambda: app.focused is box and move_cancelled(pane), "the click put the focus back")
    release.set()
    await until(pilot, lambda: pane._pending is None and "result" in text_of(app, "#count"),
                "the Enter's results show")
    await settle(app, pilot)
    return pane


def drawn(app, selector: str) -> str:
    """The words drawn in `selector`'s region, its lines joined by spaces."""
    from audit import svg
    w, h = app.size
    lines = svg.text(app.export_screenshot(), w, h).splitlines()
    r = app.query_one(selector).region
    assert r.height > 0, f"{selector} isn't shown"
    return " ".join(" ".join(line[r.x:r.right].split()) for line in lines[r.y:r.bottom]).strip()


@pytest.mark.parametrize("size", [(80, 24), (120, 40)])
async def test_the_cancel_note_is_drawn_whole(paths, tmp_path, monkeypatch, size):
    """The note wraps in the detail panel instead of being cut off at its edge."""
    judge_calls(monkeypatch)
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=size) as pilot:
        try:
            await dropped_by_a_click(app, pilot, queries, release)
            await until(pilot, lambda: app.query_one("#detail").region.contains_region(
                app.query_one("#judge-dropped").region), "the note scrolled into sight")
            assert drawn(app, "#judge-dropped") == cancel_note(JUDGE_CANCELLED_BOX, False)
        finally:
            release.set()


@pytest.mark.parametrize("theme, no_color", [("textual-dark", False), ("textual-light", False),
                                             ("textual-dark", True), ("textual-light", True)])
async def test_the_cancel_note_is_readable(paths, tmp_path, monkeypatch, theme, no_color):
    """At least 4.5:1 in both themes and under NO_COLOR (Textual's monochrome filter),
    measured cell by cell from the screen's own SVG, as the audit does."""
    from audit.svg import contrast_exact, parse
    if no_color:
        monkeypatch.setenv("NO_COLOR", "1")
    else:
        monkeypatch.delenv("NO_COLOR", raising=False)
    judge_calls(monkeypatch)
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            app.theme = theme
            await pilot.pause()
            assert app.no_color == no_color
            await dropped_by_a_click(app, pilot, queries, release)
            r = app.query_one("#judge-dropped").region
            grid = parse(app.export_screenshot(), *app.size)
            cells = [c for row in grid.cells[r.y:r.bottom] for c in row[r.x:r.right] if c.ch.strip()]
            assert cells and all(c.fg and c.bg for c in cells)
            worst = min(contrast_exact(c.fg, c.bg) for c in cells)
            assert worst >= 4.5, f"{theme}, NO_COLOR={no_color}: {worst:.2f}:1"
        finally:
            release.set()


def detail_lines(app) -> list[str]:
    """The detail panel's lines as drawn."""
    from audit import svg
    w, h = app.size
    lines = svg.text(app.export_screenshot(), w, h).splitlines()
    r = app.query_one("#detail").region
    return [line[r.x:r.right] for line in lines[r.y:r.bottom]]


async def test_the_cancel_note_and_the_verdict_are_both_in_sight_at_80x24(paths, tmp_path, monkeypatch):
    """One result lands after a dropped j: the panel isn't scrolled, and both the
    note and the post's verdict line are drawn."""
    judge_calls(monkeypatch)
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(80, 24)) as pilot:
        try:
            await dropped_by_a_click(app, pilot, queries, release)
            assert "1 result" in text_of(app, "#count")
            detail = app.query_one("#detail")
            assert detail.scroll_y == 0
            shown = detail_lines(app)
            assert any("Re-judge cancelled" in line for line in shown), shown
            assert any("verdict: publish" in line for line in shown), shown
        finally:
            release.set()


async def test_another_post_is_shown_from_its_top_at_80x24(paths, tmp_path, monkeypatch):
    """After a dropped j, with the panel scrolled down, the next row's post is shown
    from its top: its chat, time and verdict are in sight."""
    judge_calls(monkeypatch)
    queries, release = gated_location(monkeypatch, "Basra")
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(80, 24)) as pilot:
        try:
            pane = await dropped_by_a_click(app, pilot, queries, release, "Basra")
            assert "2 results" in text_of(app, "#count")
            detail = app.query_one("#detail")
            detail.scroll_end(animate=False)
            await until(pilot, lambda: detail.scroll_y > 0, "the panel scrolled down")
            first = pane._selected.msg_id
            app.query_one("#results", DataTable).focus()
            await pilot.press("down")
            await until(pilot, lambda: pane._selected.msg_id != first, "the next post is shown")
            await until(pilot, lambda: detail.scroll_y == 0, "the panel is back at its top")
            shown = detail_lines(app)
            assert any("verdict:" in line for line in shown), shown
        finally:
            release.set()


def test_the_cancel_note_says_where_to_press_which_key():
    """In the box j types a letter, so the note says to press it in the results;
    a dropped J says J, so following the links isn't lost."""
    assert cancel_note(JUDGE_CANCELLED_BOX, False) == (
        "Re-judge cancelled: you went back to the search box. "
        "Select a post in the results and press j to re-judge it.")
    assert cancel_note(JUDGE_CANCELLED_CHANGED, True) == (
        "Re-judge cancelled: you changed the search. "
        "Select a post in the results and press J to re-judge it following its links.")


def test_the_cancel_note_names_the_palette_command_with_the_letter_keys_off():
    """With the letter keys off (#140) j and J do nothing, so the next step is the
    palette's command, by the name the palette shows."""
    assert cancel_note(JUDGE_CANCELLED_BOX, False, letters=False) == (
        "Re-judge cancelled: you went back to the search box. "
        "Select a post in the results and use ctrl+p, Search: Re-judge, to re-judge it.")
    assert cancel_note(JUDGE_CANCELLED_CHANGED, True, letters=False) == (
        "Re-judge cancelled: you changed the search. Select a post in the results "
        "and use ctrl+p, Search: Re-judge + links, to re-judge it following its links.")


@pytest.mark.parametrize("follow_links", [False, True])
async def test_a_rejudge_queued_from_the_palette_is_dropped_with_the_palettes_words(
        paths, tmp_path, monkeypatch, follow_links):
    """Letter keys off from the start: the re-judge is queued from the palette, and
    the note that drops it names that palette command, which exists under that name."""
    from telenotify_tui import prefs
    calls = judge_calls(monkeypatch)
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    paths = fake_binary(paths, tmp_path)
    prefs.save(paths.config, prefs.Prefs(letter_keys=False))
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            assert not app.letter_keys
            pane, box, _table = await enter_on_slow_location(app, pilot, queries)
            title = "Search: Re-judge + links" if follow_links else "Search: Re-judge"
            command = next(c for c in app.get_system_commands(app.screen) if c.title == title)
            await command.callback()
            await until(pilot, lambda: pane._deferred_judge is follow_links, "the re-judge waits for the results")
            await pilot.click("#q")
            await until(pilot, lambda: app.focused is box and move_cancelled(pane), "the click put the focus back")
            release.set()
            await until(pilot, lambda: pane._pending is None and "1 result" in text_of(app, "#count"),
                        "the Enter's results show")
            await settle(app, pilot)
            assert calls == []
            shown = text_of(app, "#judge-dropped")
            assert shown == cancel_note(JUDGE_CANCELLED_BOX, follow_links, letters=False)
            assert f"use ctrl+p, {title}, to" in shown and "press" not in shown
        finally:
            release.set()


async def test_a_shown_cancel_note_follows_the_letter_keys_switch(paths, tmp_path, monkeypatch):
    """The switch flipped while the note shows, with no post selected (an empty table)
    and with one: the note stays and names the keys as they are now, as #137's
    other notes do, also when it is said again over the results that land."""
    calls = judge_calls(monkeypatch)
    queries, release = gated_location(monkeypatch)
    no_typing_search(monkeypatch)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        try:
            pane = await open_search(app, pilot)
            box = app.query_one("#q", Input)
            box.focus()
            await pilot.press(*"zzz", "enter")
            await until(pilot, lambda: "zzz" in queries and pane._pending is None
                        and "0 results" in text_of(app, "#count"), "the empty results show")
            box.value = ""
            await pilot.press(*"location", "enter")    # slow; the table is empty, so the focus stays
            await until(pilot, lambda: "location" in queries and pane._pending is not None
                        and pane._pending[2], "the slow search started, its move still on")
            pane.action_rejudge(False)                 # what ctrl+p, Search: Re-judge does here
            assert pane._deferred_judge is False
            await pilot.press("x")                     # typing drops it
            await until(pilot, lambda: pane._deferred_judge is None, "the typing dropped the re-judge")
            assert pane._selected is None
            on = cancel_note(JUDGE_CANCELLED_CHANGED, False)
            off = cancel_note(JUDGE_CANCELLED_CHANGED, False, letters=False)
            assert text_of(app, "#judge-dropped") == on
            app.set_letter_keys(False)
            await pilot.pause()
            assert app.query_one("#judge-dropped").display
            assert text_of(app, "#judge-dropped") == off
            release.set()
            await until(pilot, lambda: pane._pending is None and "1 result" in text_of(app, "#count"),
                        "the Enter's results show")
            await settle(app, pilot)
            assert pane._selected is not None and text_of(app, "#judge-dropped") == off
            app.set_letter_keys(True)
            await pilot.pause()
            assert text_of(app, "#judge-dropped") == on
            assert calls == []
        finally:
            release.set()


async def test_searching_note_is_readable(paths, monkeypatch):
    """The loading note keeps #count's own muted colour: dim on top of it fails contrast (A1)."""
    slow_queries(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await pilot.press("3")
        await pilot.pause(0.1)
        note = app.query_one("#count", Static).render()
        assert "searching" in str(note)
        styles = [span.style for span in note.spans]   # the Content the Static draws
        assert not any("dim" in str(st) for st in styles), styles
        await settle(app, pilot)


async def test_typing_while_the_first_read_runs_still_loads_the_chat_list(paths, monkeypatch):
    """Typing right after opening Search replaces the first read; the chat list it was loading must still come."""
    slow_queries(monkeypatch, 1.0)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await pilot.press("3")
        await pilot.pause(0.1)
        app.query_one("#q", Input).focus()
        await pilot.press(*"Iraq", "enter")
        await pilot.pause(2.5)
        await settle(app, pilot)
        values = [v for _, v in app.query_one("#chat", Select)._options]
        assert -1 in values and -2 in values, values
        assert "2 results" in text_of(app, "#count")


async def typed_ahead(app, pilot, *keys: str) -> None:
    """Open Search, let the first read finish, then type a search, Enter and `keys` without waiting."""
    await open_search(app, pilot)
    await pilot.pause(SLOW_QUERY * 2 + 0.2)
    await settle(app, pilot)
    app.query_one("#q", Input).focus()
    await pilot.press(*"Iraq", "enter", *keys)
    await pilot.pause(SLOW_QUERY + 0.4)
    await settle(app, pilot)


async def test_keys_typed_after_enter_act_on_the_new_results(paths, monkeypatch):
    """Enter then Down before a slow search is back: the cursor ends on the second new result (U3)."""
    slow_queries(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await typed_ahead(app, pilot, "down")
        table = app.query_one("#results", DataTable)
        assert table.row_count == 2 and app.focused is table
        assert table.cursor_row == 1
        assert app.query_one(SearchPane)._selected.msg_id == 6   # Iraq Jobs: msg 5 (newer), then 6


async def test_rejudge_typed_after_enter_judges_the_new_result(paths, tmp_path, monkeypatch):
    """Enter then j before a slow search is back: j re-judges the selected post among the new results,
    and isn't typed into the box."""
    calls = []

    async def fake_check(binary, config, text, scrape=False, show_text=False):
        calls.append(text)
        return bot.Verdict("reject", ["no matching role"])

    monkeypatch.setattr(bot, "check", fake_check)
    slow_queries(monkeypatch)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await typed_ahead(app, pilot, "j")
        assert app.query_one("#q", Input).value == "Iraq"
        assert calls == [BAD]
        assert "then: reject" in text_of(app, "#judge-result")


async def test_enter_with_no_results_leaves_focus_in_the_box(paths, monkeypatch):
    slow_queries(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await open_search(app, pilot)
        app.query_one("#q", Input).focus()
        await pilot.press(*"zzz-nothing", "enter")
        await pilot.pause(SLOW_QUERY + 0.4)
        await settle(app, pilot)
        assert "0 results" in text_of(app, "#count")
        assert app.focused is app.query_one("#q", Input)


def row_ids(app) -> list[int]:
    t = app.query_one("#results", DataTable)
    pane = app.query_one(SearchPane)
    return [pane._rows[str(t.coordinate_to_cell_key((i, 0)).row_key.value)].msg_id for i in range(t.row_count)]


def shown_matches_cursor(app) -> bool:
    t = app.query_one("#results", DataTable)
    sel = app.query_one(SearchPane)._selected
    key = t.coordinate_to_cell_key((t.cursor_row, 0)).row_key.value
    return sel is not None and row_key(sel) == key


async def test_a_post_clicked_after_enter_stays_selected(paths, monkeypatch):
    """Rows 5, 11, 10, 6; "Basra", Enter, click post 11 while it runs; new rows 11, 10: 11 stays selected (P4)."""
    slow_queries(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await open_search(app, pilot)
        assert row_ids(app) == [5, 11, 10, 6]
        app.query_one("#q", Input).focus()
        await pilot.press(*"Basra", "enter")
        await pilot.click("#results", offset=(5, 2))   # the second row (row 0 on screen is the header)
        await pilot.pause(0.05)
        assert app.query_one(SearchPane)._selected.msg_id == 11
        await pilot.pause(SLOW_QUERY + 0.4)
        await settle(app, pilot)
        assert row_ids(app) == [11, 10]
        assert app.query_one(SearchPane)._selected.msg_id == 11 and shown_matches_cursor(app)


async def test_enter_keeps_the_selected_post_and_its_rejudge(paths, tmp_path, monkeypatch):
    """Select post 10, re-judge it, back to the box, Enter on the same query: 10 and its result stay (U7)."""
    async def fake_check(binary, config, text, scrape=False, show_text=False):
        return bot.Verdict("publish", ["fake"])

    monkeypatch.setattr(bot, "check", fake_check)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await open_search(app, pilot)
        app.query_one("#results", DataTable).focus()
        await pilot.press("down", "down", "j")
        await settle(app, pilot)
        pane = app.query_one(SearchPane)
        assert pane._selected.msg_id == 10 and "now: publish" in text_of(app, "#judge-result")
        app.query_one("#q", Input).focus()
        await pilot.press("enter")
        await pilot.pause(0.05)
        assert pane._selected.msg_id == 10   # no jump to the old first row while it runs
        await settle(app, pilot)
        assert pane._selected.msg_id == 10 and shown_matches_cursor(app)
        assert "now: publish" in text_of(app, "#judge-result")


async def test_keys_after_enter_with_an_empty_table_stay_in_the_box(paths, monkeypatch):
    """No results shown, then a new search, Enter and more letters: they go into the box, not the table (U3)."""
    slow_queries(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await open_search(app, pilot)
        box = app.query_one("#q", Input)
        box.focus()
        await pilot.press(*"zzz", "enter")
        await settle(app, pilot)
        await pilot.pause(SLOW_QUERY + 0.2)
        await settle(app, pilot)
        await pilot.press(*"zz", "enter", *"yp")
        await pilot.pause(SLOW_QUERY + 0.4)
        await settle(app, pilot)
        assert not app.query_one(SearchPane).has_class("pasting")
        assert box.value.endswith("yp") and app.focused is box   # (focusing the box selects its text)


async def test_enter_with_an_empty_table_moves_to_results_when_they_arrive(paths, monkeypatch):
    slow_queries(monkeypatch)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await open_search(app, pilot)
        box = app.query_one("#q", Input)
        box.focus()
        await pilot.press(*"zzz", "enter")
        await pilot.pause(SLOW_QUERY + 0.2)
        await settle(app, pilot)
        box.value = ""
        await pilot.press(*"Iraq", "enter")
        await pilot.pause(0.05)
        assert app.focused is box
        await pilot.pause(SLOW_QUERY + 0.4)
        await settle(app, pilot)
        assert app.focused is app.query_one("#results", DataTable) and row_ids(app) == [5, 6]


async def test_a_deferred_rejudge_never_judges_the_paste_box(paths, tmp_path, monkeypatch):
    """"Iraq", Enter, j, then p and typing before the results: nothing is judged (I3)."""
    calls = []

    async def fake_check(binary, config, text, scrape=False, show_text=False):
        calls.append(text)
        return bot.Verdict("publish", ["fake"])

    monkeypatch.setattr(bot, "check", fake_check)
    slow_queries(monkeypatch)
    app = TeleNotifyApp(fake_binary(paths, tmp_path), refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await open_search(app, pilot)
        await pilot.pause(SLOW_QUERY * 2 + 0.2)
        await settle(app, pilot)
        app.query_one("#q", Input).focus()
        await pilot.press(*"Iraq", "enter", "j", "p")
        await pilot.press(*"half typed")
        await pilot.pause(SLOW_QUERY + 0.4)
        await settle(app, pilot)
        assert calls == []
        assert text_of(app, "#paste-result").strip() == ""


async def test_chat_list_arriving_while_the_dropdown_is_open_waits_until_it_closes(paths, monkeypatch):
    """Open the chat filter during the first read: it says the chats are loading, and the list
    isn't swapped under the pointer; it is there once the drop-down closes (P4, ST1)."""
    slow_queries(monkeypatch, 1.0)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await pilot.press("3")
        await pilot.pause(0.2)
        sel = app.query_one("#chat", Select)
        sel.focus()
        await pilot.press("enter")
        await pilot.pause(0.1)
        assert sel.expanded
        labels = [str(p) for p, _ in sel._options]
        assert labels == ["loading chats…"], labels
        await pilot.pause(2.2)
        await settle(app, pilot)
        assert sel.expanded and [v for _, v in sel._options] == ["all"]
        await pilot.press("escape")
        await settle(app, pilot)
        values = [v for _, v in sel._options]
        assert -1 in values and -2 in values and str(sel._options[0][0]) == "all chats"


async def test_quitting_mid_search_on_a_locked_file_ends_at_once(paths):
    """The bot holds an exclusive lock; quitting must not wait out SQLite's busy timeout (I6)."""
    holder = sqlite3.connect(paths.state, timeout=0, isolation_level=None)
    holder.execute("BEGIN EXCLUSIVE")
    try:
        app = TeleNotifyApp(paths, refresh_seconds=0)
        async with app.run_test(size=(120, 40)) as pilot:
            await pilot.press("3")
            await pilot.pause(0.5)
            assert "searching" in text_of(app, "#count")
            await pilot.press("ctrl+q")
        await asyncio.sleep(1.0)
        # the exit waits for every thread: none may still be inside the search's read
        stuck = [t for t, frame in sys._current_frames().items()
                 if t != threading.get_ident() and any(f.f_code.co_filename.endswith("screens/search.py")
                                                    for f, _ in traceback.walk_stack(frame))]
        assert stuck == [], "a search thread still waits for the lock"
    finally:
        holder.close()


async def test_a_locked_state_file_is_worded_as_on_the_dashboard(paths, monkeypatch):
    """#105: Search said "couldn't read the state: database is locked", cut at 80 x 24 and squeezing
    the search box. Now the count says it short, and the details say it in the Dashboard's words."""
    from telenotify_tui.screens import search as search_mod
    from telenotify_tui.store import BUSY

    monkeypatch.setattr(search_mod, "LOCK_WAIT_SECONDS", 0.3)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(80, 24)) as pilot:
        pane = await open_search(app, pilot)
        box_width = app.query_one("#q").size.width
        holder = sqlite3.connect(paths.state, isolation_level=None)
        holder.execute("BEGIN EXCLUSIVE")
        try:
            pane.reload()
            await settle(app, pilot)
        finally:
            holder.close()
        count, head = text_of(app, "#count"), text_of(app, "#search-detail-head")
        assert count == "file busy"
        assert BUSY in head and "ctrl+r" in head
        assert "database is locked" not in count + head
        assert app.query_one("#q").size.width == box_width      # the search box isn't squeezed
        assert app.query_one("#count").content_region.width >= len(count)   # nor the count cut


async def test_an_unreadable_state_file_is_said_in_words(paths):
    """#105: a broken file in plain words with a next step, not the exception."""
    paths.state.write_bytes(b"this is not a database" * 100)
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(80, 24)) as pilot:
        await open_search(app, pilot)
        count, head = text_of(app, "#count"), text_of(app, "#search-detail-head")
        assert count == "can't read"
        assert "Can't read the state file." in head and "journalctl --user -u tele-notify-dryrun" in head
        assert "DatabaseError" not in count + head and "not a database" not in count + head
        assert "chats not read" in search_bar(app)              # review runs 2 and 3: as drawn
        assert "loading chats" not in search_bar(app)


async def test_the_chat_picker_shows_all_chats_once_read(paths):
    """Review run 3: the picker kept showing "loading chats…" after the chats were read,
    because the value stayed "all" and an equal value doesn't redraw the label."""
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(80, 24)) as pilot:
        await open_search(app, pilot)
        assert "4 results" in search_bar(app)
        assert "all chats" in search_bar(app) and "loading chats" not in search_bar(app)


async def test_y_copies_the_selected_post_in_reading_order(paths):
    """#78: y copies the selected post's text as stored (reading order, not as drawn), with a toast."""
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        pane = await open_search(app, pilot)
        app.query_one("#results", DataTable).focus()
        await pilot.press("down")
        await pilot.pause()
        selected = pane._selected
        assert selected is not None and selected.text == UNCLEAR   # two lines, drawn right to left
        await pilot.press("y")
        await pilot.pause()
        await app.workers.wait_for_complete()
        assert app.clipboard == selected.text
        assert any("OSC 52" in n.message for n in app._notifications)   # no desktop here: not "Copied"
        await pilot.press("p")                    # the paste box: y is a letter typed there
        await pilot.pause()
        app.copy_to_clipboard("")
        await pilot.press("y")
        await pilot.pause()
        assert app.clipboard == ""
        assert app.query_one("#paste-text", TextArea).text == "y"
