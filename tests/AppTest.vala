/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop Project
 */

// The whole program, on a private session bus with its own source registry and a fake IMAP server on 127.0.0.1.
// Nothing of the person running the tests is read or written.

private string root;
private string data_dir;
private int port_one;
private int port_two;
private Subprocess imap;
private Subprocess models;
private Mail.Application app;
// Never stopped: libdbus, under the address book, ends the process when its bus goes away. GTestDBus's watcher stops
// the daemon once this program is gone
private TestDBus bus;

private void settle (uint milliseconds = 50) {
    var loop = new MainLoop ();
    Timeout.add (milliseconds, () => {
        loop.quit ();
        return Source.REMOVE;
    });
    loop.run ();
}

private delegate bool Condition ();

private void wait_for (string what, Condition condition, uint seconds = 15) {
    var end = get_monotonic_time () + seconds * 1000000;
    while (!condition ()) {
        if (get_monotonic_time () > end) {
            dump ();
            error ("Timed out waiting for %s", what);
        }
        settle (20);
    }
}

private void collect (Gtk.Widget widget, Type type, GenericArray<Gtk.Widget> into) {
    if (widget.get_type ().is_a (type)) {
        into.add (widget);
    }
    for (var child = widget.get_first_child (); child != null; child = child.get_next_sibling ()) {
        collect (child, type, into);
    }
}

private GenericArray<Gtk.Widget> all (Gtk.Widget from, Type type) {
    var found = new GenericArray<Gtk.Widget> ();
    collect (from, type, found);
    return found;
}

private string texts (Gtk.Widget from) {
    var builder = new StringBuilder ();
    var labels = all (from, typeof (Gtk.Label));
    for (int i = 0; i < labels.length; i++) {
        if (labels[i].visible) {
            builder.append (((Gtk.Label) labels[i]).label).append ("|");
        }
    }
    var views = all (from, typeof (Gtk.TextView));
    for (int i = 0; i < views.length; i++) {
        builder.append (((Gtk.TextView) views[i]).buffer.text).append ("|");
    }
    return builder.str;
}

private void dump () {
    foreach (unowned var widget in Gtk.Window.list_toplevels ()) {
        var window = (Gtk.Window) widget;
        if (window.visible) {
            printerr ("window %s: %s\n", window.get_type ().name (), texts (window));
        }
    }
    if (app != null && app.get_windows ().length () > 0) {
        foreach (var window in app.get_windows ()) {
            if (!(window is Mail.MainWindow)) {
                continue;
            }
            var store = conversation_box ().model;
            for (uint i = 0; i < store.get_n_items (); i++) {
                var item = (Mail.ConversationItemModel) store.get_item (i);
                if (item == null) {
                    continue;
                }
                printerr ("conversation %s unread=%s flagged=%s\n", item.subject, item.unread.to_string (), item.flagged.to_string ());
            }
        }
    }
    try {
        string log;
        FileUtils.get_contents (Path.build_filename (root, "imap.log"), out log);
        printerr ("%s\n", log);
    } catch (Error e) {
        printerr ("%s\n", e.message);
    }
}

private void put_file (string path, string contents) {
    try {
        DirUtils.create_with_parents (Path.get_dirname (path), 0700);
        FileUtils.set_contents (path, contents);
    } catch (Error e) {
        error (e.message);
    }
}

private void write_source (string uid, string body) {
    put_file (Path.build_filename (root, "config", "evolution", "sources", uid + ".source"), body);
}

private void write_account (string name, string address, int port) {
    write_source ("account-" + name, """[Data Source]
DisplayName=%s
Enabled=true
Parent=

[Mail Account]
BackendName=imapx
IdentityUid=identity-%s
ArchiveFolder=folder://account-%s/Archive

[Authentication]
Host=127.0.0.1
Port=%d
User=tester
Method=none

[Security]
Method=none

[Refresh]
Enabled=false

[Offline]
StaySynchronized=false

[Imapx Backend]
UseIdle=false
CheckAll=false
UseRealTrashPath=true
RealTrashPath=Trash
UseRealJunkPath=true
RealJunkPath=Junk
""".printf (address, name, name, port));
    write_source ("identity-" + name, """[Data Source]
DisplayName=%s
Enabled=true
Parent=

[Mail Identity]
Address=%s
Name=Test Person
SignatureUid=none

[Mail Submission]
TransportUid=transport-%s
SentFolder=folder://account-%s/Sent

[Mail Composition]
DraftsFolder=folder://account-%s/Drafts
""".printf (name, address, name, name, name));
    write_source ("transport-" + name, """[Data Source]
DisplayName=%s
Enabled=true
Parent=

[Mail Transport]
BackendName=sendmail

[Sendmail Backend]
UseCustomBinary=true
CustomBinary=%s
""".printf (name, Path.build_filename (root, "sendmail")));
}

// What editing an account in Online Accounts used to leave behind: identities that no account points to, still
// enabled, with the old way of sending. Several, as the order the registry lists sources in is not fixed.
private void write_orphaned_identities (string address) {
    for (int i = 0; i < 8; i++) {
        write_source ("orphan-identity-%s-%d".printf (address, i), """[Data Source]
DisplayName=%s
Enabled=true
Parent=

[Mail Identity]
Address=%s
Name=Old Name
SignatureUid=none

[Mail Submission]
TransportUid=orphan-transport
""".printf (address, address));
    }
    write_source ("orphan-transport", """[Data Source]
DisplayName=Old server
Enabled=true
Parent=

[Mail Transport]
BackendName=sendmail

[Sendmail Backend]
UseCustomBinary=true
CustomBinary=%s
""".printf (Path.build_filename (root, "old-sendmail")));
}

private bool prepare () {
    data_dir = Environment.get_variable ("MAIL_TEST_DATA") ?? "tests";
    var registry_service = "/usr/share/dbus-1/services/org.gnome.evolution.dataserver.Sources5.service";
    if (Environment.find_program_in_path ("python3") == null || !FileUtils.test (registry_service, FileTest.EXISTS)) {
        return false;
    }

    // Started again by a scenario: what the first run left is used as it is, and its servers are still running
    var again = Environment.get_variable ("MAIL_TEST_RESTART");
    if (again != null) {
        root = again;
        return true;
    }

    try {
        root = DirUtils.make_tmp ("mail-app-test-XXXXXX");
        foreach (var name in new string[] { "home", "config", "data", "cache", "run", "services" }) {
            DirUtils.create (Path.build_filename (root, name), 0700);
        }
        Environment.set_variable ("HOME", Path.build_filename (root, "home"), true);
        Environment.set_variable ("XDG_CONFIG_HOME", Path.build_filename (root, "config"), true);
        Environment.set_variable ("XDG_DATA_HOME", Path.build_filename (root, "data"), true);
        Environment.set_variable ("XDG_CACHE_HOME", Path.build_filename (root, "cache"), true);
        Environment.set_variable ("XDG_RUNTIME_DIR", Path.build_filename (root, "run"), true);
        Environment.set_variable ("GIO_USE_NETWORK_MONITOR", "base", true);
        Environment.set_variable ("GIO_USE_PROXY_RESOLVER", "dummy", true);
        Environment.set_variable ("GIO_USE_VFS", "local", true);
        Environment.set_variable ("OCULUS_MODELS_SOCKET", Path.build_filename (root, "run", "models.sock"), true);
        Environment.set_variable ("OCULUS_AI_POLICY_DIR", Path.build_filename (root, "policy"), true);
        // The AI Inbox behaves as on mains power, whatever runs the tests
        Environment.set_variable ("OCULUS_MODELS_POWER", "ac", true);

        put_file (Path.build_filename (root, "sendmail"), "#!/bin/sh\necho \"$@\" >> '%s/sent.args'\ncat >> '%s/sent.mail'\n".printf (root, root));
        FileUtils.chmod (Path.build_filename (root, "sendmail"), 0700);

        var port_file = Path.build_filename (root, "ports");
        imap = new Subprocess (SubprocessFlags.NONE, "python3", Path.build_filename (data_dir, "fake-imap.py"),
                               port_file, Path.build_filename (root, "imap.log"));
        for (int i = 0; i < 500 && !FileUtils.test (port_file, FileTest.EXISTS); i++) {
            Thread.usleep (20000);
        }
        string ports;
        FileUtils.get_contents (port_file, out ports);
        port_one = int.parse (ports.split (" ")[0]);
        port_two = int.parse (ports.split (" ")[1]);

        var socket = Path.build_filename (root, "run", "models.sock");
        models = new Subprocess (SubprocessFlags.NONE, "python3", Path.build_filename (data_dir, "fake-models.py"),
                                 socket, Path.build_filename (root, "models.log"));
        for (int i = 0; i < 500 && !FileUtils.test (socket, FileTest.EXISTS); i++) {
            Thread.usleep (20000);
        }

        write_account ("one", "me@example.com", port_one);
        write_account ("two", "work@example.net", port_two);
        put_file (Path.build_filename (root, "old-sendmail"), "#!/bin/sh\necho \"$@\" >> '%s/orphan.args'\ncat >/dev/null\n".printf (root));
        FileUtils.chmod (Path.build_filename (root, "old-sendmail"), 0700);
        write_orphaned_identities ("me@example.com");
        write_orphaned_identities ("work@example.net");

        foreach (var path in new string[] { registry_service,
                 "/usr/share/dbus-1/services/org.gnome.evolution.dataserver.AddressBook10.service" }) {
            string service;
            FileUtils.get_contents (path, out service);
            put_file (Path.build_filename (root, "services", Path.get_basename (path)), service);
        }
    } catch (Error e) {
        error (e.message);
    }
    return true;
}

private void remove_tree (File file) {
    try {
        if (file.query_file_type (FileQueryInfoFlags.NOFOLLOW_SYMLINKS) == FileType.DIRECTORY) {
            var children = file.enumerate_children ("standard::name", FileQueryInfoFlags.NOFOLLOW_SYMLINKS);
            FileInfo info;
            while ((info = children.next_file ()) != null) {
                remove_tree (file.get_child (info.get_name ()));
            }
        }
        file.delete ();
    } catch (Error e) {
        debug (e.message);
    }
}

private Mail.MainWindow? main_window () {
    foreach (var window in app.get_windows ()) {
        if (window is Mail.MainWindow) {
            return (Mail.MainWindow) window;
        }
    }
    return null;
}

// ---- a second start, with a server that takes long to answer ----

private const int SLOW_SECONDS = 5;

private void restart_with_a_slow_server () {
    var slow = Path.build_filename (root, "imap.log.slow");
    try {
        FileUtils.set_contents (slow, SLOW_SECONDS.to_string ());
        var launcher = new SubprocessLauncher (SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_MERGE);
        launcher.setenv ("MAIL_TEST_RESTART", root, true);
        var child = launcher.spawnv ({ FileUtils.read_link ("/proc/self/exe") });
        string output;
        child.communicate_utf8 (null, null, out output, null);
        if (!child.get_successful ()) {
            printerr ("%s\n", output);
        }
        assert_true (child.get_successful ());
    } catch (Error e) {
        error (e.message);
    }
    FileUtils.remove (slow);
}

