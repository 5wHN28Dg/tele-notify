"""The first click after a drop-down closes works (issue #59).

Textual's test pilot hands its Click straight to the widget, past the app's own
press-and-release bookkeeping where the open list swallowed the press, so these
clicks are made as the terminal makes them: a press, the screen handles it, then
the release (a person's click is two reads, not one).
"""

from __future__ import annotations

import pytest
from conftest import wait_workers
from textual import events
from textual.widgets import Select, TabbedContent

from telenotify_tui.app import TeleNotifyApp
from telenotify_tui.dropdown import Dropdown


async def settle(app, pilot) -> None:
    for _ in range(3):
        await pilot.pause()
        await wait_workers(app)
    await pilot.pause()


def _centre(widget) -> tuple[int, int]:
    r = widget.region
    return r.x + r.width // 2, r.y + r.height // 2


async def terminal_click(app, pilot, widget) -> None:
    x, y = _centre(widget)
    for cls in (events.MouseDown, events.MouseUp):
        app.post_message(cls(None, x, y, 0, 0, 1, False, False, False, screen_x=x, screen_y=y))
        await pilot.pause()
    await pilot.pause()


async def test_every_drop_down_on_the_screen_is_a_dropdown(paths):
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await settle(app, pilot)
        await pilot.press("3")
        await settle(app, pilot)
        found = list(app.query(Select))
        assert {s.id for s in found} >= {"period", "verdict", "chat"}
        assert all(isinstance(s, Dropdown) for s in found)


async def test_a_click_on_the_other_drop_down_opens_it(paths):
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await pilot.press("3")
        await settle(app, pilot)
        verdict, chat = app.query_one("#verdict", Select), app.query_one("#chat", Select)
        await terminal_click(app, pilot, verdict)
        assert verdict.expanded
        await terminal_click(app, pilot, chat)
        assert not verdict.expanded
        assert chat.expanded          # was: only the verdict list closed


async def test_a_click_on_a_tab_while_the_period_list_is_open_switches_tab(paths):
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await settle(app, pilot)
        await pilot.press("p")
        await pilot.pause()
        period = app.query_one("#period", Select)
        assert period.expanded
        tabs = app.query_one(TabbedContent)
        await terminal_click(app, pilot, tabs.get_tab("search"))
        assert not period.expanded
        assert tabs.active == "search"   # was: still on the dashboard


@pytest.mark.parametrize("selector", ["#verdict", "#chat"])
async def test_a_click_on_the_open_drop_down_still_closes_it(paths, selector):
    app = TeleNotifyApp(paths, refresh_seconds=0)
    async with app.run_test(size=(120, 40)) as pilot:
        await pilot.press("3")
        await settle(app, pilot)
        sel = app.query_one(selector, Select)
        await terminal_click(app, pilot, sel)
        assert sel.expanded
        await terminal_click(app, pilot, sel)
        await pilot.pause()
        assert not sel.expanded          # not opened again by the same click
