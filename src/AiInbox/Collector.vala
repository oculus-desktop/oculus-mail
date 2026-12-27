/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

// Reads the week's mail of every account's inbox through Camel. It reads and never changes anything.
public class Mail.AiInbox.Collector : Object, Reader {
    // Seconds a server gets to answer about new mail. A test makes it shorter.
    public static uint patience = 20;
    // While the page is watched, the longest a run waits for mail in all, before the model is given what there is
    public static uint wait_limit = 30;
    // With nobody watching, the longest it waits for messages to be saved
    private const uint BACKGROUND_WAIT = 15 * 60;

    // Whether someone has the page on screen, waiting
    public bool watched { get; set; default = false; }
    public Downloader downloader { get; private set; default = new Downloader (); }

    // The account whose new mail is being asked for, the `number`th of `count`
    public signal void checking (string account, uint number, uint count);
    // How many of the messages a run needs are saved on this computer
    public signal void fetching (uint done, uint total);

    // The inboxes of the last collect, by account
    private HashTable<string, Camel.Folder> inboxes = new HashTable<string, Camel.Folder> (str_hash, str_equal);
    // Microseconds this run has spent waiting for mail
    private int64 waited = 0;

    // The folder marked as the inbox, or else one with that name: IMAP calls it "INBOX", Exchange and Microsoft 365
    // "Inbox"
    public static string? inbox_in (Camel.FolderInfo? first) {
        unowned Camel.FolderInfo? info = first;
        while (info != null) {
            if (((int) info.flags & Camel.FOLDER_TYPE_MASK) == Camel.FolderInfoFlags.TYPE_INBOX
                || info.full_name.ascii_casecmp ("inbox") == 0) {
                return info.full_name;
            }
            var below = inbox_in ((Camel.FolderInfo?) info.child);
            if (below != null) {
                return below;
            }
            info = (Camel.FolderInfo?) info.next;
        }
        return null;
    }

    // The conversations of every inbox with a message that arrived after `since`
    public async GenericArray<Conversation> collect (int64 since, Cancellable? cancellable = null) throws Error {
        unowned var session = Backend.Session.get_default ();
        yield session.start ();

        inboxes.remove_all ();
        downloader.reset ();
        waited = 0;
        var conversations = new GenericArray<Conversation> ();
        var accounts = session.get_accounts ();
        uint number = 0;
        foreach (var account in accounts) {
            number++;
            var store = account.service as Camel.Store;
            if (store == null) {
                continue;
            }
            checking (account.service.display_name, number, accounts.size);
            try {
                // An account whose folders are not listed yet is asked for its inbox
                var name = inbox_in (account.folders);
                var folder = name != null ? yield store.get_folder ((!) name, 0, Priority.LOW, cancellable)
                                          : yield store.get_inbox_folder (Priority.LOW, cancellable);
                if (folder == null) {
                    continue;
                }
                if (NetworkMonitor.get_default ().network_available) {
                    var started = get_monotonic_time ();
                    var seconds = patience;
                    if (watched) {
                        var left = (int64) wait_limit - waited / 1000000;
                        seconds = (uint) int64.min (patience, int64.max (left, 1));
                    }
                    yield refresh (folder, seconds, cancellable);
                    waited += get_monotonic_time () - started;
                    if (cancellable != null) {
                        cancellable.set_error_if_cancelled ();
                    }
                }
                inboxes[account.service.uid] = folder;
                add_conversations (conversations, account, folder, since);
            } catch (IOError.CANCELLED e) {
                throw e;
            } catch (Error e) {
                warning ("AI Inbox: could not read the inbox of %s: %s", account.service.display_name, e.message);
            }
        }

        // The ones with the newest mail first
        conversations.sort_with_data ((a, b) => {
            var first = a.refs[a.refs.length - 1].date;
            var second = b.refs[b.refs.length - 1].date;
            return first > second ? -1 : (first < second ? 1 : 0);
        });
        // All of the week's mail is saved in the background, the newest first
        foreach (var conversation in conversations.data) {
            for (int i = (int) conversation.refs.length - 1; i >= 0; i--) {
                var message = conversation.refs[i];
                downloader.add (inboxes[message.account_uid], message, false);
            }
        }
        return conversations;
    }

