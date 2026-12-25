/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop Project
 */

private void clear (GLib.Settings settings) {
    foreach (var key in settings.settings_schema.list_keys ()) {
        settings.reset (key);
    }
}

private void test_copies_what_was_set () {
    var from = new GLib.Settings ("io.elementary.mail");
    var to = new GLib.Settings ("com.oculusdesktop.mail");
    clear (from);
    clear (to);

    from.set_int ("paned-start-position", 250);
    from.set ("window-size", "(ii)", 1122, 848);
    from.set_strv ("remote-images-whitelist", { "a@example.com" });
    Mail.SettingsMigration.migrate_app (from, to);

    assert (to.get_int ("paned-start-position") == 250);
    assert (to.get_strv ("remote-images-whitelist")[0] == "a@example.com");
    int width, height;
    to.get ("window-size", "(ii)", out width, out height);
    assert (width == 1024 && height == 750);
    // What was never set stays at its default rather than being written
    assert (to.get_user_value ("paned-end-position") == null);

    // Only once: a later reset is not undone
    to.reset ("paned-start-position");
    Mail.SettingsMigration.migrate_app (from, to);
    assert (to.get_int ("paned-start-position") == 190);
}

private void test_account_keeps_its_own_value () {
    var from = new GLib.Settings.with_path ("io.elementary.mail.accounts", "/io/elementary/mail/accounts/one/");
    var to = new GLib.Settings.with_path ("com.oculusdesktop.mail.accounts", "/com/oculusdesktop/mail/accounts/one/");
    clear (from);
    clear (to);

    from.set_boolean ("expanded", false);
    from.set_strv ("expanded-folders", { "INBOX" });
    to.set_strv ("expanded-folders", { "Sent" });
    Mail.SettingsMigration.copy (from, to);

    assert (!to.get_boolean ("expanded"));
    assert (to.get_strv ("expanded-folders")[0] == "Sent");
}

public int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/settings-migration/app", test_copies_what_was_set);
    Test.add_func ("/settings-migration/account", test_account_keeps_its_own_value);
    return Test.run ();
}
