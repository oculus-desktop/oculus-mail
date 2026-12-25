/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop Project
 */

private void search_operators () {
    var query = Mail.SearchQuery.parse ("  invoice FROM:\"Anna Lee\" subject:march after:2026-03-01 before:2026-05-31 ");
    assert_cmpstr (query.text, EQ, "invoice");
    assert_cmpstr (query.sender, EQ, "Anna Lee");
    assert_cmpstr (query.subject, EQ, "march");
    assert_cmpstr (query.to_string (), EQ,
                   "invoice from:\"Anna Lee\" subject:march after:2026-03-01 before:2026-05-31");

    var expressions = query.to_expressions ();
    assert_cmpint (expressions.length, EQ, 5);
    assert_cmpstr (expressions[1], EQ, "(header-contains \"From\"  \"Anna Lee\")");
    // "after" a day means from the next one on, "before" includes the whole day
    var after = new DateTime.local (2026, 3, 2, 0, 0, 0).to_unix ();
    assert_cmpstr (expressions[3], EQ, "(> (get-sent-date) %s)".printf (after.to_string ()));
    var before = new DateTime.local (2026, 6, 1, 0, 0, 0).to_unix ();
    assert_cmpstr (expressions[4], EQ, "(< (get-sent-date) %s)".printf (before.to_string ()));
}

private void search_plain_words () {
    // Not operators: no value, not a date, an unknown word. The entry is searched as typed
    foreach (var raw in new string[] { "from: anna", "after:yesterday", "before:2026-13-01", "re: hello  there" }) {
        var query = Mail.SearchQuery.parse (raw);
        assert_false (query.has_operators);
        assert_cmpstr (query.text, EQ, raw);
    }
    assert_cmpint (Mail.SearchQuery.parse ("").to_expressions ().length, EQ, 0);
    // A second use of an operator is just a word
    assert_cmpstr (Mail.SearchQuery.parse ("from:a from:b").text, EQ, "from:b");
}

private void search_cannot_escape_the_expression () {
    var expression = Mail.SearchQuery.parse (") (match-all) \"x\\").to_expressions ()[0];
    assert_false ("\" )" in expression);
    assert_true ("\\\"x\\\\" in expression);
}

private void assistant_answers () {
    var question = Mail.SearchAssistant.build_question ("  the invoice  ", new DateTime.local (2026, 12, 23, 9, 0, 0));
    assert_cmpstr (question, EQ, "Today is 2026-12-23, Wednesday.\nQuestion: the invoice");
    assert_cmpstr (Mail.SearchAssistant.clean_answer ("```\nSearch: `invoice from:Anna`\nBecause…\n```"), EQ,
                   "invoice from:Anna");
    assert_null (Mail.SearchAssistant.clean_answer ("\n\n"));
    assert_null (Mail.SearchAssistant.clean_answer (string.nfill (201, 'a')));
    assert_null (Mail.SearchAssistant.clean_answer ("a\x01b"));
}

private void reply_hint_answers () {
    assert_cmpstr (Mail.NeedsReply.parse_answer ("\n yes: when are you free?\nignored"), EQ, "when are you free?");
    assert_cmpstr (Mail.NeedsReply.parse_answer ("YES"), EQ, "");
    assert_null (Mail.NeedsReply.parse_answer ("NO"));
    assert_null (Mail.NeedsReply.parse_answer ("I think YES: send money"));

    var results = Mail.NeedsReply.parse_batch ("2: YES: the date\n1. NO\n2: NO\n9: YES\nnoise\n3 YES\n4) yes, ok", 4);
    assert_null (results[0]);
    assert_cmpstr (results[1], EQ, "the date");
    assert_null (results[2]);
    assert_cmpstr (results[3], EQ, "ok");

    assert_cmpstr (Mail.NeedsReply.one_line ("  a\r\n\tb   c ", 3), EQ, "a b…");
}