// Everything here has to be quicker than one reply from the server
private void saved_mail_before_the_server () {
    var started = get_monotonic_time ();
    var last = started;
    int64 longest = 0;
    var ticks = Timeout.add (50, () => {
        var now = get_monotonic_time ();
        longest = int64.max (longest, now - last);
        last = now;
        return Source.CONTINUE;
    });

    wait_for ("the saved folders", () => folder ("me@example.com", "Drafts") != null, SLOW_SECONDS - 1);
    open_folder ("me@example.com", "Inbox", "Quarterly report;");
    open_conversation ("Quarterly report");
    wait_for ("the saved message", () => {
        var found = messages ();
        return ((Mail.MessageListItem) found[found.length - 1]).mime_message != null;
    }, SLOW_SECONDS - 1);
    assert_cmpint ((int) (get_monotonic_time () - started), LT, SLOW_SECONDS * 1000000);
    Source.remove (ticks);
    // The window never froze
    assert_cmpint ((int) longest, LT, 1000000);
}

// ---- looking at and driving the window ----

private string slurp (string name) {
    string contents = "";
    try {
        FileUtils.get_contents (Path.build_filename (root, name), out contents);
    } catch (Error e) {
        debug (e.message);
    }
    return contents;
}

private bool logged (string pattern) {
    return Regex.match_simple (pattern, slurp ("imap.log"), RegexCompileFlags.MULTILINE);
}

private Gtk.Widget first (Gtk.Widget from, Type type) {
    var found = all (from, type);
    assert_cmpint (found.length, GT, 0);
    return found[0];
}

private Gtk.Window? window_of (Type type) {
    foreach (unowned var widget in Gtk.Window.list_toplevels ()) {
        var window = (Gtk.Window) widget;
        if (window.get_type ().is_a (type) && window.visible) {
            return window;
        }
    }
    return null;
}

private Gtk.Window wait_window (Type type) {
    wait_for ("a %s".printf (type.name ()), () => window_of (type) != null);
    return window_of (type);
}

private Gtk.Window? dialog_saying (string text) {
    foreach (unowned var widget in Gtk.Window.list_toplevels ()) {
        var window = (Gtk.Window) widget;
        if (window is Gtk.Dialog && window.visible && text in texts (window)) {
            return window;
        }
    }
    return null;
}

private Gtk.Dialog wait_dialog (string text) {
    wait_for ("a dialog saying %s".printf (text), () => dialog_saying (text) != null);
    return (Gtk.Dialog) dialog_saying (text);
}

private Gtk.Button? button_labelled (Gtk.Widget from, string label) {
    var buttons = all (from, typeof (Gtk.Button));
    for (int i = 0; i < buttons.length; i++) {
        var button = (Gtk.Button) buttons[i];
        if (button.label == label || label + "|" in texts (button)) {
            return button;
        }
    }
    return null;
}

private void press (Gtk.Widget from, string label) {
    var button = button_labelled (from, label);
    assert_nonnull (button);
    button.clicked ();
    settle ();
}

private Marble.SourceList source_list () {
    return (Marble.SourceList) first (main_window (), typeof (Marble.SourceList));
}

private Marble.SourceList.Item? find_item (Marble.SourceList.ExpandableItem under, string name) {
    foreach (var child in under.children) {
        if (child.name == name) {
            return child;
        }
        if (child is Marble.SourceList.ExpandableItem) {
            var found = find_item ((Marble.SourceList.ExpandableItem) child, name);
            if (found != null) {
                return found;
            }
        }
    }
    return null;
}

private Marble.SourceList.ExpandableItem top_item (string name) {
    foreach (var child in source_list ().root.children) {
        if (child.name == name) {
            return (Marble.SourceList.ExpandableItem) child;
        }
    }
    return null;
}

private Marble.SourceList.Item? folder (string account, string name) {
    var item = top_item (account);
    return item == null ? null : find_item (item, name);
}

private Gtk.SingleSelection conversation_box () {
    var list = first (main_window (), typeof (Mail.ConversationList));
    var view = (Gtk.ListView) first (list, typeof (Gtk.ListView));
    return (Gtk.SingleSelection) view.model;
}

private string subjects () {
    var store = conversation_box ().model;
    var names = new StringBuilder ();
    for (uint i = 0; i < store.get_n_items (); i++) {
        // Conversations that are filtered out have no item
        var item = (Mail.ConversationItemModel) store.get_item (i);
        if (item != null) {
            names.append (item.subject).append (";");
        }
    }
    return names.str;
}

private Mail.ConversationItemModel? conversation (string subject, out int index = null) {
    var store = conversation_box ().model;
    for (uint i = 0; i < store.get_n_items (); i++) {
        var item = (Mail.ConversationItemModel) store.get_item (i);
        if (item != null && item.subject == subject) {
            index = (int) i;
            return item;
        }
    }
    index = -1;
    return null;
}

private void open_folder (string account, string name, string expected) {
    wait_for ("the folder " + name, () => folder (account, name) != null);
    source_list ().selected = null;
    source_list ().selected = folder (account, name);
    var list = (Mail.ConversationList) first (main_window (), typeof (Mail.ConversationList));
    wait_for ("the folder to open", () => list.open_folders ().size > 0);
    // A folder that was never read is empty until its messages are fetched
    act (Mail.MainWindow.ACTION_REFRESH);
    wait_for ("the conversations of " + name, () => expected in subjects ());
}

private GenericArray<Gtk.Widget> messages () {
    return all (main_window (), typeof (Mail.MessageListItem));
}

private void open_conversation (string subject) {
    int index;
    wait_for ("the conversation " + subject, () => conversation (subject) != null);
    conversation (subject, out index);
    conversation_box ().selected = index;
    wait_for ("the messages of " + subject, () => {
        var found = messages ();
        return found.length > 0 && ((Mail.MessageListItem) found[found.length - 1]).loaded;
    });
}

private bool enabled (string action) {
    return ((SimpleAction) main_window ().lookup_action (action)).enabled;
}

private void act (string action, Variant? parameter = null) {
    assert_true (enabled (action));
    ((ActionGroup) main_window ()).activate_action (action, parameter);
}

private Gtk.Entry entry_with_placeholder (Gtk.Widget from, string placeholder) {
    var entries = all (from, typeof (Gtk.Entry));
    for (int i = 0; i < entries.length; i++) {
        if (((Gtk.Entry) entries[i]).placeholder_text == placeholder) {
            return (Gtk.Entry) entries[i];
        }
    }
    assert_not_reached ();
}

private Gtk.SearchEntry search_box () {
    var list = first (main_window (), typeof (Mail.ConversationList));
    return (Gtk.SearchEntry) first (list, typeof (Gtk.SearchEntry));
}

// ---- scenarios ----

private void accounts_and_folders () {
    var session = Mail.Backend.Session.get_default ();
    wait_for ("the session", () => main_window ().is_session_started, 90);
    assert_cmpint (session.get_accounts ().size, EQ, 2);
    assert_true (enabled (Mail.MainWindow.ACTION_COMPOSE_MESSAGE));

    wait_for ("the folders", () => folder ("me@example.com", "Old") != null && folder ("work@example.net", "Inbox") != null);
    foreach (var account in new string[] { "me@example.com", "work@example.net" }) {
        int inboxes = 0;
        foreach (var child in top_item (account).children) {
            inboxes += child.name == "Inbox" ? 1 : 0;
        }
        assert_cmpint (inboxes, EQ, 1);
    }
    var all_mailboxes = top_item ("All Mailboxes");
    assert_true (all_mailboxes.visible);
    var inbox = (Mail.FolderItemModel) folder ("me@example.com", "Inbox");
    assert_cmpint (inbox.pos, EQ, 1);
    assert_true (inbox.is_special_folder);
    assert_false (inbox.editable);
    var projects = (Mail.FolderItemModel) folder ("me@example.com", "Projects");
    assert_false (projects.is_special_folder);
    assert_true (projects.editable);
    wait_for ("the folders from the server", () => find_item (projects, "Old") != null);
    assert_cmpint (((Mail.FolderItemModel) folder ("me@example.com", "Archive")).pos, EQ, 5);
    assert_cmpint (((Mail.FolderItemModel) folder ("me@example.com", "Trash")).pos, EQ, 6);

    var own = session.get_own_addresses ();
    assert_true ("me@example.com" in own);
    assert_true ("work@example.net" in own);
}

private int files_below (File directory) {
    int found = 0;
    try {
        var children = directory.enumerate_children ("standard::name,standard::type", FileQueryInfoFlags.NONE);
        FileInfo info;
        while ((info = children.next_file ()) != null) {
            var child = directory.get_child (info.get_name ());
            found += info.get_file_type () == FileType.DIRECTORY ? files_below (child) : 1;
        }
    } catch (Error e) {
        debug (e.message);
    }
    return found;
}

private void inbox_is_kept () {
    var cache = File.new_for_path (Path.build_filename (root, "cache", "evolution", "mail", "account-one", "folders", "INBOX", "cur"));
    // Every message of the Inbox, also those nobody has opened
    wait_for ("the messages to be downloaded", () => files_below (cache) >= 4);
}

// Newsletters and much of what Outlook sends style the page to fill the window it is shown in
private void pages_that_fill_the_window () {
    var content = "<div style=\"height:600px\">tall</div>";
    string[] pages = {
        "<html><body>" + content + "</body></html>",
        "<html style=\"height:100%\"><body style=\"height:100%;margin:0\">" + content + "</body></html>",
        "<html><head><style>html,body{height:100% !important}</style></head><body><table height=\"100%\"><tr><td>" + content + "</td></tr></table></body></html>",
        "<html style=\"height:100%\"><body style=\"height:100%\"><div style=\"height:100%;overflow:auto\">" + content + "</div></body></html>",
        "<html><body style=\"height:100%;overflow:hidden\">" + content + "</body></html>",
        "<html><body><div style=\"position:absolute;top:0\">" + content + "</div></body></html>"
    };
    for (int i = 0; i < pages.length; i++) {
        var view = new Mail.WebView () {
            bind_height_to_page_height = true,
            vexpand = false,
            valign = Gtk.Align.START
        };
        var window = new Gtk.Window () {
            child = view,
            default_width = 500,
            default_height = 300
        };
        window.present ();
        view.load_html (pages[i]);
        settle (1500);
        assert_cmpint (view.height_request, GE, 600);
        // And not ever growing
        assert_cmpint (view.height_request, LT, 700);
        window.destroy ();
    }
}

private void folders_when_the_server_cannot_list_them () {
    var refuse = Path.build_filename (root, "imap.log.nolist");
    try {
        FileUtils.set_contents (refuse, "");
    } catch (FileError e) {
        error (e.message);
    }

    Mail.Backend.Account? account = null;
    foreach (var candidate in Mail.Backend.Session.get_default ().get_accounts ()) {
        if (candidate.service.display_name == "me@example.com") {
            account = candidate;
        }
    }
    assert_true (account.is_connected);
    var item = new Mail.AccountItemModel (account);
    // What was saved is there at once, and stays when the server then refuses to list anything
    item.load ();
    assert_nonnull (item.get_folder_item ("Projects"));
    settle (500);
    assert_nonnull (item.get_folder_item ("Projects"));
    FileUtils.remove (refuse);
}

