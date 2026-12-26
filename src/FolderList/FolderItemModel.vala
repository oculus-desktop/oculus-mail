/*
 * SPDX-License-Identifier: LGPL-3.0-or-later
 * SPDX-FileCopyrightText: 2017-2026 elementary, Inc. (https://elementary.io)
 *
 * Authored by: Corentin Noël <corentin@elementary.io>
 */

public class Mail.FolderItemModel : Marble.SourceList.ExpandableItem {
    public signal void start_edit ();

    public Backend.Account account { get; construct; }

    private Camel.FolderInfo _folder_info;
    public Camel.FolderInfo folder_info {
        get {
            return _folder_info;
        }
        construct set {
            _folder_info = value;
            update_infos ();
        }
    }

    public bool is_special_folder { get; private set; default = true; }
    public int pos { get; private set; }

    private Cancellable cancellable;
    private string old_name;

    public FolderItemModel (Backend.Account account, Camel.FolderInfo folder_info) {
        Object (
            account: account,
            folder_info: folder_info
        );
    }

    construct {
        cancellable = new GLib.Cancellable ();
        // update_infos () first runs while the properties are being set, before the parent class has made itself not
        // editable, so what it decided is applied again
        editable = !is_special_folder;
    }

    ~FolderItemModel () {
        cancellable.cancel ();
    }

    public override GLib.Menu? get_context_menu () {
        // The folder list carries these out, finding the folder again by account and name
        var target = new Variant ("(ss)", account.service.uid, folder_info.full_name);

        var menu = new GLib.Menu ();
        var refresh_item = new GLib.MenuItem (_("Refresh folder"), null);
        refresh_item.set_action_and_target_value (FolderList.ACTION_PREFIX + FolderList.ACTION_REFRESH_FOLDER, target);
        menu.append_item (refresh_item);

        if (!is_special_folder) {
            var rename_item = new GLib.MenuItem (_("Rename folder"), null);
            rename_item.set_action_and_target_value (FolderList.ACTION_PREFIX + FolderList.ACTION_RENAME_FOLDER, target);
            var rename_section = new GLib.Menu ();
            rename_section.append_item (rename_item);
            menu.append_section (null, rename_section);
        }

        return menu;
    }

    private void update_infos () {
        name = old_name = folder_info.display_name;
        if (folder_info.unread > 0) {
            badge = "%d".printf (folder_info.unread);
        }

        var full_folder_info_flags = Utils.get_full_folder_info_flags (account.service, folder_info);
        switch (full_folder_info_flags & Camel.FOLDER_TYPE_MASK) {
            case Camel.FolderInfoFlags.TYPE_INBOX:
                icon = new ThemedIcon ("mail-inbox");
                pos = 1;
                break;
            case Camel.FolderInfoFlags.TYPE_DRAFTS:
                icon = new ThemedIcon ("mail-drafts");
                pos = 2;
                break;
            case Camel.FolderInfoFlags.TYPE_OUTBOX:
                icon = new ThemedIcon ("mail-outbox");
                pos = 3;
                break;
            case Camel.FolderInfoFlags.TYPE_SENT:
                icon = new ThemedIcon ("mail-sent");
                pos = 4;
                break;
            case Camel.FolderInfoFlags.TYPE_ARCHIVE:
                icon = new ThemedIcon ("mail-archive");
                pos = 5;
                badge = null;
                break;
            case Camel.FolderInfoFlags.TYPE_TRASH:
                icon = new ThemedIcon (folder_info.total == 0 ? "user-trash" : "user-trash-full");
                pos = 6;
                badge = null;
                break;
            case Camel.FolderInfoFlags.TYPE_JUNK:
                icon = new ThemedIcon ("edit-flag");
                pos = 7;
                break;
            default:
                icon = new ThemedIcon ("folder");
                pos = 8;
                is_special_folder = false;
                break;
        }

        if (!is_special_folder && editable != true) {
            editable = true;
            edited.connect (rename);
        } else if (is_special_folder) {
            editable = false;
            edited.disconnect (rename);
        }
    }

    public async void refresh () {
        var offlinestore = (Camel.Store)account.service;
        try {
            var folder = yield offlinestore.get_folder (folder_info.full_name, 0, GLib.Priority.DEFAULT, cancellable);
            yield folder.refresh_info (GLib.Priority.DEFAULT, cancellable);
        } catch (Error e) {
            critical (e.message);
        }
    }

    private void cancel_rename () {
        name = old_name;
        notify["name"].disconnect (cancel_rename);
    }

    private async void rename (string new_name) {
        if (new_name == old_name) {
            return;
        }

        if ("/" in new_name) {
            if (name == old_name) {
                notify["name"].connect (cancel_rename);
            } else {
                cancel_rename ();
            }

            MainWindow.send_error_message (
                _("Couldn't rename “%s”").printf (name),
                _("Folder names cannot contain “/”"),
                "folder"
            );

            return;
        }

        string[] split_full_name = folder_info.full_name.split_set ("/");
        split_full_name[split_full_name.length - 1] = new_name;
        var new_full_name = string.joinv ("/", split_full_name);

        var offlinestore = (Camel.Store)account.service;

        Camel.FolderInfo? new_folder_info = null;
        try {
            new_folder_info = yield offlinestore.get_folder_info (new_full_name, FAST, GLib.Priority.DEFAULT, cancellable);
        } catch (Error e) {
            warning (e.message);
        }

        if (new_folder_info != null) {
            if (name == old_name) {
                notify["name"].connect (cancel_rename);
            } else {
                cancel_rename ();
            }

            MainWindow.send_error_message (
                _("Couldn't rename “%s”").printf (name),
                _("A folder named “%s” already exists").printf (new_name),
                "folder"
            );

            return;
        }

        try {
            // Held until the rename is over: evolution-data-server's IMAP rename drops its own reference to the folder
            // and goes on using it, which crashes when nothing else has it open
            var held = yield offlinestore.get_folder (folder_info.full_name, 0, GLib.Priority.DEFAULT, cancellable);
            yield offlinestore.rename_folder (folder_info.full_name, new_full_name, GLib.Priority.DEFAULT, cancellable);
            debug ("Renamed %s", held.full_name);
        } catch (Error e) {
            if (name == old_name) {
                notify["name"].connect (cancel_rename);
            } else {
                cancel_rename ();
            }

            MainWindow.send_error_message (
                _("Couldn't rename “%s”").printf (name),
                e.message,
                "folder"
            );
        }
    }
}
