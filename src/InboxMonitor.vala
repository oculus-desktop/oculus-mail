/*
* Copyright 2021 elementary, Inc. (https://elementary.io)
*
* This program is free software; you can redistribute it and/or
* modify it under the terms of the GNU General Public
* License as published by the Free Software Foundation; either
* version 3 of the License, or (at your option) any later version.
*
* This program is distributed in the hope that it will be useful,
* but WITHOUT ANY WARRANTY; without even the implied warranty of
* MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
* General Public License for more details.
*
* You should have received a copy of the GNU General Public
* License along with this program; if not, write to the
* Free Software Foundation, Inc., 51 Franklin Street, Fifth Floor,
* Boston, MA 02110-1301 USA
*/

public class Mail.InboxMonitor : GLib.Object {
    // Lines in a notification, characters of a subject in one, and messages that can be stepped through from it
    private const int MAX_DESCRIBED = 10;
    private const int MAX_SUBJECT = 100;
    private const int MAX_OPENED = 50;

    private NetworkMonitor network_monitor;
    private Mail.Backend.Session session;
    private HashTable<Mail.Backend.Account, Camel.Folder> inbox_folders;
    private HashTable<Mail.Backend.Account, uint> synchronize_timeout_ids;

    construct {
        inbox_folders = new HashTable<Mail.Backend.Account, Camel.Folder> (Mail.Backend.Account.hash, Mail.Backend.Account.equal);
        synchronize_timeout_ids = new HashTable<Mail.Backend.Account, uint> (Mail.Backend.Account.hash, Mail.Backend.Account.equal);

        network_monitor = GLib.NetworkMonitor.get_default ();
        session = Mail.Backend.Session.get_default ();
    }

    public async void start () {
        yield session.start ();

        session.get_accounts ().foreach ((account) => {
            add_account (account);
            return true;
        });

        session.account_added.connect (add_account);
        session.account_connected.connect ((account) => {
            if (inbox_folders.contains (account)) {
                inbox_folder_synchronize_sync.begin (account);
            } else {
                add_account (account);
            }
        });
        session.account_removed.connect (remove_account);
    }

    private void remove_account (Mail.Backend.Account account) {
        lock (inbox_folders) {
            inbox_folders.remove (account);
        }

        lock (synchronize_timeout_ids) {
            if (synchronize_timeout_ids.contains (account)) {
                GLib.Source.remove (synchronize_timeout_ids.get (account));
            }

            synchronize_timeout_ids.remove (account);
        }
    }

    private void add_account (Mail.Backend.Account account) {
        Camel.Store? store = (Camel.Store) account.service;

        if (store != null) {
            try {
                var folder = store.get_inbox_folder_sync (null);

                if (folder != null) {
                    var inbox_folder = store.get_folder_sync (folder.full_name, Camel.StoreGetFolderFlags.NONE, null);

                    if (inbox_folder != null) {
                        inbox_folder.changed.connect ((change_info) => {
                            inbox_folder_changed (account, change_info);
                        });

                        lock (inbox_folders) {
                            inbox_folders.insert (account, inbox_folder);
                        }

                        uint refresh_interval_in_minutes = 15;

                        debug ("[%s] Checking inbox for new mail every %u minutes…", folder.display_name, refresh_interval_in_minutes);
                        var refresh_timeout_id = GLib.Timeout.add_seconds (refresh_interval_in_minutes * 60, () => {
                            inbox_folder_synchronize_sync.begin (account);
                            return GLib.Source.CONTINUE;
                        });

                        lock (synchronize_timeout_ids) {
                            synchronize_timeout_ids.insert (account, refresh_timeout_id);
                        }

                        inbox_folder_synchronize_sync.begin (account);
                    }
                } else {
                    debug ("[%s] Inbox folder not found. Can't automatically check for new messages.", account.service.display_name);
                }
            } catch (Error e) {
                debug ("[%s] Error getting inbox folder: %s", account.service.display_name, e.message);
            }
        } else {
            debug ("[%s] No store available.", account.service.display_name);
        }
    }

    private async void inbox_folder_synchronize_sync (Mail.Backend.Account account) {
        if (!network_monitor.network_available) {
            debug ("[%s] Network is not avaible. Skipping…", account.service.display_name);
            return;
        }

        var inbox_folder = inbox_folders.get (account);
        if (inbox_folder != null) {
            debug ("[%s] Refreshing…", account.service.display_name);

            try {
                yield inbox_folder.refresh_info (GLib.Priority.DEFAULT, null);
            } catch (Error e) {
                debug ("[%s] Error refreshing: %s", account.service.display_name, e.message);
            }
        }
    }

