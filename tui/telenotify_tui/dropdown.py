"""Dropdown: Textual's Select, except that a click elsewhere while it is open still works.

Textual's drop-down swallows the press that takes the focus away from its open list
(`SelectOverlay` calls `suppress_click()` when it loses focus). That is there so a click
on the drop-down itself closes it rather than opening it again (Textual issue 4489), but
it also eats a click on anything else: with the list open, a click on a tab, a button
or the other drop-down only closed the list and had to be made again (issue #59).

Here the press is only swallowed when it is on this drop-down itself.
"""

from __future__ import annotations

from textual.app import ComposeResult
from textual.errors import NoWidget
from textual.widgets import Select
from textual.widgets._select import SelectCurrent, SelectOverlay


class _Overlay(SelectOverlay):
    def suppress_click(self) -> None:
        # called when the list loses focus: by then the press that took the focus is where
        # the mouse is (the app records it before the press is handled)
        try:
            pressed, _ = self.app.get_widget_at(*self.app.mouse_position)
        except NoWidget:
            pressed = None
        owner = self.parent
        if pressed is not None and owner is not None and owner in pressed.ancestors_with_self:
            super().suppress_click()


class Dropdown(Select):
    """A Select whose open list doesn't swallow a click on anything else."""

    def compose(self) -> ComposeResult:
        # as Select.compose, with the overlay that only swallows a click on this drop-down
        yield SelectCurrent(self.prompt)
        yield _Overlay(type_to_search=self._type_to_search).data_bind(compact=Select.compact)