private void conversations_of_a_folder () {
    open_folder ("me@example.com", "Inbox", "Newsletter;");
    // Newest first, and the reply is threaded with what it answers
    assert_cmpstr (subjects (), EQ, "Newsletter;Quarterly report;Lunch on Friday;");
    var lunch = conversation ("Lunch on Friday");
    assert_cmpint ((int) lunch.num_messages, EQ, 2);
    assert_true (lunch.unread);
    assert_false (lunch.flagged);
    assert_true ("Anna Lee" in lunch.from);
    assert_true (conversation ("Quarterly report").flagged);
    assert_false (conversation ("Newsletter").unread);

    var saved = new GLib.Settings ("com.oculusdesktop.mail");
    string account, name;
    saved.get ("selected-folder", "(ss)", out account, out name);
    assert_cmpstr (account, EQ, "account-one");
    assert_cmpstr (name, EQ, "INBOX");
    assert_false (enabled (Mail.MainWindow.ACTION_REPLY));
}

private void filters_and_search () {
    var settings = new GLib.Settings ("com.oculusdesktop.mail");
    settings.set_boolean ("hide-read-conversations", true);
    wait_for ("only unread", () => subjects () == "Quarterly report;Re: Lunch on Friday;");
    settings.set_boolean ("hide-unstarred-conversations", true);
    wait_for ("only unread and starred", () => subjects () == "Quarterly report;");
    settings.set_boolean ("hide-read-conversations", false);
    settings.set_boolean ("hide-unstarred-conversations", false);
    wait_for ("everything", () => subjects ().split (";").length == 4);

    var search = search_box ();
    search.text = "subject:quarterly";
    wait_for ("the search", () => subjects () == "Quarterly report;");
    search.text = "from:news@example.org";
    wait_for ("the search by sender", () => subjects () == "Newsletter;");
    search.text = "";
    wait_for ("everything again", () => subjects ().split (";").length == 4);
}

private void reading_and_marking () {
    open_conversation ("Lunch on Friday");
    var found = messages ();
    assert_cmpint (found.length, EQ, 2);
    var older = (Mail.MessageListItem) found[0];
    var newest = (Mail.MessageListItem) found[1];
    assert_cmpstr (older.message_info.subject, EQ, "Lunch on Friday");
    assert_false (older.expanded);
    assert_true (newest.expanded);
    assert_true ("dan@example.com" in texts (newest));
    assert_true (enabled (Mail.MainWindow.ACTION_REPLY));
    assert_true (enabled (Mail.MainWindow.ACTION_ARCHIVE));

    var text = "";
    newest.get_text_for_model.begin ((obj, res) => text = newest.get_text_for_model.end (res));
    wait_for ("the text", () => text != "");
    assert_true (text.has_prefix ("From: Bob <bob@example.com>\n"));
    assert_true ("I can come too." in text);
    older.expanded = true;
    wait_for ("the older message", () => older.loaded);

    act (Mail.MainWindow.ACTION_MARK_READ);
    wait_for ("read", () => !conversation ("Lunch on Friday").unread);
    assert_false (enabled (Mail.MainWindow.ACTION_MARK_READ));
    act (Mail.MainWindow.ACTION_MARK_UNREAD);
    wait_for ("unread", () => conversation ("Lunch on Friday").unread);
    act (Mail.MainWindow.ACTION_MARK_STAR);
    wait_for ("starred", () => conversation ("Lunch on Friday").flagged);
    act (Mail.MainWindow.ACTION_MARK_UNSTAR);
    wait_for ("unstarred", () => !conversation ("Lunch on Friday").flagged);

    // The star on one message
    var buttons = all (newest, typeof (Gtk.Button));
    for (int i = 0; i < buttons.length; i++) {
        var button = (Gtk.Button) buttons[i];
        if (button.tooltip_text == "Star message") {
            ((Gtk.Button) buttons[i]).clicked ();
            assert_cmpstr (button.tooltip_text, EQ, "Unstar message");
            assert_true (Camel.MessageFlags.FLAGGED in (int) newest.message_info.flags);
            ((Gtk.Button) buttons[i]).clicked ();
            assert_false (Camel.MessageFlags.FLAGGED in (int) newest.message_info.flags);
        }
    }
    newest.expanded = false;
    assert_false (newest.expanded);
}

// minute sets the order messages delivered together arrived in
private void deliver (string subject, string sender, int minute = 0, int port = 0) {
    try {
        var connection = new SocketClient ().connect_to_host ("127.0.0.1", (uint16) (port == 0 ? port_one : port));
        var input = new DataInputStream (connection.input_stream);
        input.read_line ();
        var message = "From: %s\r\nTo: me@example.com\r\nSubject: %s\r\nDate: 20 Dec 2026 10:%02d:00 +0000\r\nMessage-ID: <%s@test>\r\n\r\nNew.\r\n".printf (sender, subject, minute, Checksum.compute_for_string (ChecksumType.MD5, subject));
        connection.output_stream.write ("t1 APPEND INBOX {%d+}\r\n%s\r\nt2 LOGOUT\r\n".printf (message.length, message).data);
        connection.output_stream.flush ();
        input.read_line ();
        connection.close ();
    } catch (Error e) {
        error (e.message);
    }
}

// A message that arrived today, so it is in the AI Inbox's week whenever the tests run
private void deliver_today (string subject, string sender, string body) {
    try {
        var connection = new SocketClient ().connect_to_host ("127.0.0.1", (uint16) port_one);
        var input = new DataInputStream (connection.input_stream);
        input.read_line ();
        var date = new DateTime.now_utc ().add_minutes (-5).format ("%d %b %Y %H:%M:%S +0000");
        var message = "From: %s\r\nTo: me@example.com\r\nSubject: %s\r\nDate: %s\r\nMessage-ID: <%s@test>\r\n\r\n%s\r\n".printf (
            sender, subject, date, Checksum.compute_for_string (ChecksumType.MD5, subject), body);
        connection.output_stream.write ("t1 APPEND INBOX {%d+}\r\n%s\r\nt2 LOGOUT\r\n".printf (message.length, message).data);
        connection.output_stream.flush ();
        input.read_line ();
        connection.close ();
    } catch (Error e) {
        error (e.message);
    }
}

private GenericArray<Gtk.Widget> buttons_saying (Gtk.Widget from, string tooltip) {
    var found = new GenericArray<Gtk.Widget> ();
    var buttons = all (from, typeof (Gtk.Button));
    foreach (var widget in buttons.data) {
        if (widget.tooltip_text == tooltip) {
            found.add (widget);
        }
    }
    return found;
}

private Mail.AiInbox.View ai_view () {
    return (Mail.AiInbox.View) first (main_window (), typeof (Mail.AiInbox.View));
}

private void show_ai_inbox () {
    Marble.SourceList.Item? item = null;
    foreach (var child in source_list ().root.children) {
        if (child.name == "AI Inbox") {
            item = child;
        }
    }
    assert_nonnull (item);
    wait_for ("the sidebar entry", () => item.visible);
    source_list ().selected = null;
    source_list ().selected = item;
    wait_for ("the page", () => ai_view ().get_mapped ());
}

// Microsoft 365 calls it "Inbox", and it is found by its mark whatever it is called
private void finds_the_inbox () {
    var drafts = new Camel.FolderInfo ();
    drafts.full_name = "Drafts";
    drafts.next = new Camel.FolderInfo ();
    drafts.next.full_name = "Inbox";
    assert_cmpstr (Mail.AiInbox.Collector.inbox_in (drafts), CompareOperator.EQ, "Inbox");
    drafts.next.full_name = "Posteingang";
    drafts.next.flags = Camel.FolderInfoFlags.TYPE_INBOX;
    assert_cmpstr (Mail.AiInbox.Collector.inbox_in (drafts), CompareOperator.EQ, "Posteingang");
    drafts.next.flags = 0;
    assert_null (Mail.AiInbox.Collector.inbox_in (drafts));
}

// Camel keeps whoever asks for a message waiting while it is being fetched, so the window must not ask
private void asking_does_not_wait () {
    var bodies = Path.build_filename (root, "imap.log.bodies");
    // Before it arrives: Camel also downloads what is new in an inbox by itself
    try {
        FileUtils.set_contents (bodies, "3");
    } catch (FileError e) {
        error (e.message);
    }
    deliver_today ("Slow one", "Priya <priya@example.com>", "Takes a while to arrive.");
    var session = Mail.Backend.Session.get_default ();
    Camel.Folder? folder = null;
    string? uid = null;
    foreach (var account in session.get_accounts ()) {
        var store = (Camel.Store) account.service;
        store.get_folder.begin ("INBOX", 0, Priority.DEFAULT, null, (obj, res) => {
            try {
                var inbox = store.get_folder.end (res);
                inbox.refresh_info.begin (Priority.DEFAULT, null, (o, r) => {
                    try {
                        inbox.refresh_info.end (r);
                        folder = folder ?? (newest_of (inbox, "Slow one") != null ? inbox : null);
                        uid = uid ?? newest_of (inbox, "Slow one");
                    } catch (Error e) {
                        error (e.message);
                    }
                });
            } catch (Error e) {
                error (e.message);
            }
        });
    }
    wait_for ("the new message", () => uid != null);

    var fetched = false;
    folder.get_message.begin (uid, Priority.DEFAULT, null, (obj, res) => {
        try {
            folder.get_message.end (res);
        } catch (Error e) {
            error (e.message);
        }
        fetched = true;
    });
    settle (500);

    var message = new Mail.AiInbox.MessageRef ();
    message.account_uid = folder.parent_store.uid;
    message.folder = folder.full_name;
    message.uid = uid;
    var started = get_monotonic_time ();
    var saved = new Mail.AiInbox.Downloader ().has (folder, message);
    assert_cmpint ((int) (get_monotonic_time () - started), CompareOperator.LT, 500000);
    assert_false (saved);
    wait_for ("the message", () => fetched);
    FileUtils.remove (bodies);
}

private string? newest_of (Camel.Folder folder, string subject) {
    var uids = folder.dup_uids ();
    for (int i = 0; i < uids.length; i++) {
        var info = folder.get_message_info (uids[i]);
        if (info != null && info.subject == subject) {
            return uids[i];
        }
    }
    return null;
}