    private void inbox_folder_changed (Mail.Backend.Account account, Camel.FolderChangeInfo changes) {
        var inbox_folder = inbox_folders.get (account);
        if (inbox_folder == null) {
            return;
        }

        unowned var added_uids = changes.get_added_uids ();
        if (added_uids != null) {
            var sender_names = new GenericSet<string> (str_hash, str_equal);
            var unseen_message_infos = new GenericArray<Camel.MessageInfo> ();

            added_uids.foreach ((added_uid) => {
                var message_info = inbox_folder.get_message_info (added_uid);

                // Moved or deleted again before this was told of it
                if (message_info != null && !(Camel.MessageFlags.SEEN in message_info.flags)) {
                    sender_names.add (sender_of (message_info));
                    unseen_message_infos.add (message_info);
                }
            });

            if (unseen_message_infos.length > 0) {
                notify_new_mail (account, inbox_folder, unseen_message_infos, sender_names.length);
            }
        }
    }

    // Clicking it opens the newest of these messages, from which the others are stepped through
    private void notify_new_mail (Mail.Backend.Account account, Camel.Folder inbox_folder,
                                  GenericArray<Camel.MessageInfo> messages, uint sender_count) {
        messages.sort_with_data ((a, b) => {
            var first = received (a);
            var second = received (b);
            return first > second ? -1 : (first < second ? 1 : 0);
        });

        var account_name = inbox_folder.parent_store.display_name;
        var sender = sender_of (messages[0]);
        var notification = new GLib.Notification (sender_count == 1 ? _("%s to %s").printf (sender, account_name) : account_name);

        if (messages.length == 1) {
            notification.set_body (messages[0].subject);
        } else {
            notification.set_body (describe (messages, sender_count));
        }

        var target = new VariantBuilder (new VariantType ("a(ssss)"));
        for (int i = 0; i < messages.length && i < MAX_OPENED; i++) {
            target.add ("(ssss)", account.service.uid, inbox_folder.full_name, messages[i].uid,
                        messages[i].message_id.to_string ());
        }
        notification.set_default_action_and_target_value (Application.ACTION_PREFIX + Application.ACTION_OPEN_MESSAGES,
                                                          target.end ());

        // Each account numbers its messages from the start, so the number alone would replace another's notification
        GLib.Application.get_default ().send_notification ("%s/%s".printf (account.service.uid, messages[0].uid), notification);
    }

    // What each message is, for the person and for the summary of waiting notifications
    private static string describe (GenericArray<Camel.MessageInfo> messages, uint sender_count) {
        ///TRANSLATORS: The %u is the number of new messages, e.g. "2 new messages"
        var count = ngettext ("%u new message", "%u new messages", messages.length).printf (messages.length);

        var body = new StringBuilder ();
        if (sender_count == 1) {
            body.append (count);
        } else {
            ///TRANSLATORS: The %s is the number of new messages, e.g. "2 new messages", the %u the number of senders
            body.append (ngettext ("%s from %u sender", "%s from %u senders", sender_count).printf (count, sender_count));
        }

        for (int i = 0; i < messages.length && i < MAX_DESCRIBED; i++) {
            var subject = (messages[i].subject ?? "").replace ("\n", " ").strip ();
            if (subject == "") {
                subject = _("(No Subject)");
            } else if (subject.char_count () > MAX_SUBJECT) {
                subject = subject.substring (0, subject.index_of_nth_char (MAX_SUBJECT - 1)) + "…";
            }

            body.append_c ('\n');
            if (sender_count > 1) {
                body.append (sender_of (messages[i])).append (": ");
            }
            body.append (subject);
        }

        if (messages.length > MAX_DESCRIBED) {
            var more = messages.length - MAX_DESCRIBED;
            body.append_c ('\n');
            body.append (ngettext ("and %u more", "and %u more", more).printf (more));
        }

        return body.str;
    }

    private static int64 received (Camel.MessageInfo message) {
        return message.date_received != 0 ? message.date_received : message.date_sent;
    }

    private static string sender_of (Camel.MessageInfo message) {
        unowned string? sender_address;
        unowned string? sender_name;

        var camel_address = new Camel.InternetAddress ();
        camel_address.unformat (message.from);
        camel_address.get (0, out sender_name, out sender_address);

        return sender_name ?? sender_address ?? _("Unknown sender");
    }
}
