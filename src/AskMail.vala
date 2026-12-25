/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

/**
 * What Mail gives Marble's mail pack: the folders that are open, through Camel. Nothing here reacts to model output: Marble's
 * ToolRunner calls these only after its policy allows a call, and open_compose only after the person pressed Accept on the
 * draft's card. It opens Mail's own composer and stops there: the person reads it and presses Send themselves. There is no
 * send, forward or delete-for-good in this class, because there is none in the mail pack.
 *
 * A message is named "<account uid>|<message uid>". Only the folders open in the conversation list are reachable.
 */
public class Mail.AskMail : Object, Marble.MailProvider {
    private const int MAX_RESULTS = 20;
    private const int MAX_BODY = 6000;

    private ConversationList conversations;
    // Where a message went when a tool moved it, so that taking the move back finds it under its new uid
    private Gee.HashMap<string, Place> moved_to;

    private class Place {
        public Camel.Folder folder;
        public string uid;
        public Place (Camel.Folder folder, string uid) {
            this.folder = folder;
            this.uid = uid;
        }
    }

    // Gives an Ask panel the tools for the mail that is open: the core pack and the mail pack, answered by this provider
    public static void attach (Marble.AskPanel panel, AskMail mail) {
        var tools = new Marble.ToolRegistry ();
        tools.provide ("mail.read", mail);
        tools.provide ("mail.write", mail);
        try {
            tools.add_pack (new Marble.CorePack ());
            tools.add_pack (new Marble.MailPack ());
        } catch (Error e) {
            warning ("Ask tools: %s", e.message);
        }
        panel.use_tools (tools, "com.oculusdesktop.mail");
        // Encrypted mail the model reads through a tool makes the whole conversation private: the model service then refuses
        // every model outside this computer, whatever the person agreed to. It stays so until the panel is rebuilt.
        mail.private_seen.connect (() => { panel.private_content = true; });
    }

    // An encrypted message was read: its text must not leave this computer
    public signal void private_seen ();

    // Whether the message is encrypted (S/MIME or OpenPGP), by its content type or an inline OpenPGP block
    public static bool is_encrypted (Camel.MimeMessage message, string? text = null) {
        var type = message.get_content_type ();
        if (type != null && (type.is ("multipart", "encrypted") || type.is ("application", "pkcs7-mime")
            || type.is ("application", "x-pkcs7-mime") || type.is ("application", "pgp-encrypted"))) {
            return true;
        }
        return text != null && text.contains ("-----BEGIN PGP MESSAGE-----");
    }

    public AskMail (ConversationList conversations) {
        this.conversations = conversations;
        moved_to = new Gee.HashMap<string, Place> ();
    }

    private static void split_id (string id, out string service_uid, out string uid) throws Error {
        var bar = id.index_of_char ('|');
        if (bar <= 0 || bar == id.length - 1) {
            throw new Marble.ToolError.BAD_ARGUMENTS ("That is not a message id. Use an id from mail.search.");
        }
        service_uid = id.substring (0, bar);
        uid = id.substring (bar + 1);
    }

    private Camel.Folder folder_of (string service_uid) throws Error {
        var folder = conversations.open_folders ()[service_uid];
        if (folder == null) {
            throw new Marble.ToolError.FAILED ("That message is not in a folder that is open.");
        }
        return folder;
    }

    private static string addresses_of (string? header, Gee.ArrayList<string> into) {
        if (header == null || header == "") {
            return "";
        }
        var list = new Camel.InternetAddress ();
        list.decode (header);
        for (int i = 0; i < list.length (); i++) {
            unowned string? address;
            if (list.get (i, null, out address) && address != null) {
                into.add (address);
            }
        }
        return header;
    }

    private static string date_text (Camel.MessageInfo info) {
        var stamp = info.date_sent != 0 ? info.date_sent : info.date_received;
        return new DateTime.from_unix_local (stamp).format ("%Y-%m-%d %H:%M");
    }

