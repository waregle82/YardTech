#!/usr/bin/env python3
"""
Ubiquiti NanoBeam SSID & WPA2-AES Password Generator (Native GTK3)
Format: AP-[5 mixed-case letters]-[3 digits]
Password: 20 characters (ambiguous characters excluded)
"""

import secrets
import string
import gi

gi.require_version("Gtk", "3.0")
from gi.repository import Gtk, Gdk, Pango


# Exclude ambiguous characters: 0, O, 1, l, I
SAFE_UPPER = "".join(c for c in string.ascii_uppercase if c not in "OI")
SAFE_LOWER = "".join(c for c in string.ascii_lowercase if c not in "l")
SAFE_DIGITS = "".join(c for c in string.digits if c not in "01")
SAFE_SYMBOLS = "!@#$%^&*-_=+"

SSID_LETTERS = string.ascii_letters
SSID_DIGITS = string.digits
PASSWORD_CHARS = SAFE_UPPER + SAFE_LOWER + SAFE_DIGITS + SAFE_SYMBOLS


def generate_ssid() -> str:
    letters = "".join(secrets.choice(SSID_LETTERS) for _ in range(5))
    digits = "".join(secrets.choice(SSID_DIGITS) for _ in range(3))
    return f"AP-{letters}-{digits}"


def generate_password(length: int = 20) -> str:
    while True:
        pwd = "".join(secrets.choice(PASSWORD_CHARS) for _ in range(length))
        if (
            any(c in SAFE_UPPER for c in pwd)
            and any(c in SAFE_LOWER for c in pwd)
            and any(c in SAFE_DIGITS for c in pwd)
            and any(c in SAFE_SYMBOLS for c in pwd)
        ):
            return pwd


