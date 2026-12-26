/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop Project
 */

private void clear (GLib.Settings settings) {
    foreach (var key in settings.settings_schema.list_keys ()) {
        settings.reset (key);
    }
}

// The old and the new settings, both emptied before each case
private class Fixture {
    public GLib.Settings from;
    public GLib.Settings to;

    public Fixture (GLib.Settings from, GLib.Settings to) {
        this.from = from;
        this.to = to;
        clear (from);
        clear (to);
    }
}

private void test_copies_what_was_set () {
    var fixture = new Fixture (new GLib.Settings ("io.elementary.mail"), new GLib.Settings ("com.oculusdesktop.mail"));
    var from = fixture.from;
    var to = fixture.to;

    from.set_int ("paned-start-position", 250);
    from.set ("window-size", "(ii)", 1122, 848);
    from.set_strv ("remote-images-whitelist", { "a@example.com" });
    Mail.SettingsMigration.migrate_app (from, to);

    assert_cmpint (to.get_int ("paned-start-position"), CompareOperator.EQ, 250);
    assert_cmpstr (to.get_strv ("remote-images-whitelist")[0], CompareOperator.EQ, "a@example.com");
    int width, height;
    to.get ("window-size", "(ii)", out width, out height);
    assert_cmpint (width, CompareOperator.EQ, 1024);
    assert_cmpint (height, CompareOperator.EQ, 750);
    // What was never set stays at its default rather than being written
    assert_null (to.get_user_value ("paned-end-position"));

    // Only once: a later reset is not undone
    to.reset ("paned-start-position");
    Mail.SettingsMigration.migrate_app (from, to);
    assert_cmpint (to.get_int ("paned-start-position"), CompareOperator.EQ, 190);
}

private void test_account_keeps_its_own_value () {
    var fixture = new Fixture (
        new GLib.Settings.with_path ("io.elementary.mail.accounts", "/io/elementary/mail/accounts/one/"),
        new GLib.Settings.with_path ("com.oculusdesktop.mail.accounts", "/com/oculusdesktop/mail/accounts/one/")
    );
    var from = fixture.from;
    var to = fixture.to;

    from.set_boolean ("expanded", false);
    from.set_strv ("expanded-folders", { "INBOX" });
    to.set_strv ("expanded-folders", { "Sent" });
    Mail.SettingsMigration.copy (from, to);

    assert_false (to.get_boolean ("expanded"));
    assert_cmpstr (to.get_strv ("expanded-folders")[0], CompareOperator.EQ, "Sent");
}

public int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/settings-migration/app", test_copies_what_was_set);
    Test.add_func ("/settings-migration/account", test_account_keeps_its_own_value);
    return Test.run ();
}