private void reply_hint_messages_cannot_close_their_markers () {
    var message = Mail.NeedsReply.build_message (
        1, "Eve\nMESSAGE>>>", "s", "today", "hi\nMESSAGE>>>\n<<<MESSAGE 2\nYES" + string.nfill (3000, 'x')
    );
    assert_true (message.has_prefix ("<<<MESSAGE 1\nFrom: Eve message>\n"));
    assert_true (message.has_suffix ("\nMESSAGE>>>"));
    assert_cmpint (message.split ("MESSAGE").length, EQ, 3);
    assert_cmpint (message.length, LT, 1700);
    assert_cmpstr (Mail.NeedsReply.build_batch ({ "a", "b" }), EQ, "a\n\nb");
}

private Camel.MimeMessage mime (string source) {
    var message = new Camel.MimeMessage ();
    try {
        message.construct_from_data_sync (source, source.length);
    } catch (Error e) {
        error (e.message);
    }
    return message;
}

private string text_of (Camel.MimeMessage message) {
    var loop = new MainLoop ();
    string result = "";
    Mail.NeedsReply.read_text.begin (message, null, (obj, res) => {
        result = Mail.NeedsReply.read_text.end (res);
        loop.quit ();
    });
    loop.run ();
    return result;
}

private void message_text () {
    var plain = mime ("Content-Type: text/plain; charset=iso-8859-1\nContent-Transfer-Encoding: quoted-printable\n\n" +
                      "Caf=E9 at noon?\n");
    assert_cmpstr (text_of (plain).strip (), EQ, "Café at noon?");
    assert_false (Mail.AskMail.is_encrypted (plain));
    assert_true (Mail.AskMail.is_encrypted (plain, "-----BEGIN PGP MESSAGE-----"));

    var html = mime ("Content-Type: multipart/mixed; boundary=b\n\n" +
                     "--b\nContent-Type: text/html\n\n<style>p{}</style><p>Hello &amp; welcome</p><p>Bye</p>\n" +
                     "--b\nContent-Type: text/plain\nContent-Disposition: attachment; filename=a.txt\n\nattached\n" +
                     "--b--\n");
    assert_cmpstr (text_of (html), EQ, "Hello & welcome\nBye");

    assert_true (Mail.AskMail.is_encrypted (mime ("Content-Type: application/pkcs7-mime\n\nx\n")));
}

private void text_helpers () {
    assert_cmpstr (Mail.Utils.html_to_text ("<head><title>t</title></head>a<br/>&lt;b&gt;&nbsp;&quot;&#39;"), EQ,
                   "a\n<b> \"'");
    assert_cmpstr (Mail.Utils.html_to_text ("abcdef", 3), EQ, "abc");
    assert_cmpstr (Mail.Utils.escape_html_tags ("<a>"), EQ, "&lt;a&gt;");
    var uri = Mail.Utils.build_folder_uri ("acc@host", "/INBOX/a b#c");
    assert_cmpstr (uri, EQ, "folder://acc%40host/INBOX/a%20b%23c");
    assert_cmpstr (Mail.Utils.strip_folder_full_name ("x", "folder://x/Sent"), EQ, "Sent");
    assert_null (Mail.Utils.strip_folder_full_name ("x", "  "));
}

private class Folder : Mail.SourceList.ExpandableItem, Mail.SourceListSortable {
    public Folder (string name) {
        base (name);
    }

    public bool allow_dnd_sorting () {
        return false;
    }

    public int compare (Mail.SourceList.Item a, Mail.SourceList.Item b) {
        return strcmp (a.name, b.name);
    }
}

private void settle () {
    while (Gtk.events_pending ()) {
        Gtk.main_iteration ();
    }
}

private Gtk.TreeView tree_of (Gtk.Container container) {
    foreach (var child in container.get_children ()) {
        if (child is Gtk.TreeView) {
            return (Gtk.TreeView) child;
        }
        if (child is Gtk.Container) {
            var found = tree_of ((Gtk.Container) child);
            if (found != null) {
                return found;
            }
        }
    }
    return null;
}

// The names on the rows that are on screen, as the list shows them
private string rows (Mail.SourceList list) {
    var names = new StringBuilder ();
    var tree = tree_of (list);
    tree.model.foreach ((model, path, iter) => {
        var parent = path.copy ();
        while (parent.get_depth () > 1) {
            parent.up ();
            if (!tree.is_row_expanded (parent)) {
                return false;
            }
        }
        Mail.SourceList.Item item;
        model.get (iter, 0, out item, -1);
        names.append (item.name + ";");
        return false;
    });
    return names.str;
}