    public async GenericArray<Marble.MailSummary> search (string query, int limit) throws Error {
        var found = new GenericArray<Marble.MailSummary> ();
        var expressions = SearchQuery.parse (query).to_expressions ();
        string expression = "(match-all (and " + string.joinv ("", expressions) + "))";
        var wanted = limit <= 0 || limit > MAX_RESULTS ? MAX_RESULTS : limit;

        var hits = new Gee.ArrayList<Camel.MessageInfo> ();
        var ids = new Gee.HashMap<Camel.MessageInfo, string> ();
        {
            foreach (var entry in conversations.open_folders ().entries) {
                GenericArray<weak string>? uids = null;
                if (expressions.length == 0) {
                    uids = entry.value.dup_uids ();
                } else {
                    entry.value.search_sync (expression, out uids);
                }
                if (uids == null) {
                    continue;
                }
                for (int i = 0; i < uids.length; i++) {
                    var info = entry.value.get_message_info (uids[i]);
                    if (info != null) {
                        hits.add (info);
                        ids[info] = "%s|%s".printf (entry.key, uids[i]);
                    }
                }
            }
        }

        hits.sort ((a, b) => (int) (b.date_sent - a.date_sent).clamp (-1, 1));
        foreach (var info in hits) {
            if (found.length >= wanted) {
                break;
            }
            found.add (new Marble.MailSummary () {
                id = ids[info], from = info.from ?? "", subject = info.subject ?? "", date = date_text (info)
            });
        }
        return found;
    }

    private async Marble.MailMessage read_one (Camel.Folder folder, string id, string uid) throws Error {
        var info = folder.get_message_info (uid);
        if (info == null) {
            throw new Marble.ToolError.FAILED ("That message was not found.");
        }
        var mime = yield folder.get_message (uid, GLib.Priority.DEFAULT);
        var text = yield NeedsReply.read_text (mime);
        if (is_encrypted (mime, text)) {
            private_seen ();
        }
        if (text.char_count () > MAX_BODY) {
            text = text.substring (0, text.index_of_nth_char (MAX_BODY));
        }
        var addresses = new Gee.ArrayList<string> ();
        var message = new Marble.MailMessage () {
            id = id,
            subject = info.subject ?? "", date = date_text (info), body = text
        };
        message.from = addresses_of (info.from, addresses);
        message.to = addresses_of (info.to, addresses);
        addresses_of (info.cc, addresses);
        message.addresses = addresses.to_array ();
        return message;
    }

    public async Marble.MailMessage read_message (string id) throws Error {
        string uid;
        var folder = locate (id, out uid);
        return yield read_one (folder, id, uid);
    }

    public async GenericArray<Marble.MailMessage> read_thread (string id) throws Error {
        string uid;
        var folder = locate (id, out uid);
        var all = new GenericArray<Marble.MailMessage> ();
        string service_uid, ignored;
        var uids = new GenericArray<string> ();
        if (!moved_to.has_key (id)) {
            split_id (id, out service_uid, out ignored);
            uids = conversations.thread_uids (service_uid, uid);
        }
        if (uids.length == 0) {
            uids.add (uid);
        }
        for (int i = 0; i < uids.length && i < 10; i++) {
            all.add (yield read_one (folder, "%s|%s".printf (id.substring (0, id.index_of_char ('|')), uids[i]), uids[i]));
        }
        return all;
    }

    // Opens Mail's own composer, filled in. Nothing is sent: that is the Send button in that window.
    public async void open_compose (string to, string cc, string subject, string body, string? reply_to_id) throws Error {
        if (reply_to_id == null) {
            var query = new StringBuilder ();
            if (cc != "") query.append ("cc=%s&".printf (Uri.escape_string (cc)));
            query.append ("subject=%s&body=%s".printf (Uri.escape_string (subject), Uri.escape_string (body)));
            new Composer (to, query.str).present ();
            return;
        }

        string uid;
        var folder = locate (reply_to_id, out uid);
        var info = folder.get_message_info (uid);
        if (info == null) {
            throw new Marble.ToolError.FAILED ("That message was not found.");
        }
        var mime = yield folder.get_message (uid, GLib.Priority.DEFAULT);
        var composer = new Composer.with_quote (Composer.Type.REPLY, info, mime, null);
        composer.prefill (to, cc, subject, body);
        composer.present ();
    }