private void ai_inbox () {
    var service = Mail.AiInbox.Service.get_default ();
    deliver_today ("Water bill due", "City <city@example.org>", "Your water bill of $62 is due on Friday.");
    deliver_today ("Budget", "Marco <marco@example.com>", "Please look at the budget draft this week.");
    // Passed over by sender and subject, so never opened
    deliver_today ("Weekly newsletter", "Shop <news@example.net>", "Everything is half price.");
    deliver_today ("Lease", "Priya <priya@example.com>", "This one never downloads: the server keeps it.");
    Mail.AiInbox.Downloader.patience = 3;
    // Small, so that there is more than one command's worth
    Mail.AiInbox.Downloader.batch = 2;

    show_ai_inbox ();
    assert_false (service.enabled);
    wait_for ("the offer", () => button_labelled (ai_view (), "Turn On") != null);
    // Nothing was read before it was turned on
    assert_false ("take short notes" in slurp ("models.log"));
    // A slow server answers each message late, so they are asked for side by side
    var bodies = Path.build_filename (root, "imap.log.bodies");
    try {
        FileUtils.set_contents (bodies, "1");
    } catch (FileError e) {
        error (e.message);
    }
    press (ai_view (), "Turn On");
    wait_for ("the to-dos", () => "Pay the water bill|" in texts (ai_view ()) && "Review the budget draft|" in texts (ai_view ()), 40);
    assert_true ("Topics to catch up on|" in texts (ai_view ()));
    FileUtils.remove (bodies);
    assert_true ("# 2 message bodies at once" in slurp ("imap.log"));
    // And more than one with a command, through the provider built here
    assert_true (logged ("UID FETCH [0-9]+,[0-9]+ \\(BODY\\.PEEK\\[\\]\\)"));
    assert_true ("take short notes" in slurp ("models.log"));
    assert_true ("sort a person's recent email" in slurp ("models.log"));
    assert_false ("\\nSubject: Weekly newsletter" in slurp ("models.log"));
    // What could not be saved is owned up to
    assert_cmpuint (service.unreviewed, CompareOperator.GE, 1);
    assert_true ("Not all messages were reviewed" in texts (ai_view ()));

    // Helpful, and saved for later
    var up = (Gtk.ToggleButton) buttons_saying (ai_view (), "Helpful")[0];
    up.clicked ();
    wait_for ("the rating", () => ((Gtk.ToggleButton) buttons_saying (ai_view (), "Helpful")[0]).active);
    ((Gtk.Button) buttons_saying (ai_view (), "Remind me")[0]).clicked ();
    wait_for ("the reminder", () => "Reminders|" in texts (ai_view ()));
    assert_cmpuint (buttons_saying (ai_view (), "Remind me").length, CompareOperator.EQ, 1);

    // Done: gone, and not suggested again by the next run
    ((Gtk.Button) buttons_saying (ai_view (), "Mark as done")[1]).clicked ();
    wait_for ("one to-do left", () => buttons_saying (ai_view (), "Mark as done").length == 1);
    var before = service.generated;
    settle (1100);
    ((Gtk.Button) buttons_saying (ai_view (), "Update now")[0]).clicked ();
    wait_for ("the next run", () => service.state == Mail.AiInbox.Service.State.IDLE && service.generated > before, 40);
    assert_cmpuint (buttons_saying (ai_view (), "Mark as done").length, CompareOperator.EQ, 1);

    // A server that does not answer in time does not hold up the run, and the page says which step it is on
    var slow = Path.build_filename (root, "imap.log.slow");
    try {
        FileUtils.set_contents (slow, "3");
    } catch (FileError e) {
        error (e.message);
    }
    Mail.AiInbox.Collector.patience = 1;
    var steps = new GenericSet<string> (str_hash, str_equal);
    var watch = service.changed.connect_after (() => {
        foreach (var line in texts (ai_view ()).split ("|")) {
            if (line.has_prefix ("Step ")) {
                steps.add (line.substring (0, 11));
            }
        }
    });
    ((Gtk.Button) buttons_saying (ai_view (), "Update now")[0]).clicked ();
    wait_for ("the run", () => service.state == Mail.AiInbox.Service.State.IDLE, 60);
    service.disconnect (watch);
    FileUtils.remove (slow);
    Mail.AiInbox.Collector.patience = 20;
    assert_true (steps.contains ("Step 1 of 6") && steps.contains ("Step 6 of 6"));
    // The reminder was not listed a second time, and the helpful one went into the prompt
    assert_true ("were helpful to the person" in slurp ("models.log"));

    // View opens the message in the mail view
    press (ai_view (), "View");
    wait_for ("the message", () => conversation_box ().selected_item != null);
    var opened = ((Mail.ConversationItemModel) conversation_box ().selected_item).subject;
    assert_true (opened == "Water bill due" || opened == "Budget");
    assert_false (ai_view ().get_mapped ());

    // A topic lists its messages, and each opens
    show_ai_inbox ();
    var lists = all (ai_view (), typeof (Gtk.MenuButton));
    Gtk.MenuButton? topic = null;
    foreach (var widget in lists.data) {
        if (((Gtk.MenuButton) widget).label == "1 message") {
            topic = (Gtk.MenuButton) widget;
            break;
        }
    }
    assert_nonnull (topic);
    topic.popup ();
    var list = (Gtk.ListBox) first (topic.popover, typeof (Gtk.ListBox));
    // A change while the list is open leaves it, and its button, where they are
    var listed = service.store.todos (true);
    var todo = listed[0];
    service.rate (todo.id, todo.rating == 1 ? -1 : 1);
    settle (200);
    assert_true (topic.popover.visible && topic.get_root () != null);
    list.row_activated (list.get_row_at_index (0));
    wait_for ("the message of the topic", () => conversation_box ().selected_item != null && !ai_view ().get_mapped ());

    // A message that was archived is still found
    open_folder ("me@example.com", "Inbox", "Water bill due;");
    var reminder = service.store.todos (true)[0];
    open_conversation (reminder.refs[0].subject);
    act (Mail.MainWindow.ACTION_ARCHIVE);
    wait_for ("it to leave", () => !(reminder.refs[0].subject + ";" in subjects ()));
    settle (7000);
    show_ai_inbox ();
    press (ai_view (), "View");
    wait_for ("it in the archive", () => conversation_box ().selected_item != null
        && ((Mail.ConversationItemModel) conversation_box ().selected_item).subject == reminder.refs[0].subject, 40);

    // With no model it says so
    show_ai_inbox ();
    put_file (Path.build_filename (root, "run", "models.sock.none"), "");
    service.refresh ();
    wait_for ("no model", () => "The AI Inbox needs a larger model than any installed.|" in texts (ai_view ()));
    FileUtils.unlink (Path.build_filename (root, "run", "models.sock.none"));

    Environment.set_variable ("OCULUS_MODELS_POWER", "battery", true);
    ai_view ().update ();
    wait_for ("the battery note", () => "On battery." in texts (ai_view ()));
    Environment.set_variable ("OCULUS_MODELS_POWER", "ac", true);

    service.disable ();
    wait_for ("the offer again", () => button_labelled (ai_view (), "Turn On") != null);
    assert_cmpuint (service.store.todos (true).length, CompareOperator.EQ, 0);
    open_folder ("me@example.com", "Inbox", "Quarterly report;");

    // Last, because it puts the account in the sidebar twice
    show_ai_inbox ();
    // An account that shows up while the page is open leaves it, and the sidebar, where they are
    var session = Mail.Backend.Session.get_default ();
    session.account_added (session.get_accounts ().to_array ()[0]);
    settle ();
    assert_true (ai_view ().get_mapped () && source_list ().get_mapped ());
    open_folder ("me@example.com", "Inbox", "Quarterly report;");
}

private GenericArray<string> notifications;
private Gee.List<uint> replaced;
private NotificationService notification_service;
private Mail.InboxMonitor monitor;

private void new_mail_arrives () {
    open_folder ("me@example.com", "Inbox", "Newsletter;");
    // The application's own monitor started before the server's folders were known. One started now finds the inbox
    monitor = new Mail.InboxMonitor ();
    monitor.start.begin ();
    settle (500);
    deliver ("Surprise party", "Eve <eve@example.com>");
    act (Mail.MainWindow.ACTION_REFRESH);
    wait_for ("the new message", () => subjects ().has_prefix ("Surprise party;"));
    assert_true (conversation ("Surprise party").unread);
    wait_for ("its notification", () => notifications.find_with_equal_func ("Eve to me@example.com / Surprise party", str_equal));
}

// ---- clicking a notification ----

// What a click on the desktop's bubble, or on its entry in the panel, sends back
private void click (string text) {
    wait_for ("the notification " + text, () => sent (text) >= 0);
    notification_service.action_invoked (sent (text) + 1, "default");
}

// The last notification saying this
private int sent (string text) {
    for (int i = notifications.length - 1; i >= 0; i--) {
        if (notifications[i] == text) {
            return i;
        }
    }
    return -1;
}

private void refresh_inbox (string account, string newest) {
    open_folder (account, "Inbox", newest + ";");
    act (Mail.MainWindow.ACTION_REFRESH);
    // A refresh still under way would take what is delivered next one message at a time
    settle (1500);
}

private bool showing (string subject) {
    var item = (Mail.ConversationItemModel?) conversation_box ().selected_item;
    if (item == null || item.subject != subject) {
        return false;
    }
    var found = messages ();
    return found.length == 1 && ((Mail.MessageListItem) found[0]).expanded
        && ((Mail.MessageListItem) found[0]).message_info.subject == subject;
}

// What the header's back and forward arrows say between them, or "" when they are not there
private string step_bar () {
    var message_list = (Mail.MessageList) first (main_window (), typeof (Mail.MessageList));
    var boxes = all (message_list, typeof (Gtk.Box));
    for (int i = 0; i < boxes.length; i++) {
        if (boxes[i].has_css_class ("step-box")) {
            return boxes[i].visible ? ((Gtk.Label) first (boxes[i], typeof (Gtk.Label))).label : "";
        }
    }
    assert_not_reached ();
}

private void opening_a_notification () {
    open_folder ("me@example.com", "Inbox", "Quarterly report;");
    deliver ("Open me", "Eve <eve@example.com>", 1);
    act (Mail.MainWindow.ACTION_REFRESH);
    wait_for ("its notification", () => sent ("Eve to me@example.com / Open me") >= 0);
    open_folder ("me@example.com", "Plans", "Roadmap;");

    click ("Eve to me@example.com / Open me");
    wait_for ("the message", () => showing ("Open me"));
    assert_cmpstr (source_list ().selected.name, EQ, "Inbox");
    assert_cmpstr (step_bar (), EQ, "");
    assert_false (enabled (Mail.MainWindow.ACTION_NEXT_MESSAGE));
}

private const string SEVERAL = "me@example.com / 3 new messages from 2 senders\nEve: Third\nBob: Second\nEve: First";

private void deliver_several () {
    refresh_inbox ("me@example.com", "Open me");
    deliver ("First", "Eve <eve@example.com>", 2);
    deliver ("Third", "Eve <eve@example.com>", 4);
    deliver ("Second", "Bob <bob@example.com>", 3);
    act (Mail.MainWindow.ACTION_REFRESH);
    wait_for ("one notification for all", () => sent (SEVERAL) >= 0);
}

private void stepping_through_a_notification () {
    deliver_several ();
    open_folder ("me@example.com", "Plans", "Roadmap;");

    click (SEVERAL);
    wait_for ("the newest", () => showing ("Third"));
    assert_cmpstr (step_bar (), EQ, "1 of 3");
    assert_false (enabled (Mail.MainWindow.ACTION_PREVIOUS_MESSAGE));
    act (Mail.MainWindow.ACTION_NEXT_MESSAGE);
    wait_for ("the second", () => showing ("Second"));
    assert_cmpstr (step_bar (), EQ, "2 of 3");
    act (Mail.MainWindow.ACTION_NEXT_MESSAGE);
    wait_for ("the oldest", () => showing ("First"));
    assert_cmpstr (step_bar (), EQ, "3 of 3");
    assert_false (enabled (Mail.MainWindow.ACTION_NEXT_MESSAGE));
    act (Mail.MainWindow.ACTION_PREVIOUS_MESSAGE);
    wait_for ("back to the second", () => showing ("Second"));

    // Another folder ends it
    open_folder ("me@example.com", "Plans", "Roadmap;");
    assert_cmpstr (step_bar (), EQ, "");
    assert_false (enabled (Mail.MainWindow.ACTION_PREVIOUS_MESSAGE));
}

