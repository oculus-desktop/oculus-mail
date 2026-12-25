/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop Project
 */

// Mail's settings were kept under elementary's schema names until version 27.0. These copy what the person had set
namespace Mail.SettingsMigration {
    // Copies the values set in `from` that `to` has a key for and does not have a value of its own yet
    public void copy (GLib.Settings from, GLib.Settings to) {
        foreach (var key in from.settings_schema.list_keys ()) {
            if (!to.settings_schema.has_key (key) || to.get_user_value (key) != null) {
                continue;
            }

            var value = from.get_user_value (key);
            if (value != null) {
                to.set_value (key, value);
            }
        }
    }

    // GTK 3 saved the size with the window's shadow around it, GTK 4 saves it without
    private const int GTK3_SHADOW = 98;

    // Once only, so a setting the person later puts back to its default stays there
    public void migrate_app (GLib.Settings from, GLib.Settings to) {
        if (!to.get_boolean ("settings-migrated")) {
            var sized = to.get_user_value ("window-size") == null && from.get_user_value ("window-size") != null;
            copy (from, to);
            if (sized) {
                int width, height;
                to.get ("window-size", "(ii)", out width, out height);
                to.set ("window-size", "(ii)", width - GTK3_SHADOW, height - GTK3_SHADOW);
            }

            to.set_boolean ("settings-migrated", true);
        }
    }
}