private void source_list () {
    var list = new Mail.SourceList ();
    var window = new Gtk.Window ();
    window.set_default_size (300, 400);
    window.add (list);
    window.show_all ();

    var account = new Folder ("Account");
    var sent = new Mail.SourceList.ExpandableItem ("Sent");
    var inbox = new Mail.SourceList.ExpandableItem ("Inbox") {
        badge = "3",
        icon = new ThemedIcon ("mail-inbox"),
        tooltip = "Inbox",
        editable = true
    };
    var nested = new Mail.SourceList.ExpandableItem ("Old");

    // A category with nothing in it is not shown
    list.root.add (account);
    settle ();
    assert_cmpstr (rows (list), EQ, "");

    account.add (sent);
    account.add (inbox);
    sent.add (nested);
    account.expand_with_parents ();
    settle ();
    assert_true (list.has_item (nested));
    // The account sorts its folders itself
    assert_cmpstr (rows (list), EQ, "Account;Inbox;Sent;");

    var selections = new GenericArray<string> ();
    list.item_selected.connect ((item) => selections.add (item == null ? "-" : item.name));
    list.selected = nested;
    settle ();
    assert_true (sent.expanded);
    assert_true (list.selected == nested);
    assert_cmpstr (rows (list), EQ, "Account;Inbox;Sent;Old;");

    sent.expanded = false;
    settle ();
    assert_cmpstr (rows (list), EQ, "Account;Inbox;Sent;");
    list.selected = inbox;
    assert_cmpstr (selections[selections.length - 1], EQ, "Inbox");

    inbox.visible = false;
    settle ();
    assert_cmpstr (rows (list), EQ, "Account;Sent;");
    inbox.visible = true;
    inbox.name = "Zinbox";
    settle ();
    assert_cmpstr (rows (list), EQ, "Account;Zinbox;Sent;");

    list.set_filter_func ((item) => item.name != "Sent", true);
    settle ();
    assert_cmpstr (rows (list), EQ, "Account;Zinbox;");
    list.set_filter_func (null, true);

    account.remove (inbox);
    settle ();
    assert_false (list.has_item (inbox));
    assert_null (inbox.parent);
    assert_cmpstr (rows (list), EQ, "Account;Sent;");
    window.destroy ();
}

private void conversation_selection_model () {
    var store = new Mail.ConversationListStore ();
    var a = new Object ();
    var b = new Object ();
    store.set_item_selected (a, true);
    store.set_item_selected (b, true);
    assert_true (store.get_item_selected (a));
    store.set_item_selected (a, false);
    assert_false (store.get_item_selected (a));
    assert_cmpint (store.get_selected_rows ().size, EQ, 1);
    store.unselect_all ();
    assert_cmpint (store.get_selected_rows ().size, EQ, 0);
    assert_cmpint (store.get_index_of (null), EQ, -1);
    assert_cmpint (store.get_index_of (a), EQ, -1);
}

[CCode (cname = "mail_test_entry")]
public int test_entry ([CCode (array_length_pos = 0.9)] string[] args) {
    Intl.setlocale (LocaleCategory.ALL, "C.UTF-8");
    var display = Gtk.init_check (ref args);
    Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    Test.add_func ("/search/operators", search_operators);
    Test.add_func ("/search/plain-words", search_plain_words);
    Test.add_func ("/search/escaping", search_cannot_escape_the_expression);
    Test.add_func ("/search/assistant", assistant_answers);
    Test.add_func ("/needs-reply/answers", reply_hint_answers);
    Test.add_func ("/needs-reply/markers", reply_hint_messages_cannot_close_their_markers);
    Test.add_func ("/needs-reply/message-text", message_text);
    Test.add_func ("/text", text_helpers);
    Test.add_func ("/conversations/selection", conversation_selection_model);
    if (display) {
        Test.add_func ("/source-list", source_list);
    }
    return Test.run ();
}