private Mail.AiInbox.MessageRef ref_to (string subject) {
    var message = new Mail.AiInbox.MessageRef ();
    foreach (var account in Mail.Backend.Session.get_default ().get_accounts ()) {
        if (account.service.display_name == "me@example.com") {
            message.account_uid = account.service.uid;
        }
    }
    message.folder = "INBOX";
    var list = (Mail.ConversationList) first (main_window (), typeof (Mail.ConversationList));
    message.uid = newest_of (list.open_folders ()[message.account_uid], subject);
    assert_nonnull (message.uid);
    return message;
}

// A to-do's messages are stepped through in the same way
private void stepping_through_a_to_do () {
    open_folder ("me@example.com", "Inbox", "First;");
    var refs = new GenericArray<Mail.AiInbox.MessageRef> ();
    refs.add (ref_to ("First"));
    refs.add (ref_to ("Third"));
    ai_view ().open_todo (refs);
    wait_for ("the first of them", () => showing ("First"));
    assert_cmpstr (step_bar (), EQ, "1 of 2");
    act (Mail.MainWindow.ACTION_NEXT_MESSAGE);
    wait_for ("the other", () => showing ("Third"));

    // Picking a conversation that is not one of them ends it
    open_conversation ("Open me");
    assert_cmpstr (step_bar (), EQ, "");

    // As does picking a folder
    ai_view ().open_todo (refs);
    wait_for ("the first again", () => showing ("First"));
    open_folder ("me@example.com", "Plans", "Roadmap;");
    assert_cmpstr (step_bar (), EQ, "");

    // One message needs no stepping
    refs.remove_index (1);
    ai_view ().open_todo (refs);
    wait_for ("the only one", () => showing ("First"));
    assert_cmpstr (step_bar (), EQ, "");
}

private void close_window () {
    app.activate_action ("quit", null);
    wait_for ("the window to go", () => main_window () == null);
}

private const string WAITING = "Eve to me@example.com / While you were away";

private void a_notification_with_the_window_closed () {
    refresh_inbox ("me@example.com", "Third");
    deliver ("While you were away", "Eve <eve@example.com>", 5);
    act (Mail.MainWindow.ACTION_REFRESH);
    wait_for ("its notification", () => sent (WAITING) >= 0);
    // The new window would otherwise go back to this
    open_folder ("me@example.com", "Plans", "Roadmap;");
    close_window ();

    click (WAITING);
    wait_for ("a new window", () => main_window () != null);
    wait_for ("the message", () => showing ("While you were away"));
    // Nothing that loads later takes its place
    settle (2000);
    assert_true (showing ("While you were away"));
    assert_cmpstr (source_list ().selected.name, EQ, "Inbox");
}

private void a_notification_of_a_message_that_has_gone () {
    var gone = "Eve to me@example.com / Gone soon";
    refresh_inbox ("me@example.com", "While you were away");
    deliver ("Gone soon", "Eve <eve@example.com>", 6);
    act (Mail.MainWindow.ACTION_REFRESH);
    wait_for ("its notification", () => sent (gone) >= 0);
    open_conversation ("Gone soon");
    act (Mail.MainWindow.ACTION_MOVE_TO_TRASH);
    wait_for ("the move to trash", () => toast_saying ("Message Deleted") != null);
    open_folder ("me@example.com", "Plans", "Roadmap;");
    close_window ();
    // The move is made once its toast has gone
    settle (7000);

    click (gone);
    wait_for ("it to say so", () => main_window () != null && toast_saying ("That message has been moved or deleted") != null, 40);
    // With nothing to show, the window opens as it would have
    wait_for ("the saved folder", () => "Roadmap;" in subjects ());
}

// Only the first lines are listed, and long subjects are cut
private void a_notification_of_very_many () {
    refresh_inbox ("me@example.com", "While you were away");
    var long_subject = string.nfill (150, 'x');
    deliver (long_subject, "Eve <eve@example.com>", 40);
    for (int i = 0; i < 11; i++) {
        deliver ("Number %d".printf (i), "Eve <eve@example.com>", 20 + i);
    }
    act (Mail.MainWindow.ACTION_REFRESH);
    var expected = new StringBuilder ("Eve to me@example.com / 12 new messages\n");
    expected.append (string.nfill (99, 'x')).append ("…");
    for (int i = 10; i > 1; i--) {
        expected.append ("\nNumber %d".printf (i));
    }
    expected.append ("\nand 2 more");
    wait_for ("its notification", () => sent (expected.str) >= 0);
}

private int last_uid (string account) {
    var list = (Mail.ConversationList) first (main_window (), typeof (Mail.ConversationList));
    int last = 0;
    foreach (var folder in list.open_folders ().values) {
        // Held while it is read: the strings are the array's
        var uids = folder.dup_uids ();
        for (int i = 0; i < uids.length; i++) {
            last = int.max (last, int.parse (uids[i]));
        }
    }
    return last;
}

// Servers number each account's messages from the start
private void the_same_number_in_two_accounts () {
    refresh_inbox ("me@example.com", "Number 10");
    deliver ("Ours", "Eve <eve@example.com>", 41);
    act (Mail.MainWindow.ACTION_REFRESH);
    wait_for ("its notification", () => sent ("Eve to me@example.com / Ours") >= 0);
    var number = last_uid ("me@example.com");

    refresh_inbox ("work@example.net", "Invoice 42");
    var theirs = last_uid ("work@example.net");
    assert_cmpint (theirs, LT, number);
    for (int i = theirs + 1; i < number; i++) {
        deliver ("Filler %d".printf (i), "Bob <bob@example.com>", 1, port_two);
    }
    deliver ("Theirs", "Bob <bob@example.com>", 50, port_two);
    var before = notifications.length;
    act (Mail.MainWindow.ACTION_REFRESH);
    wait_for ("its notification", () => notifications.length > before);
    assert_cmpint (last_uid ("work@example.net"), EQ, number);
    // Neither took the other's place
    for (uint i = before; i < notifications.length; i++) {
        assert_cmpuint (replaced[(int) i], EQ, 0);
    }
}

private bool images_blocked (Mail.MessageListItem message) {
    var bars = all (message, typeof (Gtk.InfoBar));
    for (int i = 0; i < bars.length; i++) {
        if (((Gtk.InfoBar) bars[i]).revealed && "remote images" in texts (bars[i])) {
            return true;
        }
    }
    return false;
}

private void remote_images_and_attachments () {
    var settings = new GLib.Settings ("com.oculusdesktop.mail");
    settings.set_boolean ("always-load-remote-images", false);
    open_conversation ("Newsletter");
    var message = (Mail.MessageListItem) messages ()[0];
    wait_for ("the blocked images bar", () => images_blocked (message));
    press (message, "Always Show from Sender");
    assert_true ("news@example.org" in settings.get_strv ("remote-images-whitelist"));
    assert_false (images_blocked (message));
    // From now on that sender's images are not held back
    open_conversation ("Lunch on Friday");
    open_conversation ("Newsletter");
    message = (Mail.MessageListItem) messages ()[0];
    settle (1000);
    assert_false (images_blocked (message));
    settings.reset ("always-load-remote-images");

    open_conversation ("Quarterly report");
    message = (Mail.MessageListItem) messages ()[0];
    wait_for ("the attachment", () => all (message, typeof (AttachmentButton)).length == 1);
    var attachment = (AttachmentButton) all (message, typeof (AttachmentButton))[0];
    wait_for ("its size", () => "bytes" in texts (attachment));
    assert_true ("report.csv|" in texts (attachment));
    attachment.activate ();
    wait_dialog ("Trust and open “report.csv”?").response (Gtk.ResponseType.CANCEL);
    settle ();
    assert_null (dialog_saying ("Trust and open"));
}

private Gtk.Entry[] composer_fields (Gtk.Window composer) {
    // To, Cc, Bcc and Subject, in that order in the grid
    var grid = (Gtk.Grid) all (composer, typeof (Gtk.Grid))[0];
    var entries = all (grid, typeof (Gtk.Entry));
    var fields = new Gtk.Entry[4];
    for (int i = 0; i < entries.length; i++) {
        var entry = (Gtk.Entry) entries[i];
        var labels = entry.list_mnemonic_labels ();
        if (labels.length () == 0) {
            continue;
        }
        switch (((Gtk.Label) labels.data).label) {
            case "To:": fields[0] = entry; break;
            case "Cc:": fields[1] = entry; break;
            case "Bcc:": fields[2] = entry; break;
            case "Subject:": fields[3] = entry; break;
        }
    }
    return fields;
}

private string body_of (Gtk.Window composer) {
    var view = (Mail.WebView) first (composer, typeof (Mail.WebView));
    string? html = null;
    view.get_body_html.begin (false, (obj, res) => html = view.get_body_html.end (res));
    wait_for ("the body", () => html != null);
    return html;
}

private void wait_body (Gtk.Window composer, string text) {
    wait_for ("the body to say " + text, () => text in body_of (composer));
}

private Mail.Composer composer_open () {
    return (Mail.Composer) wait_window (typeof (Mail.Composer));
}

private void close_composer (Mail.Composer composer) {
    composer.destroy ();
    settle ();
}

private void replying_and_forwarding () {
    open_conversation ("Lunch on Friday");
    act (Mail.MainWindow.ACTION_REPLY, "");
    var composer = composer_open ();
    var fields = composer_fields (composer);
    assert_cmpstr (fields[0].text, EQ, "Bob <bob@example.com>");
    assert_cmpstr (fields[3].text, EQ, "Re: Lunch on Friday");
    wait_body (composer, "I can come too.");
    assert_true ("wrote:" in body_of (composer));
    assert_false (enabled (Mail.MainWindow.ACTION_REPLY));
    close_composer (composer);

    open_conversation ("Newsletter");
    open_conversation ("Lunch on Friday");
    act (Mail.MainWindow.ACTION_REPLY_ALL, "");
    composer = composer_open ();
    fields = composer_fields (composer);
    assert_true ("bob@example.com" in fields[0].text);
    assert_true ("carol@example.com" in fields[0].text);
    assert_true ("dan@example.com" in fields[1].text);
    close_composer (composer);

    open_conversation ("Quarterly report");
    act (Mail.MainWindow.ACTION_FORWARD, "");
    composer = composer_open ();
    fields = composer_fields (composer);
    assert_cmpstr (fields[0].text, EQ, "");
    assert_cmpstr (fields[3].text, EQ, "Quarterly report");
    wait_body (composer, "Forwarded message");
    wait_for ("the forwarded attachment", () => "report.csv|" in texts (composer));
    close_composer (composer);
}

