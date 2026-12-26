// -*- Mode: vala; indent-tabs-mode: nil; tab-width: 4 -*-
/*-
 * Copyright (c) 2017 elementary LLC. (https://elementary.io)
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 3 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the
 * Free Software Foundation, Inc., 59 Temple Place - Suite 330,
 * Boston, MA 02111-1307, USA.
 *
 * Authored by: Corentin Noël <corentin@elementary.io>
 */

public class Mail.AccountItemModel : Marble.SourceList.ExpandableItem, Marble.SourceListSortable {
    public Mail.Backend.Account account { get; construct; }

    public signal void loaded ();
    public signal void start_edit (Marble.SourceList.Item item);

    private GLib.Cancellable connect_cancellable;
    private Gee.HashMap<string, FolderItemModel> folder_items;
    private AccountSavedState saved_state;
    private unowned Camel.OfflineStore offlinestore;

    public AccountItemModel (Mail.Backend.Account account) {
        Object (account: account);
    }

    construct {
        visible = true;
        connect_cancellable = new GLib.Cancellable ();
        folder_items = new Gee.HashMap<string, FolderItemModel> ();
        saved_state = new AccountSavedState (account);
        saved_state.bind_with_expandable_item (this);

        offlinestore = (Camel.OfflineStore) account.service;
        name = offlinestore.display_name;
        offlinestore.folder_created.connect (folder_created);
        offlinestore.folder_deleted.connect (folder_deleted);
        offlinestore.folder_info_stale.connect (reload_folders);
        offlinestore.folder_renamed.connect (folder_renamed);
    }

    ~AccountItemModel () {
        connect_cancellable.cancel ();
    }

    public FolderItemModel? get_folder_item (string full_name) {
        return folder_items[full_name];
    }

    public async void load () {
        // The saved list first, without waiting for the server, which can take minutes or fail: an account with no
        // folders is not shown at all. The server is then asked for what has changed.
        if (yield read_folders (Camel.StoreGetFolderInfoFlags.RECURSIVE | Camel.StoreGetFolderInfoFlags.FAST)) {
            read_folders.begin (Camel.StoreGetFolderInfoFlags.RECURSIVE);
        } else {
            yield read_folders (Camel.StoreGetFolderInfoFlags.RECURSIVE);
        }
    }

    private async bool read_folders (Camel.StoreGetFolderInfoFlags flags) {
        try {
            var folderinfo = yield offlinestore.get_folder_info (null, flags, GLib.Priority.DEFAULT, connect_cancellable);
            if (folderinfo != null) {
                show_info (folderinfo, this);
                if (!(Camel.StoreGetFolderInfoFlags.FAST in flags)) {
                    remove_unlisted (folderinfo);
                }
                return true;
            }
        } catch (Error e) {
            if (!(e is GLib.IOError.CANCELLED)) {
                warning ("Could not list the folders of %s: %s", name, e.message);
            }
        }

        return false;
    }

    // Folders of the saved list that the server no longer has
    private void remove_unlisted (Camel.FolderInfo folderinfo) {
        var listed = new Gee.HashSet<string> ();
        collect_names (folderinfo, listed);

        foreach (var full_name in folder_items.keys.to_array ()) {
            if (!(full_name in listed)) {
                folder_items[full_name].parent.remove (folder_items[full_name]);
                folder_items.unset (full_name);
            }
        }
    }

    private static void collect_names (Camel.FolderInfo? first, Gee.Set<string> names) {
        unowned Camel.FolderInfo? folderinfo = first;
        while (folderinfo != null) {
            names.add (folderinfo.full_name);
            collect_names ((Camel.FolderInfo?) folderinfo.child, names);
            folderinfo = (Camel.FolderInfo?) folderinfo.next;
        }
    }

    private void folder_renamed (string old_name, Camel.FolderInfo folder_info) {
        FolderItemModel item;
        folder_items.unset (old_name, out item);
        item.folder_info = folder_info;
        folder_items[folder_info.full_name] = item;
    }

    private void folder_deleted (Camel.FolderInfo folder_info) {
        Mail.FolderItemModel? item = folder_items[folder_info.full_name];
        if (item != null) {
            item.parent.remove (item);
            folder_items.unset (folder_info.full_name);
        }
    }

    private void folder_created (Camel.FolderInfo folder_info) {
        if (folder_info.parent == null) {
            show_info (folder_info, this);
        } else {
            unowned Camel.FolderInfo parent_info = (Camel.FolderInfo) folder_info.parent;
            var parent_item = folder_items[parent_info.full_name];
            if (parent_item == null) {
                // Create the parent, then retry to create the children.
                folder_created (parent_info);
                folder_created (folder_info);
            } else {
                show_info (folder_info, parent_item);
            }
        }
    }

    private async void reload_folders () {
        var offlinestore = (Camel.OfflineStore) account.service;
        foreach (var folder_item in folder_items.values) {
            try {
                var folder_info = yield offlinestore.get_folder_info (folder_item.folder_info.full_name, 0, GLib.Priority.DEFAULT, connect_cancellable);
                folder_item.folder_info = folder_info;
            } catch (Error e) {
                // We can cancel the operation
                if (!(e is GLib.IOError.CANCELLED)) {
                    critical (e.message);
                }
            }
        }
    }

    private void show_info (Camel.FolderInfo? _folderinfo, Marble.SourceList.ExpandableItem item) {
        var folderinfo = _folderinfo;
        while (folderinfo != null) {
            // A folder can be announced as created while the whole list is still being read: it is only shown once
            var folder_item = folder_items[folderinfo.full_name];
            if (folder_item != null) {
                folder_item.folder_info = folderinfo;
                if (folderinfo.child != null) {
                    show_info ((Camel.FolderInfo?) folderinfo.child, folder_item);
                }
                folderinfo = (Camel.FolderInfo?) folderinfo.next;
                continue;
            }

            folder_item = new FolderItemModel (account, folderinfo);
            saved_state.bind_with_expandable_item (folder_item);
            folder_items[folderinfo.full_name] = folder_item;
            var shown = folder_item;
            folder_item.start_edit.connect (() => start_edit (shown));

            if (folderinfo.child != null) {
                show_info ((Camel.FolderInfo?) folderinfo.child, folder_item);
            }

            if (folder_item.is_special_folder) {
                add (folder_item);
            } else {
                item.add (folder_item);
            }

            folderinfo = (Camel.FolderInfo?) folderinfo.next;
        }
    }

    public int compare (Marble.SourceList.Item a, Marble.SourceList.Item b) {
        if (a is Mail.FolderItemModel && b is Mail.FolderItemModel) {
            var folder_a = (Mail.FolderItemModel) a;
            var folder_b = (Mail.FolderItemModel) b;

            return folder_a.pos - folder_b.pos;
        }

        return 0;
    }

    public bool allow_dnd_sorting () {
        return false;
    }

    public override GLib.Menu? get_context_menu () {
        var menu = new Menu ();
        menu.append (
            _("Edit Aliases…"),
            Action.print_detailed_name (FolderList.ACTION_PREFIX + FolderList.ACTION_EDIT_ALIASES, account.service.uid)
        );

        return menu;
    }
}