    // Asks for new mail, and waits only so long: a first sync, or a server that does not answer, would hold up the whole
    // run. The request is left to finish, so its mail is there for the next one.
    private static async void refresh (Camel.Folder folder, uint seconds, Cancellable? cancellable) {
        bool waiting = true;
        uint timer = 0;
        timer = Timeout.add_seconds (seconds, () => {
            timer = 0;
            if (waiting) {
                waiting = false;
                refresh.callback ();
            }
            return Source.REMOVE;
        });
        folder.refresh_info.begin (Priority.LOW, cancellable, (obj, res) => {
            try {
                folder.refresh_info.end (res);
            } catch (Error e) {
                debug ("AI Inbox: using what is saved: %s", e.message);
            }
            if (waiting) {
                waiting = false;
                refresh.callback ();
            }
        });
        yield;
        if (timer != 0) {
            Source.remove (timer);
        }
    }

    private void add_conversations (GenericArray<Conversation> conversations, Backend.Account account,
                                    Camel.Folder folder, int64 since) {
#if HAS_CAMEL_3_58
        var uids = folder.dup_uids ();
        var recent = new GenericArray<weak string> ();
#else
        var uids = folder.get_uids ();
        var recent = new GenericArray<string> ();
#endif /* HAS_CAMEL_3_58 */
        for (int i = 0; i < uids.length; i++) {
            var info = folder.get_message_info (uids[i]);
            if (info != null && arrived (info) >= since
                && (info.flags & (Camel.MessageFlags.DELETED | Camel.MessageFlags.JUNK)) == 0) {
                recent.add (uids[i]);
            }
        }
        if (recent.length == 0) {
            return;
        }

#if HAS_CAMEL_3_58
        var thread = new Camel.FolderThread (folder, (GLib.GenericArray<string>?) recent, Camel.FolderThreadFlags.NONE);
        for (unowned Camel.FolderThreadNode? node = thread.get_tree (); node != null; node = node.get_next ()) {
#else
        var thread = new Camel.FolderThread (folder, recent, false);
        for (unowned Camel.FolderThreadNode? node = thread.tree; node != null; node = node.next) {
#endif /* HAS_CAMEL_3_58 */
            var conversation = new Conversation ();
            conversation.account_name = account.service.display_name;
            add_messages (conversation, account.service.uid, folder, node);
            if (conversation.refs.length > 0) {
                conversation.refs.sort_with_data ((a, b) => a.date < b.date ? -1 : (a.date > b.date ? 1 : 0));
                conversations.add (conversation);
            }
        }
    }

    private static int64 arrived (Camel.MessageInfo info) {
        return info.date_received > 0 ? info.date_received : info.date_sent;
    }

    private static void add_messages (Conversation conversation, string account_uid, Camel.Folder folder,
                                      Camel.FolderThreadNode node) {
#if HAS_CAMEL_3_58
        unowned Camel.MessageInfo? info = (Camel.MessageInfo?) node.get_item ();
#else
        unowned Camel.MessageInfo? info = node.message;
#endif /* HAS_CAMEL_3_58 */
        if (info != null) {
            conversation.refs.add (to_ref (account_uid, folder.full_name, info));
            conversation.answered = conversation.answered || Camel.MessageFlags.ANSWERED in (int) info.flags;
            conversation.flagged = conversation.flagged || Camel.MessageFlags.FLAGGED in (int) info.flags;
        }
#if HAS_CAMEL_3_58
        for (unowned Camel.FolderThreadNode? child = node.get_child (); child != null; child = child.get_next ()) {
#else
        for (unowned Camel.FolderThreadNode? child = node.child; child != null; child = child.next) {
#endif /* HAS_CAMEL_3_58 */
            add_messages (conversation, account_uid, folder, child);
        }
    }

    private static MessageRef to_ref (string account_uid, string folder, Camel.MessageInfo info) {
        var message = new MessageRef ();
        message.account_uid = account_uid;
        message.folder = folder;
        message.uid = info.uid;
        message.message_id = info.message_id != 0 ? info.message_id.to_string () : "";
        var address = new Camel.InternetAddress ();
        address.unformat (info.from ?? "");
        unowned string? name = null;
        unowned string? email = null;
        if (address.get (0, out name, out email)) {
            message.from = name != null && name != "" ? name : (email ?? "");
        } else {
            message.from = info.from ?? "";
        }
        message.subject = info.subject ?? "";
        message.date = arrived (info);
        return message;
    }

    public void want (MessageRef message) {
        var folder = inboxes[message.account_uid];
        if (folder != null) {
            downloader.add (folder, message, true);
        }
    }

    public async void obtain (GenericArray<MessageRef> messages, Cancellable? cancellable = null) throws Error {
        var pending = new GenericArray<MessageRef> ();
        foreach (var message in messages.data) {
            pending.add (message);
        }
        // Asked for again, the last first, so that they are fetched in the order given
        for (int i = (int) pending.length - 1; i >= 0; i--) {
            want (pending[i]);
        }

        var started = get_monotonic_time ();
        while (true) {
            var expected = false;
            for (int i = (int) pending.length - 1; i >= 0; i--) {
                var folder = inboxes[pending[i].account_uid];
                if (folder == null || downloader.has (folder, pending[i])) {
                    pending.remove_index (i);
                } else {
                    expected = expected || downloader.working (pending[i].account_uid);
                }
            }
            fetching (messages.length - pending.length, messages.length);

            var passed = get_monotonic_time () - started;
            if (!expected || passed >= BACKGROUND_WAIT * 1000000LL
                || (watched && waited + passed >= wait_limit * 1000000LL)) {
                break;
            }
            Timeout.add (500, obtain.callback);
            yield;
            if (cancellable != null) {
                cancellable.set_error_if_cancelled ();
            }
        }
        waited += get_monotonic_time () - started;
    }

    // Only what is saved: the downloader is what talks to the server
    public async string? read (MessageRef message, Cancellable? cancellable = null) throws Error {
        var folder = inboxes[message.account_uid];
        if (folder == null) {
            return null;
        }
        // Still on its way: asking Camel for it would wait for the server
        if (!downloader.has (folder, message)) {
            message.missing = true;
            return null;
        }
        try {
            var mime = folder.get_message_cached (message.uid, cancellable);
            message.missing = mime == null;
            if (mime == null) {
                return null;
            }
            var text = yield NeedsReply.read_text ((!) mime, cancellable);
            // What was sent encrypted is not written back to disk in other words
            return AskMail.is_encrypted ((!) mime, text) ? null : text;
        } catch (Error e) {
            if (cancellable != null) {
                cancellable.set_error_if_cancelled ();
            }
            debug ("AI Inbox: could not read a message: %s", e.message);
            return null;
        }
    }

    /**
     * Where the message is now: where it was, or else the account's archive under the same Message-ID. Null when it is in
     * neither (moved elsewhere, or deleted).
     */
    public static async MessageRef? locate (MessageRef message, Cancellable? cancellable = null) {
        unowned var session = Backend.Session.get_default ();
        foreach (var account in session.get_accounts ()) {
            if (account.service.uid != message.account_uid) {
                continue;
            }
            var store = (Camel.Store) account.service;
            try {
                var folder = yield store.get_folder (message.folder, 0, Priority.DEFAULT, cancellable);
                var info = folder != null ? folder.get_message_info (message.uid) : null;
                if (info != null && (info.flags & Camel.MessageFlags.DELETED) == 0
                    && (message.message_id == "" || info.message_id.to_string () == message.message_id)) {
                    return message;
                }
            } catch (Error e) {
                debug ("AI Inbox: %s", e.message);
            }

            var archive = Utils.strip_folder_full_name (message.account_uid, session.get_archive_folder_uri_for_service (store));
            if (archive == null || message.message_id == "") {
                return null;
            }
            try {
                var folder = yield store.get_folder (archive, 0, Priority.DEFAULT, cancellable);
                yield folder.refresh_info (Priority.DEFAULT, cancellable);
#if HAS_CAMEL_3_58
                var uids = folder.dup_uids ();
#else
                var uids = folder.get_uids ();
#endif /* HAS_CAMEL_3_58 */
                for (int i = 0; i < uids.length; i++) {
                    var info = folder.get_message_info (uids[i]);
                    if (info != null && info.message_id.to_string () == message.message_id
                        && (info.flags & Camel.MessageFlags.DELETED) == 0) {
                        return to_ref (message.account_uid, archive, info);
                    }
                }
            } catch (Error e) {
                debug ("AI Inbox: %s", e.message);
            }
        }
        return null;
    }
}