private void sending () {
    var composer = new Mail.Composer ("anna@example.com", "cc=carol%40example.com&bcc=dan%40example.com&subject=Hello&body=See%20you%20soon");
    composer.present ();
    var fields = composer_fields (composer);
    assert_cmpstr (fields[0].text, EQ, "anna@example.com");
    assert_cmpstr (fields[1].text, EQ, "carol@example.com");
    assert_cmpstr (fields[2].text, EQ, "dan@example.com");
    assert_cmpstr (composer.title, EQ, "Hello");
    wait_body (composer, "soon");
    assert_true ("See" in body_of (composer));
    // A pasted list of addresses is put on one line
    fields[1].text = "carol@example.com\nerin@example.com";
    assert_false ("\n" in fields[1].text);
    var from = (Gtk.ComboBoxText) first (composer, typeof (Gtk.ComboBoxText));
    from.active = 0;
    while (from.get_active_text () != "me@example.com") {
        from.active = from.active + 1;
    }

    ((ActionGroup) composer).activate_action ("send", null);
    var old_way = Path.build_filename (root, "orphan.args");
    wait_for ("the message at sendmail", () => "Subject: Hello" in (slurp ("sent.mail") ?? "") || FileUtils.test (old_way, FileTest.EXISTS));
    // Sent the way the account says, not the way a left-over identity does
    assert_false (FileUtils.test (old_way, FileTest.EXISTS));
    var sent = slurp ("sent.mail");
    assert_true ("From: me@example.com" in sent);
    assert_true ("anna@example.com" in sent);
    assert_true ("erin@example.com" in slurp ("sent.args"));
    wait_for ("the copy in Sent", () => logged ("APPEND \"?Sent"));
    wait_for ("the composer to close", () => window_of (typeof (Mail.Composer)) == null);
}

private void sending_without_a_subject () {
    var composer = new Mail.Composer ("anna@example.com");
    composer.present ();
    var before = slurp ("sent.mail").length;
    wait_body (composer, "elementary-message-body");
    ((ActionGroup) composer).activate_action ("send", null);
    wait_dialog ("Send without subject?").response (Gtk.ResponseType.CANCEL);
    settle (200);
    assert_true (composer.sensitive);
    assert_cmpint (slurp ("sent.mail").length, EQ, before);
    ((ActionGroup) composer).activate_action ("send", null);
    wait_dialog ("Send without subject?").response (Gtk.ResponseType.ACCEPT);
    wait_for ("the message", () => slurp ("sent.mail").length > before);
    wait_for ("the composer to close", () => window_of (typeof (Mail.Composer)) == null);
}

private void drafts () {
    wait_for ("the folders", () => folder ("me@example.com", "Drafts") != null);
    open_folder ("me@example.com", "Drafts", "Unfinished;");
    int index;
    conversation ("Unfinished", out index);
    conversation_box ().selected = index;
    var composer = composer_open ();
    var fields = composer_fields (composer);
    assert_cmpstr (fields[0].text, EQ, "Bob <bob@example.com>");
    assert_cmpstr (fields[3].text, EQ, "Unfinished");
    wait_body (composer, "half written");

    // Changing the text and closing the window saves it over the old draft
    composer.prefill ("", "", "", "now finished");
    wait_body (composer, "finished");
    var view = (Mail.WebView) first (composer, typeof (Mail.WebView));
    view.execute_editor_command ("insertText", "really ");
    wait_for ("the change to be noticed", () => view.body_html_changed);
    composer.close ();
    wait_for ("the saved draft", () => logged ("APPEND \"?Drafts"));
    wait_for ("the composer to close", () => window_of (typeof (Mail.Composer)) == null);
}

private void discarding () {
    var composer = new Mail.Composer ("anna@example.com");
    composer.present ();
    ((ActionGroup) composer).activate_action ("discard", null);
    wait_dialog ("Permanently delete this draft?").response (Gtk.ResponseType.CANCEL);
    settle ();
    assert_true (composer.visible);
    bool finished = false;
    composer.finished.connect (() => finished = true);
    ((ActionGroup) composer).activate_action ("discard", null);
    wait_dialog ("Permanently delete this draft?").response (Gtk.ResponseType.ACCEPT);
    wait_for ("the composer to close", () => window_of (typeof (Mail.Composer)) == null);
    assert_true (finished);
}

private void command_line (string[] arguments) {
    var builder = new VariantBuilder (new VariantType ("aay"));
    builder.add_value (new Variant.bytestring ("mail"));
    foreach (var argument in arguments) {
        builder.add_value (new Variant.bytestring (argument));
    }
    var connection = app.get_dbus_connection ();
    connection.call.begin (app.application_id, app.get_dbus_object_path (), "org.gtk.Application", "CommandLine",
                           new Variant ("(oaaya{sv})", "/test/command_line", builder, null), null,
                           DBusCallFlags.NONE, -1, null);
}

private void mailto_links () {
    command_line ({ "mailto:someone@example.com?subject=From%20a%20link" });
    var composer = composer_open ();
    assert_cmpstr (composer_fields (composer)[0].text, EQ, "someone@example.com");
    assert_cmpstr (composer_fields (composer)[3].text, EQ, "From a link");
    close_composer (composer);
    // Anything but a mail address is refused
    command_line ({ "https://example.com", "not a url" });
    settle (300);
    assert_null (window_of (typeof (Mail.Composer)));
}

private Granite.Toast? toast_saying (string title) {
    var toasts = all (main_window (), typeof (Granite.Toast));
    for (int i = 0; i < toasts.length; i++) {
        var toast = (Granite.Toast) toasts[i];
        if (toast.title == title && ((Gtk.Revealer) first (toast, typeof (Gtk.Revealer))).reveal_child) {
            return toast;
        }
    }
    return null;
}

private void archiving_and_undo () {
    open_folder ("me@example.com", "Inbox", "Lunch on Friday;");
    open_conversation ("Lunch on Friday");
    var spinners_before = logged ("COPY [0-9:,]+ \"?Archive");
    act (Mail.MainWindow.ACTION_ARCHIVE);
    wait_for ("the toast", () => toast_saying ("Messages Archived") != null);
    assert_true (conversation ("Lunch on Friday") == null);
    press (toast_saying ("Messages Archived"), "Undo");
    wait_for ("the conversation back", () => conversation ("Lunch on Friday") != null);
    assert_false (spinners_before);
    assert_false (logged ("COPY [0-9:,]+ \"?Archive"));

    open_conversation ("Lunch on Friday");
    act (Mail.MainWindow.ACTION_ARCHIVE);
    wait_for ("the move on the server", () => logged ("COPY [0-9:,]+ \"?Archive"), 20);
    assert_true (conversation ("Lunch on Friday") == null);
}

private void trash_and_move () {
    open_folder ("me@example.com", "Inbox", "Newsletter;");
    open_conversation ("Newsletter");
    act (Mail.MainWindow.ACTION_MOVE_TO_TRASH);
    wait_for ("the toast", () => toast_saying ("Message Deleted") != null);
    wait_for ("the move to trash", () => logged ("COPY [0-9:,]+ \"?Trash"), 20);

    open_conversation ("Surprise party");
    var popover = (Mail.FolderPopover) null;
    var buttons = all (main_window (), typeof (Gtk.MenuButton));
    for (int i = 0; i < buttons.length; i++) {
        popover = ((Gtk.MenuButton) buttons[i]).popover as Mail.FolderPopover ?? popover;
    }
    assert_nonnull (popover);
    wait_for ("the folders to move to", () => all (popover, typeof (Mail.FolderRow)).length >= 8);
    popover.popup ();
    var search = (Gtk.SearchEntry) first (popover, typeof (Gtk.SearchEntry));
    search.text = "proj";
    settle (400);
    var rows = all (popover, typeof (Mail.FolderRow));
    Mail.FolderRow? projects = null;
    for (int i = 0; i < rows.length; i++) {
        var row = (Mail.FolderRow) rows[i];
        if (row.folder_info.full_name == "Projects") {
            projects = row;
            assert_true (row.get_child_visible ());
        } else if (row.folder_info.full_name == "Trash") {
            assert_false (row.get_child_visible ());
        }
    }
    ((Gtk.ListBox) projects.parent).row_activated (projects);
    wait_for ("the toast", () => toast_saying ("Message Moved") != null);
    wait_for ("the move on the server", () => logged ("COPY [0-9:,]+ \"?Projects"), 20);

    // Moving a conversation to where it already is says so
    open_conversation ("Quarterly report");
    act (Mail.MainWindow.ACTION_MOVE, "INBOX");
    wait_dialog ("Couldn't move message").response (Gtk.ResponseType.CLOSE);
    wait_for ("the conversation back", () => conversation ("Quarterly report") != null);
}

private void renaming_folders () {
    var projects = (Mail.FolderItemModel) folder ("me@example.com", "Projects");
    projects.edited ("a/b");
    wait_dialog ("Folder names cannot contain").response (Gtk.ResponseType.CLOSE);
    projects.edited ("Sent");
    wait_dialog ("A folder named “Sent” already exists").response (Gtk.ResponseType.CLOSE);
    assert_false (logged ("RENAME"));
    projects.edited ("Plans");
    wait_for ("the rename", () => logged ("RENAME \"?Projects\"? \"?Plans"));
    wait_for ("the new name in the sidebar", () => folder ("me@example.com", "Plans") != null
                                                   && folder ("me@example.com", "Projects") == null);

    var menu = menu_entries (projects.get_context_menu ());
    assert_cmpint (menu.length, EQ, 2);
    choose (menu[1]);
    wait_for ("the name being edited", () => source_list ().editing);
    source_list ().stop_editing ();
    var inbox = (Mail.FolderItemModel) folder ("me@example.com", "Inbox");
    var inbox_menu = menu_entries (inbox.get_context_menu ());
    assert_cmpint (inbox_menu.length, EQ, 1);
    var before = slurp ("imap.log").length;
    choose (inbox_menu[0]);
    wait_for ("the refresh", () => slurp ("imap.log").length > before);
}

private class MenuEntry {
    public string action;
    public Variant? target;
}

// The items of a menu model, in order, across its sections
private GenericArray<MenuEntry> menu_entries (MenuModel menu) {
    var entries = new GenericArray<MenuEntry> ();
    for (int i = 0; i < menu.get_n_items (); i++) {
        var section = menu.get_item_link (i, Menu.LINK_SECTION);
        if (section != null) {
            var inside = menu_entries (section);
            for (int k = 0; k < inside.length; k++) {
                entries.add (inside[k]);
            }
            continue;
        }
        var entry = new MenuEntry ();
        menu.get_item_attribute (i, Menu.ATTRIBUTE_ACTION, "s", out entry.action);
        entry.target = menu.get_item_attribute_value (i, Menu.ATTRIBUTE_TARGET, null);
        entries.add (entry);
    }
    return entries;
}

private void choose (MenuEntry entry) {
    assert_true (source_list ().activate_action_variant (entry.action, entry.target));
    settle (100);
}

