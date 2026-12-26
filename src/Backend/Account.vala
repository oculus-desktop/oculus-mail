// -*- Mode: vala; indent-tabs-mode: nil; tab-width: 4 -*-
/*-
 * Copyright (c) 2017 elementary LLC. (https://elementary.io)
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <http://www.gnu.org/licenses/>.
 *
 * Authored by: Corentin Noël <corentin@elementary.io>
 */

public class Mail.Backend.Account : GLib.Object {
    public Camel.Service service { get; construct; }

    // The folder list as it was last read: from this computer at first, from the server once it has answered
    public Camel.FolderInfo? folders { get; private set; default = null; }
    public bool is_connected { get; private set; default = false; }
    public signal void connected ();

    public Account (Camel.Service service) {
        Object (service: service);
    }

    construct {
        unowned var network_monitor = GLib.NetworkMonitor.get_default ();
        network_monitor.network_changed.connect (manage_connection);
    }

    public async void read_folders (Camel.StoreGetFolderInfoFlags flags, GLib.Cancellable? cancellable = null) throws GLib.Error {
        var folderinfo = yield ((Camel.Store) service).get_folder_info (null, flags, GLib.Priority.DEFAULT, cancellable);
        if (folderinfo != null) {
            folders = folderinfo;
        }

        // The server's list can name folders that were not saved yet, as on an account's first start
        if (!(Camel.StoreGetFolderInfoFlags.FAST in flags)) {
            keep_offline_copies.begin (true);
        }
    }

    // To be called while the store is still offline, so that nothing here waits for the server: it can take minutes,
    // and everything that has been saved is shown before it answers
    public async void load_saved () {
        try {
            yield read_folders (Camel.StoreGetFolderInfoFlags.RECURSIVE | Camel.StoreGetFolderInfoFlags.FAST);
        } catch (Error e) {
            warning ("Could not read the saved folders of %s: %s", service.display_name, e.message);
        }

        // Connecting downloads what is missing in these
        yield keep_offline_copies (false);
    }

    // The mail in these folders is downloaded and stays. Elsewhere Camel drops a message not opened for a week.
    private async void keep_offline_copies (bool download) {
        var names = new GenericArray<string> ();
        collect_kept_folders (folders, names);

        foreach (var full_name in names) {
            try {
                var folder = yield ((Camel.Store) service).get_folder (full_name, 0, GLib.Priority.DEFAULT, null);
                if (folder is Camel.OfflineFolder) {
                    unowned var offline_folder = (Camel.OfflineFolder) folder;
                    offline_folder.set_offline_sync (Camel.ThreeState.ON);
                    // Only a folder never fetched needs this: for the others Camel fetches what is new by itself, and
                    // asking again makes a slow server slower
                    if (download && folder.get_message_count () == 0) {
                        yield folder.refresh_info (GLib.Priority.LOW, null);
                        yield offline_folder.downsync (null, GLib.Priority.LOW, null);
                    }
                }
            } catch (Error e) {
                debug ("Could not keep %s offline: %s", full_name, e.message);
            }
        }
    }

    private static void collect_kept_folders (Camel.FolderInfo? first, GenericArray<string> names) {
        unowned Camel.FolderInfo? folderinfo = first;
        while (folderinfo != null) {
            var type = (int) folderinfo.flags & Camel.FOLDER_TYPE_MASK;
            if (type == Camel.FolderInfoFlags.TYPE_INBOX || type == Camel.FolderInfoFlags.TYPE_SENT
                || type == Camel.FolderInfoFlags.TYPE_DRAFTS || folderinfo.full_name.ascii_casecmp ("inbox") == 0) {
                names.add (folderinfo.full_name);
            }
            collect_kept_folders ((Camel.FolderInfo?) folderinfo.child, names);
            folderinfo = (Camel.FolderInfo?) folderinfo.next;
        }
    }

    public unowned Camel.FolderInfo? find_folder (string full_name) {
        return find_in (folders, full_name);
    }

    private static unowned Camel.FolderInfo? find_in (Camel.FolderInfo? first, string full_name) {
        unowned Camel.FolderInfo? folderinfo = first;
        while (folderinfo != null) {
            if (folderinfo.full_name == full_name) {
                return folderinfo;
            }
            unowned Camel.FolderInfo? found = find_in ((Camel.FolderInfo?) folderinfo.child, full_name);
            if (found != null) {
                return found;
            }
            folderinfo = (Camel.FolderInfo?) folderinfo.next;
        }
        return null;
    }

    public async void manage_connection (bool online) {
        var offlinestore = (Camel.OfflineStore)service;

        if (online) {
            try {
                yield offlinestore.set_online (true, GLib.Priority.DEFAULT, null);
                is_connected = true;
                connected ();
                yield offlinestore.synchronize (false, GLib.Priority.DEFAULT, null);
                debug ("Account '%s' connected to remote server.", service.display_name);
            } catch (Error e) {
                /* Don't show an error when the network is unavailable as it can be thrown when trying to connect
                   although the internet connection isn't fully available yet or on a rapid change of the connection */
                if (e is Camel.ServiceError.UNAVAILABLE || e.domain == GLib.IOError.quark ()) {
                    warning ("Could not connect to %s: %s", service.display_name, e.message);
                } else {
                    var error_dialog = new Granite.MessageDialog.with_image_from_icon_name (
                        _("Unable to connect"),
                        _("There was an unexpected error while trying to connect to the server."),
                        "network-error"
                    );
                    error_dialog.show_error_details (e.message);
                    error_dialog.response.connect (() => error_dialog.destroy ());
                    unowned var application = (Gtk.Application) GLib.Application.get_default ();
                    foreach (unowned var window in application.get_windows ()) {
                        if (window is MainWindow) {
                            error_dialog.transient_for = window;
                            break;
                        }
                    }
                    error_dialog.present ();
                }
            }
            return;
        }

        is_connected = false;
        try {
            yield offlinestore.set_online (false, GLib.Priority.DEFAULT, null);
            debug ("Account '%s' disconnected from remote server.", service.display_name);
        } catch (Error e) {
            if (e is Camel.ServiceError.UNAVAILABLE || e is GLib.IOError.CANCELLED) {
                debug (e.message);
            } else {
                critical (e.message);
            }
        }
    }

    public static uint hash (Mail.Backend.Account account) {
        return GLib.str_hash (account.service.uid);
    }
    public bool equal (Mail.Backend.Account account2) {
        return hash (this) == hash (account2);
    }
}