class NanoBeamGeneratorWindow(Gtk.Window):
    def __init__(self):
        super().__init__(title="NanoBeam SSID & WPA2 Generator")
        self.set_default_size(560, 560)
        self.set_border_width(12)
        self.set_position(Gtk.WindowPosition.CENTER)

        self.clipboard = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)

        main_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        self.add(main_box)

        # Top control bar
        controls_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        main_box.pack_start(controls_box, False, False, 0)

        count_label = Gtk.Label(label="Count:")
        controls_box.pack_start(count_label, False, False, 0)

        adjustment = Gtk.Adjustment(value=5, lower=1, upper=100, step_increment=1, page_increment=5)
        self.count_spin = Gtk.SpinButton(adjustment=adjustment, climb_rate=1, digits=0)
        self.count_spin.set_value(5)
        self.count_spin.set_width_chars(4)
        controls_box.pack_start(self.count_spin, False, False, 0)

        gen_btn = Gtk.Button(label="Generate")
        gen_btn.get_style_context().add_class("suggested-action")
        gen_btn.connect("clicked", self.on_generate_clicked)
        controls_box.pack_start(gen_btn, False, False, 0)

        copy_all_btn = Gtk.Button(label="Copy All")
        copy_all_btn.connect("clicked", self.on_copy_all_clicked)
        controls_box.pack_end(copy_all_btn, False, False, 0)

        # ListStore: index (int), ssid (str), password (str)
        self.store = Gtk.ListStore(int, str, str)

        self.treeview = Gtk.TreeView(model=self.store)
        self.treeview.set_grid_lines(Gtk.TreeViewGridLines.HORIZONTAL)
        self.treeview.connect("row-activated", self.on_row_activated)

        mono_font = Pango.FontDescription("Monospace 10")

        # Column 0: #
        renderer_idx = Gtk.CellRendererText()
        col_idx = Gtk.TreeViewColumn("#", renderer_idx, text=0)
        col_idx.set_min_width(40)
        self.treeview.append_column(col_idx)

        # Column 1: SSID
        renderer_ssid = Gtk.CellRendererText()
        renderer_ssid.set_property("font-desc", mono_font)
        self.col_ssid = Gtk.TreeViewColumn("SSID", renderer_ssid, text=1)
        self.col_ssid.set_resizable(True)
        self.col_ssid.set_expand(True)
        self.treeview.append_column(self.col_ssid)

        # Column 2: WPA2-AES Password
        renderer_pwd = Gtk.CellRendererText()
        renderer_pwd.set_property("font-desc", mono_font)
        self.col_pwd = Gtk.TreeViewColumn("WPA2-AES Password", renderer_pwd, text=2)
        self.col_pwd.set_resizable(True)
        self.col_pwd.set_expand(True)
        self.treeview.append_column(self.col_pwd)

        scrolled = Gtk.ScrolledWindow()
        scrolled.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        scrolled.set_shadow_type(Gtk.ShadowType.IN)
        scrolled.add(self.treeview)
        main_box.pack_start(scrolled, True, True, 0)

        # Bottom action buttons
        action_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        main_box.pack_start(action_box, False, False, 0)

        copy_ssid_btn = Gtk.Button(label="Copy Selected SSID")
        copy_ssid_btn.connect("clicked", self.on_copy_ssid_clicked)
        action_box.pack_start(copy_ssid_btn, True, True, 0)

        copy_pwd_btn = Gtk.Button(label="Copy Selected Password")
        copy_pwd_btn.connect("clicked", self.on_copy_pwd_clicked)
        action_box.pack_start(copy_pwd_btn, True, True, 0)

        # Status bar / hint
        self.status_label = Gtk.Label(xalign=0)
        self.status_label.set_markup(
            "<small>Tip: Double-click any SSID or Password cell to copy it directly.</small>"
        )
        main_box.pack_start(self.status_label, False, False, 0)

        self.populate_rows()

    def set_status(self, message: str):
        self.status_label.set_markup(f"<small>{GLib_escape(message)}</small>")

    def populate_rows(self):
        self.store.clear()
        count = self.count_spin.get_value_as_int()
        for i in range(1, count + 1):
            self.store.append([i, generate_ssid(), generate_password(20)])
        if len(self.store) > 0:
            self.treeview.set_cursor(Gtk.TreePath.new_first())
        self.set_status(f"Generated {count} NanoBeam credential pair(s).")

    def copy_to_clipboard(self, text: str, label: str):
        self.clipboard.set_text(text, -1)
        self.clipboard.store()
        self.set_status(f"Copied {label}: {text}")

    def get_selected_row(self):
        selection = self.treeview.get_selection()
        model, treeiter = selection.get_selected()
        if treeiter is not None:
            return model[treeiter]
        return None

    def on_generate_clicked(self, _widget):
        self.populate_rows()

    def on_row_activated(self, _treeview, path, column):
        row = self.store[path]
        if column == self.col_pwd:
            self.copy_to_clipboard(row[2], f"Password #{row[0]}")
        else:
            self.copy_to_clipboard(row[1], f"SSID #{row[0]}")

    def on_copy_ssid_clicked(self, _widget):
        row = self.get_selected_row()
        if row:
            self.copy_to_clipboard(row[1], f"SSID #{row[0]}")

    def on_copy_pwd_clicked(self, _widget):
        row = self.get_selected_row()
        if row:
            self.copy_to_clipboard(row[2], f"Password #{row[0]}")

    def on_copy_all_clicked(self, _widget):
        lines = [f"{row[1]}\t{row[2]}" for row in self.store]
        if lines:
            self.clipboard.set_text("\n".join(lines), -1)
            self.clipboard.store()
            self.set_status(f"Copied all {len(lines)} SSID/Password pairs to clipboard.")


def GLib_escape(text: str) -> str:
    from gi.repository import GLib
    return GLib.markup_escape_text(text)


def main():
    win = NanoBeamGeneratorWindow()
    win.connect("destroy", Gtk.main_quit)
    win.show_all()
    Gtk.main()


if __name__ == "__main__":
    main()