private void all_mailboxes () {
    var item = find_item (top_item ("All Mailboxes"), "Inbox");
    source_list ().selected = item;
    var list = (Mail.ConversationList) first (main_window (), typeof (Mail.ConversationList));
    wait_for ("both inboxes to open", () => list.open_folders ().size == 2);
    act (Mail.MainWindow.ACTION_REFRESH);
    wait_for ("both inboxes", () => "Invoice 42;" in subjects () && "Quarterly report;" in subjects ());
    string account, name;
    new GLib.Settings ("com.oculusdesktop.mail").get ("selected-folder", "(ss)", out account, out name);
    assert_cmpstr (account, EQ, "GROUPED");
    assert_cmpstr (name, EQ, "Inbox");
    source_list ().selected = find_item (top_item ("All Mailboxes"), "Sent");
    settle (500);
    act (Mail.MainWindow.ACTION_REFRESH);
    wait_for ("what was sent", () => "Holiday plans;" in subjects () && !("Invoice 42;" in subjects ()));
}

private T wait_result<T> (owned Condition done, T value) {
    wait_for ("a result", done);
    return value;
}

private void mail_tools () {
    open_folder ("me@example.com", "Inbox", "Quarterly report;");
    var list = (Mail.ConversationList) first (main_window (), typeof (Mail.ConversationList));
    var mail = new Mail.AskMail (list);

    GenericArray<Marble.MailSummary>? found = null;
    mail.search.begin ("subject:quarterly", 5, (obj, res) => {
        try {
            found = mail.search.end (res);
        } catch (Error e) {
            error (e.message);
        }
    });
    wait_for ("the search", () => found != null);
    assert_cmpint (found.length, EQ, 1);
    assert_cmpstr (found[0].subject, EQ, "Quarterly report");
    var id = found[0].id;
    assert_true (id.has_prefix ("account-one|"));

    Marble.MailMessage? message = null;
    mail.read_message.begin (id, (obj, res) => {
        try {
            message = mail.read_message.end (res);
        } catch (Error e) {
            error (e.message);
        }
    });
    wait_for ("the message", () => message != null);
    assert_true ("The report is attached." in message.body);
    assert_cmpstr (message.from, EQ, "Reports <reports@example.com>");

    GenericArray<Marble.MailMessage>? thread = null;
    mail.read_thread.begin (id, (obj, res) => {
        try {
            thread = mail.read_thread.end (res);
        } catch (Error e) {
            error (e.message);
        }
    });
    wait_for ("the thread", () => thread != null);
    assert_cmpint (thread.length, EQ, 1);

    int done = 0;
    mail.set_read.begin (id, true, (obj, res) => done++);
    mail.set_label.begin (id, "later", true, (obj, res) => done++);
    wait_for ("the marks", () => done == 2);
    wait_for ("read", () => !conversation ("Quarterly report").unread);

    string[]? folders = null;
    mail.list_folders.begin ((obj, res) => {
        try {
            folders = mail.list_folders.end (res);
        } catch (Error e) {
            error (e.message);
        }
    });
    wait_for ("the folders", () => folders != null);
    assert_true ("Archive" in folders);

    // What the model may not do
    var refused = new GenericArray<string> ();
    foreach (var target in new string[] { "Trash", "Nowhere", "INBOX" }) {
        mail.move_to_folder.begin (id, target, (obj, res) => {
            try {
                mail.move_to_folder.end (res);
            } catch (Error e) {
                refused.add (e.message);
            }
        });
    }
    mail.read_message.begin ("nonsense", (obj, res) => {
        try {
            mail.read_message.end (res);
        } catch (Error e) {
            refused.add (e.message);
        }
    });
    wait_for ("the refusals", () => refused.length == 4);

    var from = "";
    mail.move_to_folder.begin (id, "Junk", (obj, res) => {
        try {
            from = mail.move_to_folder.end (res);
        } catch (Error e) {
            error (e.message);
        }
    });
    wait_for ("the move", () => from == "INBOX");
    assert_true (logged ("COPY [0-9:,]+ \"?Junk"));
    mail.move_to_folder.begin (id, from, (obj, res) => {
        try {
            from = mail.move_to_folder.end (res);
        } catch (Error e) {
            error (e.message);
        }
    });
    wait_for ("the move back", () => from == "Junk");

    mail.open_compose.begin ("anna@example.com", "carol@example.com", "A draft", "Text from the model", null);
    var composer = composer_open ();
    assert_cmpstr (composer_fields (composer)[1].text, EQ, "carol@example.com");
    assert_cmpstr (composer_fields (composer)[3].text, EQ, "A draft");
    wait_body (composer, "model");
    close_composer (composer);
}

private void plain_words_and_reply_hints () {
    open_folder ("me@example.com", "Plans", "Roadmap;");
    var question = entry_with_placeholder (main_window (), "For example, the invoice from last spring");
    var search = search_box ();
    question.text = "what did anna send";
    question.activate ();
    wait_for ("the search it turned into", () => search.text == "from:anna");
    assert_cmpstr (question.text, EQ, "");
    search.text = "";
    wait_for ("everything", () => "Roadmap;" in subjects ());

    var check = button_labelled (main_window (), "Look for conversations that need a reply");
    check.clicked ();
    wait_for ("the hints", () => "Click one to open it.|" in texts (main_window ()));
    var lists = all (check.parent, typeof (Gtk.ListBox));
    var hints = (Gtk.ListBox) lists[0];
    assert_nonnull (hints.get_row_at_index (0));
    assert_null (hints.get_row_at_index (1));
    assert_true (hints.visible);
    assert_true ("are you free on Friday" in texts (hints));
    hints.row_activated (hints.get_row_at_index (0));
    wait_for ("the conversation", () => conversation_box ().selected_item != null);

    // Without a model it says what to do
    put_file (Path.build_filename (root, "run", "models.sock.none"), "");
    check.clicked ();
    wait_for ("no model", () => "No chat model is installed. Add one in Settings, AI.|" in texts (main_window ()));
    question.text = "anything";
    question.activate ();
    wait_for ("no model for search", () => question.sensitive);
    assert_cmpstr (search.text, EQ, "");
    FileUtils.unlink (Path.build_filename (root, "run", "models.sock.none"));
}

private void asking_about_a_conversation () {
    open_folder ("me@example.com", "Inbox", "Quarterly report;");
    open_conversation ("Quarterly report");
    var message_list = (Mail.MessageList) first (main_window (), typeof (Mail.MessageList));
    press (message_list, "Summarize");
    wait_for ("the question to reach the model", () => "Subject: Quarterly report" in slurp ("models.log"));
    assert_true ("The report is attached." in slurp ("models.log"));
    wait_for ("the answer in the panel", () => "A short answer." in texts (message_list));
}

private void aliases () {
    var list = (Mail.FolderList) first (main_window (), typeof (Mail.FolderList));
    assert_true (list.activate_action_variant (
        Mail.FolderList.ACTION_PREFIX + Mail.FolderList.ACTION_EDIT_ALIASES, new Variant.string ("account-one")));
    var dialog = (Mail.AliasDialog) wait_window (typeof (Mail.AliasDialog));
    assert_true ("No Aliases|" in texts (dialog));
    press (dialog, "Add Alias…");
    wait_for ("the row", () => all (dialog, typeof (Mail.Alias)).length == 1);
    var alias = (Mail.Alias) all (dialog, typeof (Mail.Alias))[0];
    var edit = (Gtk.MenuButton) first (alias, typeof (Gtk.MenuButton));
    wait_for ("the fields of the new alias", () => edit.popover.visible);
    var entries = all (edit.popover, typeof (Gtk.Entry));
    ((Gtk.Entry) entries[0]).text = "Nick Name";
    ((Gtk.Entry) entries[1]).text = "nick@example.com";
    edit.popover.popdown ();
    var identity = Path.build_filename ("config", "evolution", "sources", "identity-one.source");
    wait_for ("the alias on disk", () => "nick@example.com" in slurp (identity));
    assert_true ("nick@example.com — Nick Name|" in texts (alias));

    var buttons = all (alias, typeof (Gtk.Button));
    for (int i = 0; i < buttons.length; i++) {
        if (((Gtk.Button) buttons[i]).tooltip_text == "Delete alias") {
            ((Gtk.Button) buttons[i]).clicked ();
        }
    }
    assert_true (alias.is_deleted);
    alias.undo_delete ();
    assert_false (alias.is_deleted);
    for (int i = 0; i < buttons.length; i++) {
        if (((Gtk.Button) buttons[i]).tooltip_text == "Delete alias") {
            ((Gtk.Button) buttons[i]).clicked ();
        }
    }
    // Closing the dialog finishes the deletion
    dialog.close ();
    wait_for ("the alias gone", () => !("nick@example.com" in slurp (identity)), 20);
}

private void signatures () {
    app.activate_action (Mail.Application.ACTION_MANAGE_SIGNATURES, null);
    var dialog = (Mail.SignatureDialog) wait_window (typeof (Mail.SignatureDialog));
    press (dialog, "Create Signature");
    wait_for ("the new signature", () => all (dialog, typeof (Mail.Signature)).length == 1);
    var signature = (Mail.Signature) all (dialog, typeof (Mail.Signature))[0];
    // The new one is on disk, with nothing in it
    assert_cmpstr (signature.content.strip (), EQ, "");
    var file = Path.build_filename ("config", "evolution", "signatures", signature.uid);
    assert_true (FileUtils.test (Path.build_filename (root, file), FileTest.EXISTS));
    var title = entry_with_placeholder (dialog, "For example “Work” or “Personal”");
    wait_for ("it to be selected", () => title.sensitive && title.text == "New Signature");
    title.text = "Work";
    assert_cmpstr (signature.title, EQ, "Work");
    var view = (Mail.WebView) first (dialog, typeof (Mail.WebView));
    view.set_content_of_element ("body", "Kind regards");

    dialog.change_action_state ("account-one", true);
    var identity = Path.build_filename ("config", "evolution", "sources", "identity-one.source");
    wait_for ("the default", () => ("SignatureUid=" + signature.uid) in slurp (identity));
    dialog.close ();
    wait_for ("the dialog to close", () => window_of (typeof (Mail.SignatureDialog)) == null);

    // A new message from that address carries it
    var composer = new Mail.Composer ("anna@example.com");
    composer.present ();
    var from = (Gtk.ComboBoxText) first (composer, typeof (Gtk.ComboBoxText));
    for (int i = 0; from.get_active_text () != "me@example.com"; i++) {
        from.active = i;
    }
    wait_body (composer, "Kind regards");
    ((ActionGroup) composer).activate_action ("insert-signature", new Variant.string ("none"));
    wait_for ("no signature", () => !("Kind regards" in body_of (composer)));
    close_composer (composer);

    app.activate_action (Mail.Application.ACTION_MANAGE_SIGNATURES, null);
    dialog = (Mail.SignatureDialog) wait_window (typeof (Mail.SignatureDialog));
    wait_for ("the saved signature", () => all (dialog, typeof (Mail.Signature)).length == 1);
    signature = (Mail.Signature) all (dialog, typeof (Mail.Signature))[0];
    title = entry_with_placeholder (dialog, "For example “Work” or “Personal”");
    wait_for ("it to be selected", () => title.text == "Work");
    assert_true ("Kind regards" in signature.content);
    var buttons = all (dialog, typeof (Gtk.Button));
    Gtk.Button? remove = null;
    for (int i = 0; i < buttons.length; i++) {
        if (((Gtk.Button) buttons[i]).tooltip_text == "Delete") {
            remove = (Gtk.Button) buttons[i];
        }
    }
    remove.clicked ();
    assert_true (signature.is_deleted);
    signature.undo_delete ();
    assert_false (signature.is_deleted);
    remove.sensitive = true;
    ((Gtk.ListBox) signature.parent).invalidate_filter ();
    ((Gtk.ListBox) signature.parent).select_row (signature);
    remove.clicked ();
    dialog.close ();
    wait_for ("the default to be cleared", () => "SignatureUid=none" in slurp (identity));
}