    // The folders of the accounts that are open, by full name, so the model need not guess one
    public override async string[] list_folders () throws Error {
        var names = new Gee.ArrayList<string> ();
        foreach (var info in conversations.folder_info_per_account.values) {
            collect_folders (info, names);
        }
        return names.to_array ();
    }

    private static void collect_folders (Camel.FolderInfo? info, Gee.ArrayList<string> into) {
        for (unowned Camel.FolderInfo? f = info; f != null; f = f.next) {
            if (f.full_name != null && f.full_name != "") {
                into.add (f.full_name);
            }
            collect_folders (f.child, into);
        }
    }

    public async void set_label (string id, string label, bool on) throws Error {
        string uid;
        var info = locate (id, out uid).get_message_info (uid);
        if (info == null) {
            throw new Marble.ToolError.FAILED ("That message was not found.");
        }
        info.set_user_flag (label, on);
    }

    public async void set_read (string id, bool read) throws Error {
        string uid;
        var info = locate (id, out uid).get_message_info (uid);
        if (info == null) {
            throw new Marble.ToolError.FAILED ("That message was not found.");
        }
        info.set_flags (Camel.MessageFlags.SEEN, read ? ~0 : 0);
    }

    // Returns the full name of the folder it was in. Never deletes: a folder that is the trash of the account is refused.
    public async string move_to_folder (string id, string folder_name) throws Error {
        string uid;
        var source = locate (id, out uid);
        var info = source.get_message_info (uid);
        if (info == null) {
            throw new Marble.ToolError.FAILED ("That message was not found.");
        }

        var store = source.parent_store;
        Camel.Folder? target = null;
        try {
            target = yield store.get_folder (folder_name, Camel.StoreGetFolderFlags.NONE, GLib.Priority.DEFAULT, null);
        } catch (Error e) {
            throw new Marble.ToolError.FAILED ("There is no folder called \"%s\".".printf (folder_name));
        }
        if (target == null || target == source) {
            throw new Marble.ToolError.FAILED ("The message is already there, or the folder does not exist.");
        }
        Camel.Folder? trash = null;
        try {
            trash = yield store.get_trash_folder (GLib.Priority.DEFAULT);
        } catch (Error e) {
            // The store has no trash folder to compare with
        }
        if (trash != null && target == trash) {
            throw new Marble.ToolError.FAILED ("Deleting is something only the person does.");
        }

        var mid = info.message_id;
        var uids = new GenericArray<string> ();
        uids.add (uid);
        GenericArray<weak string>? transferred = null;
        if (!yield source.transfer_messages_to (uids, target, true, GLib.Priority.DEFAULT, null, out transferred)) {
            throw new Marble.ToolError.FAILED ("The message was not moved.");
        }
        // The folder that is open no longer lists it, so taking the move back goes through where it is now. Not every store
        // says which uid the copy got: then it is found by its message id.
        string? new_uid = transferred != null && transferred.length > 0 ? transferred[0] : null;
        if (new_uid == null) {
            var there = target.dup_uids ();
            for (int i = 0; i < there.length && new_uid == null; i++) {
                var candidate = target.get_message_info (there[i]);
                if (candidate != null && candidate.message_id == mid && candidate.subject == info.subject) {
                    new_uid = there[i];
                }
            }
        }
        if (new_uid != null) {
            moved_to[id] = new Place (target, new_uid);
        }
        return source.full_name;
    }

    // The folder and uid a message is at now: where the person's open folder has it, or where a tool moved it to
    private Camel.Folder locate (string id, out string uid) throws Error {
        if (moved_to.has_key (id)) {
            uid = moved_to[id].uid;
            return moved_to[id].folder;
        }
        string service_uid;
        split_id (id, out service_uid, out uid);
        return folder_of (service_uid);
    }
}