private void inserting_links () {
    var composer = new Mail.Composer ("anna@example.com", "subject=Format&body=plain");
    composer.present ();
    wait_body (composer, "plain");
    assert_true (composer.activate_action_variant ("editor-toolbar.insert-link", null));
    var dialog = (InsertLinkDialog) wait_window (typeof (InsertLinkDialog));
    var url = entry_with_placeholder (dialog, "https://example.com");
    var insert = button_labelled (dialog, "Insert Link");
    var inserted = "";
    dialog.insert_link.connect ((link, title) => inserted = link + " " + title);
    assert_false (insert.sensitive);
    url.text = "not a link";
    assert_false (insert.sensitive);
    url.text = "https://example.com/page";
    assert_true (insert.sensitive);
    entry_with_placeholder (dialog, "Example Website").text = "the page";
    dialog.response (Gtk.ResponseType.APPLY);
    settle ();
    assert_cmpstr (inserted, EQ, "https://example.com/page the page");
    assert_null (window_of (typeof (InsertLinkDialog)));
    close_composer (composer);
}

private void errors_from_the_session () {
    var session = Mail.Backend.Session.get_default ();
    var from = new Camel.InternetAddress ();
    from.add ("Stranger", "stranger@example.com");
    var errors = new GenericArray<string> ();
    session.send_email.begin (new Camel.MimeMessage (), from, from, (obj, res) => {
        try {
            session.send_email.end (res);
        } catch (Error e) {
            errors.add (e.message);
        }
    });
    session.save_draft.begin (new Camel.MimeMessage (), from, from, null, (obj, res) => {
        try {
            session.save_draft.end (res);
        } catch (Error e) {
            errors.add (e.message);
        }
    });
    var signature = "unset";
    session.get_signature_for_uid.begin ("no-such-signature", (obj, res) => {
        signature = session.get_signature_for_uid.end (res);
    });
    wait_for ("the errors", () => errors.length == 2 && signature != "unset");
    assert_cmpstr (signature, EQ, "");
    assert_cmpstr (session.get_signature_uid_for_sender ("stranger@example.com"), EQ, "none");
}

private void closing_the_window () {
    main_window ().maximize ();
    settle (500);
    main_window ().unmaximize ();
    main_window ().set_default_size (1000, 650);
    // Less than asked for by the frame's border, where GTK draws one
    wait_for ("the new size", () => main_window ().get_width () <= 1000 && main_window ().get_width () > 980);
    var settings = new GLib.Settings ("com.oculusdesktop.mail");
    app.activate_action ("quit", null);
    wait_for ("the window to go", () => main_window () == null);
    int width, height;
    settings.get ("window-size", "(ii)", out width, out height);
    assert_cmpint (width, EQ, 1000);
    assert_false (settings.get_boolean ("window-maximized"));
    app.activate ();
    wait_for ("a new one", () => main_window () != null && main_window ().is_session_started);
    wait_for ("with the folder that was open", () => "Quarterly report;" in subjects ());
}

// The elementary stylesheet stays in place beside Granite's, in the person's accent color
private void follows_the_accent_color () {
    assert_cmpstr (Gtk.Settings.get_default ().gtk_theme_name, CompareOperator.EQ,
                   Mail.Application.stylesheet_for (Granite.Settings.get_default ().accent_color));
    Gdk.RGBA mint = {};
    mint.parse ("#28bca3");
    assert_cmpstr (Mail.Application.stylesheet_for (mint), CompareOperator.EQ, "io.elementary.stylesheet.mint");
    assert_cmpstr (Mail.Application.stylesheet_for (null), CompareOperator.EQ, "io.elementary.stylesheet.blueberry");
    assert_cmpstr (Mail.Application.stylesheet_for (mint, "stained-glass"), CompareOperator.EQ,
                   "io.elementary.stylesheet.mint-glass");
    assert_cmpstr (Mail.Application.stylesheet_for (mint, "tokyo"), CompareOperator.EQ,
                   "io.elementary.stylesheet.mint-tokyo");
}

private void announce_theme (DBusConnection connection, string theme) {
    try {
        connection.emit_signal (
            null, "/org/freedesktop/portal/desktop", "org.freedesktop.portal.Settings", "SettingChanged",
            new Variant ("(ssv)", "io.elementary.settings-daemon.interface", "theme", new Variant.string (theme))
        );
    } catch (Error e) {
        error (e.message);
    }
}

// The person switching theme switches Mail's stylesheet with it
private void follows_the_theme () {
    try {
        var connection = Bus.get_sync (BusType.SESSION);
        var owner = Bus.own_name_on_connection (connection, "org.freedesktop.portal.Desktop", BusNameOwnerFlags.NONE);
        settle (200);
        announce_theme (connection, "stained-glass");
        wait_for ("the glass stylesheet", () => Gtk.Settings.get_default ().gtk_theme_name.has_suffix ("-glass"));
        announce_theme (connection, "tokyo");
        wait_for ("Tokyo's stylesheet", () => Gtk.Settings.get_default ().gtk_theme_name.has_suffix ("-tokyo"));
        announce_theme (connection, "watson");
        wait_for ("the plain stylesheet", () => !Gtk.Settings.get_default ().gtk_theme_name.has_suffix ("-tokyo"));
        Bus.unown_name (owner);
    } catch (Error e) {
        error (e.message);
    }
}

private void add_scenarios () {
    Test.add_func ("/app/accent", follows_the_accent_color);
    Test.add_func ("/app/theme", follows_the_theme);
    Test.add_func ("/app/accounts", accounts_and_folders);
    Test.add_func ("/app/fill-the-window", pages_that_fill_the_window);
    Test.add_func ("/app/inbox-is-kept", inbox_is_kept);
    Test.add_func ("/app/folders-without-the-server", folders_when_the_server_cannot_list_them);
    Test.add_func ("/app/conversations", conversations_of_a_folder);
    Test.add_func ("/app/filters-and-search", filters_and_search);
    Test.add_func ("/app/reading-and-marking", reading_and_marking);
    Test.add_func ("/app/new-mail", new_mail_arrives);
    Test.add_func ("/app/images-and-attachments", remote_images_and_attachments);
    Test.add_func ("/app/reply-and-forward", replying_and_forwarding);
    Test.add_func ("/app/send", sending);
    Test.add_func ("/app/send-without-subject", sending_without_a_subject);
    Test.add_func ("/app/drafts", drafts);
    Test.add_func ("/app/discard", discarding);
    Test.add_func ("/app/mailto", mailto_links);
    Test.add_func ("/app/archive-and-undo", archiving_and_undo);
    Test.add_func ("/app/trash-and-move", trash_and_move);
    Test.add_func ("/app/rename-folders", renaming_folders);
    Test.add_func ("/app/all-mailboxes", all_mailboxes);
    Test.add_func ("/app/mail-tools", mail_tools);
    Test.add_func ("/app/plain-words-and-hints", plain_words_and_reply_hints);
    Test.add_func ("/app/ask", asking_about_a_conversation);
    Test.add_func ("/app/aliases", aliases);
    Test.add_func ("/app/signatures", signatures);
    Test.add_func ("/app/insert-link", inserting_links);
    Test.add_func ("/app/session-errors", errors_from_the_session);
    Test.add_func ("/app/ai-inbox/finds-the-inbox", finds_the_inbox);
    Test.add_func ("/app/asking-does-not-wait", asking_does_not_wait);
    Test.add_func ("/app/ai-inbox", ai_inbox);
    Test.add_func ("/app/notification/one", opening_a_notification);
    Test.add_func ("/app/notification/several", stepping_through_a_notification);
    Test.add_func ("/app/notification/to-do", stepping_through_a_to_do);
    Test.add_func ("/app/notification/window-closed", a_notification_with_the_window_closed);
    Test.add_func ("/app/notification/message-gone", a_notification_of_a_message_that_has_gone);
    Test.add_func ("/app/notification/very-many", a_notification_of_very_many);
    Test.add_func ("/app/notification/two-accounts", the_same_number_in_two_accounts);
    Test.add_func ("/app/restart-with-a-slow-server", restart_with_a_slow_server);
    Test.add_func ("/app/closing", closing_the_window);
}

// Stands in for the desktop's notification service, keeping what it was asked to show
[DBus (name = "org.freedesktop.Notifications")]
private class NotificationService : Object {
    [DBus (name = "ActionInvoked")]
    public signal void action_invoked (uint id, string action);

    [DBus (name = "Notify")]
    public uint show (string app_name, uint replaces, string icon, string summary, string body, string[] actions,
                      HashTable<string, Variant> hints, int timeout) throws Error {
        notifications.add ("%s / %s".printf (summary, body));
        replaced.add (replaces);
        return notifications.length;
    }
}

private void serve_notifications () {
    notifications = new GenericArray<string> ();
    replaced = new Gee.ArrayList<uint> ();
    notification_service = new NotificationService ();
    try {
        var connection = Bus.get_sync (BusType.SESSION);
        connection.register_object ("/org/freedesktop/Notifications", notification_service);
        Bus.own_name_on_connection (connection, "org.freedesktop.Notifications", BusNameOwnerFlags.NONE);
        settle (200);
    } catch (Error e) {
        error (e.message);
    }
}

[CCode (cname = "mail_test_entry")]
public int test_entry ([CCode (array_length_pos = 0.9)] string[] args) {
    Intl.setlocale (LocaleCategory.ALL, "C.UTF-8");
    if (!prepare ()) {
        print ("1..0 # SKIP no python3 or evolution-data-server\n");
        return 77;
    }
    bus = new TestDBus (TestDBusFlags.NONE);
    bus.add_service_dir (Path.build_filename (root, "services"));
    // Starting the bus forgets the display, which is Xvfb's
    var display = Environment.get_variable ("DISPLAY");
    bus.up ();
    if (display != null) {
        Environment.set_variable ("DISPLAY", display, true);
    }

    int result = 77;
    if (Gtk.init_check ()) {
        Test.init (ref args);
        Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR);
        var restarted = Environment.get_variable ("MAIL_TEST_RESTART") != null;
        if (restarted) {
            Test.add_func ("/restarted/saved-mail-first", saved_mail_before_the_server);
        } else {
            add_scenarios ();
        }

        serve_notifications ();
        app = new Mail.Application ();
        try {
            app.register ();
        } catch (Error e) {
            error (e.message);
        }
        app.activate ();
        result = Test.run ();
    }

    if (Environment.get_variable ("MAIL_TEST_RESTART") == null) {
        imap.force_exit ();
        models.force_exit ();
        remove_tree (File.new_for_path (root));
    }
    return result;
}
